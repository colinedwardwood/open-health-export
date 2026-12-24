// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import EnginePorts
import Foundation
import RunJournal

public final class MemoryTransaction: StateTransaction {
    public var journal: [RunEvent] = []
    private var lastJournalID: Int64 = 0
    public var ledger: [EgressEntry] = []
    public var cursors: [MetricID: CursorSnapshot] = [:]
    public var backfillCheckpoints: [String: Data] = [:]
    public var gaps: [GapRecord] = []
    public var census: [String: CensusRow] = [:]
    public var dirty: [MetricID: Set<String>] = [:]
    public var deliveries: [DeliveryID: DeliveryReceipt] = [:]
    public var pending: [BatchID: PendingBatch] = [:]
    public var fanoutDeliveries: [DeliveryID: PendingDelivery] = [:]
    public var emittedIndex: [String: EmittedIndexRow] = [:]
    public var indexHorizonDay: String?
    public var verifiedThroughDays: [MetricID: String] = [:]
    public var aggregateEmitSeq: [String: Int] = [:]
    public var typeStatus: [MetricID: TypeStatus] = [:]
    public var anchorHolds: [MetricID: AnchorHold] = [:]
    public var destinationScopes: [String: DestinationExportScope] = [:]
    public var destinationBreakers: [String: Data] = [:]
    public var freshnessLatencies: [RunFreshnessLatency] = []
    public var openRuns: [String: OpenRun] = [:]
    public var batchSequences: [String: Int] = [:]
    private var pendingOrder: [BatchID] = []

    public init() {}

    public func loadCursor(metric: MetricID) throws -> CursorSnapshot? {
        guard let stored = cursors[metric] else { return nil }
        let checkpoint = try CheckpointEnvelope.decoded(stored.anchorBlob)
        return CursorSnapshot(
            metric: stored.metric,
            epoch: checkpoint.epoch,
            anchorBlob: checkpoint.adapterAnchor
        )
    }

    public func reserveBatchSequence(exporterID: String) throws -> Int {
        let (next, overflow) = (batchSequences[exporterID] ?? 0)
            .addingReportingOverflow(1)
        guard !overflow else { throw BatchSequenceError.exhausted }
        batchSequences[exporterID] = next
        return next
    }

    public func loadBackfillCheckpoint(jobID: String) throws -> Data? {
        backfillCheckpoints[jobID]
    }

    public func upsertBackfillCheckpoint(jobID: String, bytes: Data) throws {
        backfillCheckpoints[jobID] = bytes
    }

    public func enqueuePending(_ batch: PendingBatch) throws {
        guard pending[batch.id] == nil else {
            throw BatchIdentityError.duplicate(batch.id)
        }
        pendingOrder.append(batch.id)
        pending[batch.id] = batch
    }

    public func commitBatch(_ batch: PendingBatch, advancing: CursorAdvance) throws {
        try enqueuePending(batch)
        try advanceCursor(advancing)
    }

    public func enqueueFanout(
        _ batch: PendingBatch,
        destinations: [BatchDestination]
    ) throws {
        guard !destinations.isEmpty else { return }
        guard pending[batch.id] == nil else {
            throw BatchIdentityError.duplicate(batch.id)
        }
        var destinationIDs: Set<DestinationID> = []
        for destination in destinations {
            guard destinationIDs.insert(destination.destinationID).inserted else {
                throw FanoutStateError.duplicateDestination(destination.destinationID)
            }
            guard destination.scopeSnapshot.destinationID == destination.destinationID.rawValue else {
                throw FanoutStateError.scopeDestinationMismatch(destination.destinationID)
            }
            guard destination.expectedRecords >= 0 else {
                throw FanoutStateError.negativeExpectedRecords(destination.destinationID)
            }
        }
        pendingOrder.append(batch.id)
        pending[batch.id] = batch
        for destination in destinations {
            let id = DeliveryID(
                batchID: batch.id,
                destinationID: destination.destinationID
            )
            fanoutDeliveries[id] = PendingDelivery(
                id: id,
                batch: batch,
                expectedRecords: destination.expectedRecords,
                scopeSnapshot: destination.scopeSnapshot,
                scopeDigest: destination.scopeDigest
            )
        }
    }

    public func commitFanout(
        _ batch: PendingBatch,
        destinations: [BatchDestination],
        advancing: CursorAdvance
    ) throws {
        try enqueueFanout(batch, destinations: destinations)
        try advanceCursor(advancing)
    }

    public func pendingDeliveries(
        destinationID: DestinationID,
        limit: Int
    ) throws -> [PendingDelivery] {
        guard limit > 0 else { return [] }
        return pendingOrder.compactMap { batchID in
            fanoutDeliveries[
                DeliveryID(batchID: batchID, destinationID: destinationID)
            ]
        }
        .filter { $0.state == .pending || $0.state == .retryWaiting }
        .prefix(limit)
        .map { $0 }
    }

    public func hasDeliveryObligations(batchID: BatchID) throws -> Bool {
        fanoutDeliveries.keys.contains { $0.batchID == batchID }
    }

    public func outstandingDestinations(batchID: BatchID) throws -> [String]? {
        let obligations = fanoutDeliveries.values.filter { $0.id.batchID == batchID }
        guard !obligations.isEmpty else { return nil }
        return obligations.filter { !$0.state.releasesObligation }
            .map(\.id.destinationID.rawValue)
            .sorted()
    }

    public func settleDelivery(
        _ receipt: DestinationDeliveryReceipt
    ) throws -> DeliverySettlement {
        guard var delivery = fanoutDeliveries[receipt.deliveryID] else {
            return DeliverySettlement(batchReleased: false)
        }
        guard !delivery.state.releasesObligation else {
            return DeliverySettlement(
                batchReleased: pending[receipt.deliveryID.batchID] == nil
            )
        }
        if receipt.unconfirmed > 0,
           receipt.accepted + receipt.unconfirmed >= delivery.expectedRecords {
            delivery.state = .sentUnconfirmed
        } else if receipt.accepted >= delivery.expectedRecords {
            delivery.state = .acknowledged
        } else {
            return DeliverySettlement(batchReleased: false)
        }
        fanoutDeliveries[receipt.deliveryID] = delivery
        guard let payload = releaseIfSettled(receipt.deliveryID.batchID) else {
            return DeliverySettlement(batchReleased: false)
        }
        return DeliverySettlement(batchReleased: true, payloadPathsToUnlink: [payload])
    }

    /// Drops the batch once no destination is still owed it, returning its payload.
    private func releaseIfSettled(_ batchID: BatchID) -> String? {
        let stillOwed = fanoutDeliveries.values.contains {
            $0.id.batchID == batchID && !$0.state.releasesObligation
        }
        guard !stillOwed, let batch = pending.removeValue(forKey: batchID) else { return nil }
        pendingOrder.removeAll { $0 == batchID }
        return batch.payloadURL
    }

    public func purgeDeliveries(destinationID: DestinationID) throws -> DeliverySettlement {
        let owed = fanoutDeliveries.filter {
            $0.key.destinationID == destinationID && !$0.value.state.releasesObligation
        }
        for id in owed.keys { fanoutDeliveries[id]?.state = .purged }
        let released = pendingOrder.filter { batchID in
            owed.keys.contains { $0.batchID == batchID }
        }.compactMap(releaseIfSettled)
        return DeliverySettlement(batchReleased: !released.isEmpty, payloadPathsToUnlink: released)
    }

    private func advanceCursor(_ advancing: CursorAdvance) throws {
        let envelope = CheckpointEnvelope(
            tzDatabaseVersion: advancing.tzDatabaseVersion,
            epoch: advancing.epoch,
            adapterAnchor: advancing.snapshot.anchorBlob
        )
        cursors[advancing.metric] = CursorSnapshot(
            metric: advancing.metric,
            epoch: advancing.epoch,
            anchorBlob: envelope.encoded()
        )
    }

    public func pendingBatches() throws -> [PendingBatch] {
        pendingOrder.compactMap { pending[$0] }
    }

    public func queuedBytes() throws -> Int {
        pending.values.reduce(0) { $0 + $1.byteCount }
    }

    public func loadGaps() throws -> [GapRecord] {
        gaps
    }

    public func evict(_ batchID: BatchID, recording: GapRecord) throws {
        pending.removeValue(forKey: batchID)
        pendingOrder.removeAll { $0 == batchID }
        for id in fanoutDeliveries.keys where id.batchID == batchID {
            fanoutDeliveries.removeValue(forKey: id)
        }
        gaps.append(recording)
    }

    @discardableResult
    public func recordDelivery(
        _ receipt: DeliveryReceipt,
        destinationID: DestinationID
    ) throws -> DeliverySettlement {
        deliveries[DeliveryID(batchID: receipt.batchID, destinationID: destinationID)] = receipt
        let hasFanout = fanoutDeliveries.keys.contains {
            $0.batchID == receipt.batchID
        }
        guard !hasFanout,
              let batch = pending[receipt.batchID],
              receipt.unconfirmed == 0,
              receipt.accepted >= batch.expectedRecords
        else { return DeliverySettlement(batchReleased: false) }
        pending.removeValue(forKey: receipt.batchID)
        pendingOrder.removeAll { $0 == receipt.batchID }
        return DeliverySettlement(
            batchReleased: true,
            payloadPathsToUnlink: [batch.payloadURL]
        )
    }

    public func deliveredAccepted() throws -> Int {
        var best: [BatchID: Int] = [:]
        for (id, receipt) in deliveries {
            best[id.batchID] = max(best[id.batchID] ?? 0, receipt.accepted)
        }
        return best.values.reduce(0, +)
    }

    public func deliveryAudit(batchID: BatchID) throws -> [DeliveryAuditRow] {
        deliveries
            .filter { $0.key.batchID == batchID }
            .map {
                DeliveryAuditRow(
                    deliveryID: $0.key,
                    accepted: $0.value.accepted,
                    unconfirmed: $0.value.unconfirmed
                )
            }
            .sorted { $0.deliveryID.destinationID.rawValue < $1.deliveryID.destinationID.rawValue }
    }

    private func openRunKey(destinationID: String, metric: MetricID) -> String {
        "\(destinationID)|\(metric.rawValue)"
    }

    public func upsertOpenRun(_ run: OpenRun) throws {
        openRuns[openRunKey(destinationID: run.destinationID, metric: run.metric)] = run
    }

    public func loadOpenRuns() throws -> [OpenRun] {
        openRuns.values.sorted {
            if $0.startedAtEpoch != $1.startedAtEpoch {
                return $0.startedAtEpoch < $1.startedAtEpoch
            }
            if $0.destinationID != $1.destinationID {
                return $0.destinationID < $1.destinationID
            }
            return $0.metric.rawValue < $1.metric.rawValue
        }
    }

    public func closeOpenRun(destinationID: String, metric: MetricID) throws {
        openRuns.removeValue(forKey: openRunKey(destinationID: destinationID, metric: metric))
    }

    public func appendJournal(_ event: RunEvent) throws {
        var event = event
        lastJournalID += 1
        event.journalID = lastJournalID
        journal.append(event)
        // OBS-02: same policy as the SQLite store, so a test that passes here is not
        // passing because the in-memory double is more permissive.
        let newest = journal.map(\.wallTimeEpoch).max() ?? 0
        _ = try pruneJournal(
            sinceEpoch: newest - JournalRetention.seconds,
            maximumRuns: JournalRetention.runs
        )
    }

    public func appendFreshnessLatency(_ observation: RunFreshnessLatency) throws {
        freshnessLatencies.append(observation)
    }

    public func loadFreshnessLatencies(
        destinationID: String,
        freshnessClass: FreshnessClass
    ) throws -> [RunFreshnessLatency] {
        freshnessLatencies.filter {
            $0.destinationID == destinationID && $0.freshnessClass == freshnessClass
        }
    }

    public func pruneJournal(sinceEpoch: TimeInterval, maximumRuns: Int) throws -> Int {
        let before = journal.count
        journal.removeAll { $0.wallTimeEpoch < sinceEpoch }
        if journal.count > maximumRuns {
            journal.removeFirst(journal.count - max(0, maximumRuns))
        }
        return before - journal.count
    }

    public func unprojectedJournal(limit: Int) throws -> [RunEvent] {
        Array(journal.filter { $0.projectedAtEpoch == nil }.prefix(max(0, limit)))
    }

    public func markJournalProjected(journalIDs: [Int64], atEpoch: TimeInterval) throws {
        let ids = Set(journalIDs)
        for index in journal.indices where journal[index].journalID.map(ids.contains) == true {
            if journal[index].projectedAtEpoch == nil {
                journal[index].projectedAtEpoch = atEpoch
            }
        }
    }

    public func appendLedger(_ entry: EgressEntry) throws {
        ledger.append(
            LedgerChain.seal(
                entry,
                sequence: ledger.count + 1,
                previousHash: ledger.last?.entryHash ?? LedgerChain.genesisHash
            )
        )
    }

    public func loadLedger() throws -> [EgressEntry] {
        ledger
    }

    public func upsertCensus(_ row: CensusRow) throws {
        census["\(row.metric.rawValue)|\(row.day)"] = row
    }

    public func loadCensus(metric: MetricID, day: String) throws -> CensusRow? {
        census["\(metric.rawValue)|\(day)"]
    }

    public func loadCensusDays(metric: MetricID) throws -> [String] {
        census.values
            .filter { $0.metric == metric }
            .map(\.day)
            .sorted()
    }

    public func markDirty(metric: MetricID, day: String) throws {
        dirty[metric, default: []].insert(day)
    }

    public func dirtyDays(metric: MetricID) throws -> [String] {
        Array(dirty[metric] ?? []).sorted()
    }

    public func clearDirty(metric: MetricID, day: String) throws {
        dirty[metric]?.remove(day)
        if dirty[metric]?.isEmpty == true {
            dirty.removeValue(forKey: metric)
        }
    }

    public func upsertEmittedIndex(_ row: EmittedIndexRow) throws {
        emittedIndex[row.uuid] = row
    }

    public func loadEmittedIndex(uuid: String) throws -> EmittedIndexRow? {
        emittedIndex[uuid]
    }

    public func removeEmittedIndex(uuid: String) throws {
        emittedIndex.removeValue(forKey: uuid)
    }

    public func loadEmittedIndex(metric: MetricID, day: String) throws -> [EmittedIndexRow] {
        emittedIndex.values
            .filter { $0.metric == metric && $0.day == day }
            .sorted { $0.uuid < $1.uuid }
    }

    public func latestEmittedDay(metric: MetricID) throws -> String? {
        emittedIndex.values
            .filter { $0.metric == metric }
            .map(\.day)
            .max()
    }

    public func emittedIndexRowCount() throws -> Int {
        emittedIndex.count
    }

    public func oldestEvictableEmittedDay(excluding metrics: Set<MetricID>) throws -> String? {
        emittedIndex.values
            .filter { !metrics.contains($0.metric) }
            .map(\.day)
            .min()
    }

    public func emittedIndexMetrics(day: String, excluding metrics: Set<MetricID>) throws -> [MetricID] {
        Array(
            Set(
                emittedIndex.values
                    .filter { $0.day == day && !metrics.contains($0.metric) }
                    .map(\.metric)
            )
        )
        .sorted { $0.rawValue < $1.rawValue }
    }

    public func removeEmittedIndex(day: String, excluding metrics: Set<MetricID>) throws {
        emittedIndex = emittedIndex.filter {
            !($0.value.day == day && !metrics.contains($0.value.metric))
        }
    }

    public func emittedIndexHorizonDay(excluding metrics: Set<MetricID>) throws -> String? {
        try oldestEvictableEmittedDay(excluding: metrics)
    }

    public func loadIndexHorizonDay() throws -> String? {
        indexHorizonDay
    }

    public func upsertIndexHorizonDay(_ day: String) throws {
        indexHorizonDay = day
    }

    public func loadVerifiedThroughDay(metric: MetricID) throws -> String? {
        verifiedThroughDays[metric]
    }

    public func clampVerifiedThroughDay(metric: MetricID, horizonDay: String) throws {
        if let current = verifiedThroughDays[metric] {
            verifiedThroughDays[metric] = current < horizonDay ? current : horizonDay
        } else {
            verifiedThroughDays[metric] = horizonDay
        }
    }

    public var dayZone: String?
    public var currentDaySent: [String: String] = [:]

    public func loadCurrentDaySent(destinationID: String, metric: MetricID) throws -> String? {
        currentDaySent["\(destinationID):\(metric.rawValue)"]
    }

    public func saveCurrentDaySent(destinationID: String, metric: MetricID, day: String) throws {
        currentDaySent["\(destinationID):\(metric.rawValue)"] = day
    }

    public func pinDayZone(_ candidate: String) throws -> String {
        if let dayZone { return dayZone }
        let hasDays = !census.isEmpty || !emittedIndex.isEmpty || !dirty.isEmpty
            || !pending.isEmpty || !gaps.isEmpty || !backfillCheckpoints.isEmpty
        let pinned = hasDays ? "UTC" : candidate
        dayZone = pinned
        return pinned
    }

    public func repinDayZone(_ zone: String) throws {
        cursors = [:]
        census = [:]
        dirty = [:]
        emittedIndex = [:]
        backfillCheckpoints = [:]
        anchorHolds = [:]
        gaps = []
        indexHorizonDay = nil
        verifiedThroughDays = [:]
        currentDaySent = [:]
        dayZone = zone
    }

    public func loadAggregateEmitSeq(bucketKey: String) throws -> Int? {
        aggregateEmitSeq[bucketKey]
    }

    public func upsertAggregateEmitSeq(bucketKey: String, emitSeq: Int) throws {
        aggregateEmitSeq[bucketKey] = emitSeq
    }

    public func loadJournal() throws -> [RunEvent] {
        journal
    }

    public func loadTypeStatus(metric: MetricID) throws -> TypeStatus? {
        typeStatus[metric]
    }

    public func upsertTypeStatus(_ status: TypeStatus) throws {
        typeStatus[status.metric] = status
    }

    public func loadAnchorHold(metric: MetricID) throws -> AnchorHold? {
        anchorHolds[metric]
    }

    public func loadAnchorHolds() throws -> [AnchorHold] {
        anchorHolds.values.sorted { $0.metric.rawValue < $1.metric.rawValue }
    }

    public func upsertAnchorHold(_ hold: AnchorHold) throws {
        anchorHolds[hold.metric] = hold
    }

    public func clearAnchorHold(metric: MetricID) throws {
        anchorHolds.removeValue(forKey: metric)
    }

    public func loadDestinationScope(destinationID: String) throws -> DestinationExportScope? {
        destinationScopes[destinationID]
    }

    public func upsertDestinationScope(_ scope: DestinationExportScope) throws {
        destinationScopes[scope.destinationID] = scope
    }

    public func loadDestinationBreaker(destinationID: String) throws -> Data? {
        destinationBreakers[destinationID]
    }

    public func upsertDestinationBreaker(destinationID: String, bytes: Data) throws {
        destinationBreakers[destinationID] = bytes
    }

    public func purgeMetricState(metric: MetricID) throws {
        cursors.removeValue(forKey: metric)
        census = census.filter { $0.value.metric != metric }
        dirty.removeValue(forKey: metric)
        emittedIndex = emittedIndex.filter { $0.value.metric != metric }
        anchorHolds.removeValue(forKey: metric)
    }

    public func wipe(atEpoch: TimeInterval) throws -> [String] {
        let urls = pending.values.map(\.payloadURL)
        let destroyedCount = ledger.count
        let previousHead = ledger.last?.entryHash ?? LedgerChain.genesisHash
        journal = []
        ledger = []
        cursors = [:]
        backfillCheckpoints = [:]
        dayZone = nil
        currentDaySent = [:]
        gaps = []
        census = [:]
        dirty = [:]
        deliveries = [:]
        pending = [:]
        pendingOrder = []
        emittedIndex = [:]
        indexHorizonDay = nil
        verifiedThroughDays = [:]
        aggregateEmitSeq = [:]
        typeStatus = [:]
        anchorHolds = [:]
        destinationScopes = [:]
        destinationBreakers = [:]
        openRuns = [:]
        try appendLedger(
            EgressEntry(
                destination: "local-device",
                sampleCount: 0,
                outcomeKind: "genesis_after_wipe",
                detail: "destroyed_count=\(destroyedCount) previous_head=\(previousHead)",
                wallTimeEpoch: atEpoch
            )
        )
        return urls
    }
}

/// The in-memory store. Its mutable transaction is only touched under `lock`.
public final class MemoryStateStore: StateStore, @unchecked Sendable {
    public let transaction = MemoryTransaction()
    /// One transaction at a time, as `SQLiteStateStore.transactionLock` does. Without it
    /// concurrent tests (`concurrentFailuresAcrossStagesAreAllRemembered`) raced on the
    /// arrays and corrupted the heap, crashing whichever test ran next.
    private let lock = NSLock()

    public init() {}

    public func transact<T: Sendable>(
        _ body: (any StateTransaction) throws -> T
    ) async throws -> T {
        try lock.withLock { try body(transaction) }
    }

    public func wipe(atEpoch: TimeInterval) async throws {
        let urls = try await transact { try $0.wipe(atEpoch: atEpoch) }
        for path in urls {
            try? FileManager.default.removeItem(atPath: path)
        }
    }
}

public struct FixtureSource: SampleSource {
    public var pages: [SamplePage]
    public init(pages: [SamplePage]) { self.pages = pages }

    public func page(metric: MetricID, afterAnchor: Data?) async throws -> SamplePage {
        let empty = SamplePage(
            samples: [],
            tombstones: [],
            metric: metric,
            anchorBlob: afterAnchor ?? Data(),
            observedThrough: Date(timeIntervalSince1970: 0)
        )
        let matching = pages.filter { $0.metric == metric }
        guard !matching.isEmpty else { return empty }
        if let afterAnchor, let idx = matching.firstIndex(where: { $0.anchorBlob == afterAnchor }) {
            let next = matching.index(after: idx)
            return next < matching.endIndex ? matching[next] : empty
        }
        return matching[0]
    }
}

/// Returns its one page after `delay`, then an empty page at that page's anchor, so
/// a run is still reading when an overlapping run, sweep or drain starts (#31, #216).
public struct SlowOnePageSource: SampleSource {
    public var page: SamplePage
    public var delay: Duration

    public init(page: SamplePage, delay: Duration) {
        self.page = page
        self.delay = delay
    }

    public func page(metric: MetricID, afterAnchor: Data?) async throws -> SamplePage {
        try await Task.sleep(for: delay)
        guard afterAnchor != page.anchorBlob else {
            return SamplePage(
                samples: [],
                tombstones: [],
                metric: metric,
                anchorBlob: page.anchorBlob,
                observedThrough: page.observedThrough
            )
        }
        return page
    }
}

public struct FixtureCharacteristicSource: CharacteristicSource {
    public var records: [MetricID: CharacteristicRecord]
    public init(records: [MetricID: CharacteristicRecord] = [:]) {
        self.records = records
    }

    public func read(metric: MetricID, observedAt: String) async throws -> CharacteristicRecord? {
        _ = observedAt
        return records[metric]
    }
}

public struct FixtureDays: BoundedDayObservationSource, Sendable {
    public var byDay: [String: [SampleRecord]]
    public var categoriesByDay: [String: [CategoryRecord]]
    public init(
        byDay: [String: [SampleRecord]] = [:],
        categoriesByDay: [String: [CategoryRecord]] = [:]
    ) {
        self.byDay = byDay
        self.categoriesByDay = categoriesByDay
    }

    public func samples(metric: MetricID, day: String) async throws -> [SampleRecord] {
        (byDay[day] ?? []).filter { $0.metric == metric }
    }

    public func categories(metric: MetricID, day: String) async throws -> [CategoryRecord] {
        (categoriesByDay[day] ?? []).filter { $0.metric == metric }
    }

    public func availableDayRange(metric: MetricID) async throws -> ClosedRange<String>? {
        let sampleDays = byDay.compactMap { day, samples in
            samples.contains { $0.metric == metric } ? day : nil
        }
        let categoryDays = categoriesByDay.compactMap { day, records in
            records.contains { $0.metric == metric } ? day : nil
        }
        let days = (sampleDays + categoryDays).sorted()
        guard let first = days.first, let last = days.last else { return nil }
        return first ... last
    }
}

private actor ReadCounter {
    var count = 0
    func increment() { count += 1 }
}

/// Counts day reads so a fan-out repair can prove it read the history once for
/// all of its destinations rather than once per destination.
public final class CountingFixtureDays: BoundedDayObservationSource, Sendable {
    public let base: FixtureDays
    private let counter = ReadCounter()

    public init(
        byDay: [String: [SampleRecord]] = [:],
        categoriesByDay: [String: [CategoryRecord]] = [:]
    ) {
        self.base = FixtureDays(byDay: byDay, categoriesByDay: categoriesByDay)
    }

    public var dayReads: Int {
        get async { await counter.count }
    }

    public func samples(metric: MetricID, day: String) async throws -> [SampleRecord] {
        await counter.increment()
        return try await base.samples(metric: metric, day: day)
    }

    public func categories(metric: MetricID, day: String) async throws -> [CategoryRecord] {
        await counter.increment()
        return try await base.categories(metric: metric, day: day)
    }

    public func availableDayRange(metric: MetricID) async throws -> ClosedRange<String>? {
        try await base.availableDayRange(metric: metric)
    }
}

public struct FixtureStatistics: StatisticsSource, Sendable {
    public var byDay: [String: AggregateRecord]
    public init(byDay: [String: AggregateRecord]) { self.byDay = byDay }

    public func dailyBucket(metric: MetricID, day: String) async throws -> AggregateRecord? {
        guard let record = byDay[day], record.metric == metric else { return nil }
        return record
    }
}

/// A batch of one heart-rate record owed to each of `destinationIDs`, for fan-out tests.
public func owedFanoutBatch(
    _ id: String,
    to destinationIDs: [String],
    metric: MetricID = MetricID(rawValue: "heartRate")
) throws -> (batch: PendingBatch, destinations: [BatchDestination]) {
    let batch = PendingBatch(
        id: BatchID(rawValue: id),
        payloadURL: "/nonexistent/\(id).ndjson",
        expectedRecords: 1,
        metric: metric
    )
    let destinations = try destinationIDs.map { destinationID in
        BatchDestination(
            destinationID: DestinationID(rawValue: destinationID),
            expectedRecords: 1,
            scopeSnapshot: try DestinationExportScope(
                destinationID: destinationID,
                metrics: [metric],
                startInclusive: Date(timeIntervalSince1970: 1)
            ),
            scopeDigest: "scope-\(destinationID)"
        )
    }
    return (batch, destinations)
}
