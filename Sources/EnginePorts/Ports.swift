// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import CoreTemporal
import Foundation

public struct SamplePage: Sendable {
    public var samples: [SampleRecord]
    public var categories: [CategoryRecord]
    public var correlations: [CorrelationRecord]
    public var workouts: [WorkoutRecord]
    public var minds: [StateOfMindRecord]
    public var electrocardiograms: [ECGRecord]
    public var audiograms: [AudiogramRecord]
    public var medicationDoses: [MedicationDoseRecord]
    public var series: [SeriesRecord]
    public var tombstones: [TombstoneRecord]
    public var metric: MetricID
    public var anchorBlob: Data
    public var observedThrough: Date

    public init(
        samples: [SampleRecord],
        categories: [CategoryRecord] = [],
        correlations: [CorrelationRecord] = [],
        workouts: [WorkoutRecord] = [],
        minds: [StateOfMindRecord] = [],
        electrocardiograms: [ECGRecord] = [],
        audiograms: [AudiogramRecord] = [],
        medicationDoses: [MedicationDoseRecord] = [],
        series: [SeriesRecord] = [],
        tombstones: [TombstoneRecord],
        metric: MetricID,
        anchorBlob: Data,
        observedThrough: Date,
        dayContext: TemporalContext = .utc
    ) {
        self.samples = samples
        self.categories = categories
        self.correlations = correlations
        self.workouts = workouts
        self.minds = minds
        self.electrocardiograms = electrocardiograms
        self.audiograms = audiograms
        self.medicationDoses = medicationDoses
        self.series = series
        self.tombstones = tombstones
        self.metric = metric
        self.anchorBlob = anchorBlob
        self.observedThrough = observedThrough
        self.censusKeys = Self.makeCensusKeys(
            samples: samples,
            categories: categories,
            correlations: correlations,
            workouts: workouts,
            minds: minds,
            electrocardiograms: electrocardiograms,
            audiograms: audiograms,
            medicationDoses: medicationDoses,
            series: series,
            metric: metric,
            dayContext: dayContext
        )
    }

    public var hasRecords: Bool {
        !samples.isEmpty || !categories.isEmpty || !correlations.isEmpty
            || !workouts.isEmpty || !minds.isEmpty || !electrocardiograms.isEmpty
            || !audiograms.isEmpty || !medicationDoses.isEmpty || !series.isEmpty
            || !tombstones.isEmpty
    }

    public let censusKeys: [(uuid: String, day: String)]

    private static func makeCensusKeys(
        samples: [SampleRecord],
        categories: [CategoryRecord],
        correlations: [CorrelationRecord],
        workouts: [WorkoutRecord],
        minds: [StateOfMindRecord],
        electrocardiograms: [ECGRecord],
        audiograms: [AudiogramRecord],
        medicationDoses: [MedicationDoseRecord],
        series: [SeriesRecord],
        metric: MetricID,
        dayContext: TemporalContext
    ) -> [(uuid: String, day: String)] {
        // #223: census days are local days in the context the page was read in, the
        // same days its aggregates and observation reads use.
        let keys = dayContext.dayKeys()
        func day(_ start: String) -> String { keys.day(ofTimestamp: start) }
        return samples.map { ($0.key.uuid, day($0.start)) }
            + categories.map { ($0.key.uuid, day($0.start)) }
            + correlations.compactMap { record in
                guard record.metric == metric else { return nil }
                return (record.key.uuid, day(record.start))
            }
            + workouts.map { ($0.key.uuid, day($0.start)) }
            + minds.map { ($0.key.uuid, day($0.start)) }
            + electrocardiograms.map { ($0.key.uuid, day($0.start)) }
            + audiograms.map { ($0.key.uuid, day($0.start)) }
            + medicationDoses.map { ($0.key.uuid, day($0.start)) }
            + series.map { ($0.uuid, day($0.parentStart)) }
    }

    /// Wire identities on this page, including pairing records that do not belong
    /// to the anchored metric's census.
    public var encodedRecordCount: Int {
        samples.count + categories.count + correlations.count
            + workouts.count + minds.count + electrocardiograms.count
            + audiograms.count + medicationDoses.count + series.count
            + tombstones.count
    }
}

/// Constructible only alongside the page it describes.
public struct CursorAdvance: Sendable {
    public let metric: MetricID
    public let epoch: UInt32
    let anchorBlob: Data
    let observedThrough: Date

    public var snapshot: CursorSnapshot {
        CursorSnapshot(metric: metric, epoch: epoch, anchorBlob: anchorBlob)
    }

    public let tzDatabaseVersion: String

    public init(page: SamplePage, epoch: UInt32, tzDatabaseVersion: String = "unknown") {
        self.metric = page.metric
        self.epoch = epoch
        self.anchorBlob = page.anchorBlob
        self.observedThrough = page.observedThrough
        self.tzDatabaseVersion = tzDatabaseVersion
    }
}

public enum QueueEvictionClass: String, Sendable, Equatable {
    case normal
    case pinned
}

public struct PendingBatch: Sendable, Equatable {
    public var id: BatchID
    public var payloadURL: String
    public var expectedRecords: Int
    public var byteCount: Int
    public var metric: MetricID
    public var createdAtEpoch: TimeInterval?
    public var rangeStartDay: String?
    public var rangeEndDay: String?
    /// The IANA zone `rangeStartDay` and `rangeEndDay` are local days in (#223). Nil for
    /// batches queued before it was recorded, whose days are UTC.
    public var rangeTimeZone: String?
    public var evictionClass: QueueEvictionClass

    public init(
        id: BatchID,
        payloadURL: String,
        expectedRecords: Int = 0,
        byteCount: Int = 0,
        metric: MetricID = MetricID(rawValue: ""),
        createdAtEpoch: TimeInterval? = nil,
        rangeStartDay: String? = nil,
        rangeEndDay: String? = nil,
        rangeTimeZone: String? = nil,
        evictionClass: QueueEvictionClass = .normal
    ) {
        self.id = id
        self.payloadURL = payloadURL
        self.expectedRecords = expectedRecords
        self.byteCount = byteCount
        self.metric = metric
        self.createdAtEpoch = createdAtEpoch
        self.rangeStartDay = rangeStartDay
        self.rangeEndDay = rangeEndDay
        self.rangeTimeZone = rangeTimeZone
        self.evictionClass = evictionClass
    }

    /// The zone to read the range days in, or nil when it cannot be resolved.
    public var rangeContext: TemporalContext? { TemporalContext(recordedZone: rangeTimeZone) }
}

public enum DeliveryState: String, Sendable, Codable, Equatable {
    case pending
    case inFlight
    case retryWaiting
    case blockedNeedsUser
    case acknowledged
    case sentUnconfirmed
    case gapped
    case purged

    public var releasesObligation: Bool {
        switch self {
        case .acknowledged, .sentUnconfirmed, .gapped, .purged:
            true
        case .pending, .inFlight, .retryWaiting, .blockedNeedsUser:
            false
        }
    }
}

public struct BatchDestination: Sendable, Equatable {
    public var destinationID: DestinationID
    public var expectedRecords: Int
    public var scopeSnapshot: DestinationExportScope
    public var scopeDigest: String

    public init(
        destinationID: DestinationID,
        expectedRecords: Int,
        scopeSnapshot: DestinationExportScope,
        scopeDigest: String
    ) {
        self.destinationID = destinationID
        self.expectedRecords = expectedRecords
        self.scopeSnapshot = scopeSnapshot
        self.scopeDigest = scopeDigest
    }
}

public struct PendingDelivery: Sendable, Equatable {
    public var id: DeliveryID
    public var batch: PendingBatch
    public var expectedRecords: Int
    public var scopeSnapshot: DestinationExportScope
    public var scopeDigest: String
    public var attempt: Int
    public var state: DeliveryState
    public var nextEarliestAt: TimeInterval?

    public init(
        id: DeliveryID,
        batch: PendingBatch,
        expectedRecords: Int,
        scopeSnapshot: DestinationExportScope,
        scopeDigest: String,
        attempt: Int = 0,
        state: DeliveryState = .pending,
        nextEarliestAt: TimeInterval? = nil
    ) {
        self.id = id
        self.batch = batch
        self.expectedRecords = expectedRecords
        self.scopeSnapshot = scopeSnapshot
        self.scopeDigest = scopeDigest
        self.attempt = attempt
        self.state = state
        self.nextEarliestAt = nextEarliestAt
    }
}

public struct DestinationDeliveryReceipt: Sendable, Equatable {
    public var deliveryID: DeliveryID
    public var accepted: Int
    public var unconfirmed: Int

    public init(deliveryID: DeliveryID, accepted: Int, unconfirmed: Int = 0) {
        self.deliveryID = deliveryID
        self.accepted = accepted
        self.unconfirmed = unconfirmed
    }
}

public struct DeliverySettlement: Sendable, Equatable {
    public var batchReleased: Bool
    public var payloadPathsToUnlink: [String]

    public init(batchReleased: Bool, payloadPathsToUnlink: [String] = []) {
        self.batchReleased = batchReleased
        self.payloadPathsToUnlink = payloadPathsToUnlink
    }
}

public enum TypeDisableReason {
    public static let authorizationRevoked = "authorization_revoked"
    public static let historyClipped = "history_clipped"
    public static let mdmRestricted = "health_data_restricted"
    public static let explicitStop = "explicit_stop"
}

public enum SamplePaging {
    public static let defaultPageLimit = 1000
    public static let minimumPageLimit = 50

    /// UX-29: shortening the owned export window reduces the next HealthKit page,
    /// which is what a 413 response is asking for. Older undelivered samples stay queued.
    /// Thermal ≥ serious also halves the page (reliability thermal policy).
    public static func pageLimit(windowHours: Int, thermalHalved: Bool = false) -> Int {
        let hours = max(1, windowHours)
        let base = max(minimumPageLimit, defaultPageLimit * hours / 24)
        guard thermalHalved else { return base }
        return max(minimumPageLimit, base / 2)
    }
}

public struct TypeStatus: Sendable, Equatable {
    public var metric: MetricID
    public var disabled: Bool
    public var reason: String
    public var generation: UInt32

    public init(
        metric: MetricID,
        disabled: Bool,
        reason: String,
        generation: UInt32 = 1
    ) {
        self.metric = metric
        self.disabled = disabled
        self.reason = reason
        self.generation = generation
    }
}

/// QA-17: a metric whose anchor can no longer be trusted. The hold stops the metric
/// exporting until someone decides what to do, because the alternative — reading with
/// no anchor — is a full re-export of the whole store that nobody asked for.
public struct AnchorHold: Sendable, Equatable {
    public enum Reason: String, Sendable, Equatable, CaseIterable {
        /// No cursor, but this metric has exported before. The anchor was lost, not absent.
        case cursorLost
        /// A delta run returned more than a delta plausibly can.
        case replaySuspected
    }

    /// What was decided about the hold. `nil` means nobody has decided yet, which is
    /// the state that keeps the metric stopped.
    public enum Decision: String, Sendable, Equatable, CaseIterable {
        /// The user accepted the cost and asked for the history to be sent again.
        case reexportAuthorized
    }

    public var metric: MetricID
    public var reason: Reason
    public var detectedAtEpoch: TimeInterval
    /// What the run saw: samples returned for a replay, 0 for a lost cursor.
    public var observedSamples: Int
    /// The last day we know reached a destination, so the decision can be costed.
    public var lastEmittedDay: String?
    public var decision: Decision?

    public init(
        metric: MetricID,
        reason: Reason,
        detectedAtEpoch: TimeInterval,
        observedSamples: Int = 0,
        lastEmittedDay: String? = nil,
        decision: Decision? = nil
    ) {
        self.metric = metric
        self.reason = reason
        self.detectedAtEpoch = detectedAtEpoch
        self.observedSamples = observedSamples
        self.lastEmittedDay = lastEmittedDay
        self.decision = decision
    }
}

public enum AuthGrant: String, Sendable, Equatable {
    case unknown
    case granted
    case denied
}

public struct GapRecord: Sendable {
    public var batchID: BatchID
    public var rangeDescription: String
    public var metric: MetricID
    public var rangeStartDay: String?
    public var rangeEndDay: String?
    /// The zone the range days are local days in; see `PendingBatch.rangeTimeZone`.
    public var rangeTimeZone: String?
    public var expectedRecords: Int

    public init(
        batchID: BatchID,
        rangeDescription: String,
        metric: MetricID = MetricID(rawValue: ""),
        rangeStartDay: String? = nil,
        rangeEndDay: String? = nil,
        rangeTimeZone: String? = nil,
        expectedRecords: Int = 0
    ) {
        self.batchID = batchID
        self.rangeDescription = rangeDescription
        self.metric = metric
        self.rangeStartDay = rangeStartDay
        self.rangeEndDay = rangeEndDay
        self.rangeTimeZone = rangeTimeZone
        self.expectedRecords = expectedRecords
    }

    /// The zone to read the range days in, or nil when it cannot be resolved.
    public var rangeContext: TemporalContext? { TemporalContext(recordedZone: rangeTimeZone) }

    /// Queue eviction, TTL expiry, and type purge all copy the pending batch's
    /// count and day extent so `delivered ∪ gap ⊇ read` can be checked later.
    public init(evicting batch: PendingBatch, rangeDescription: String) {
        self.init(
            batchID: batch.id,
            rangeDescription: rangeDescription,
            metric: batch.metric,
            rangeStartDay: batch.rangeStartDay,
            rangeEndDay: batch.rangeEndDay,
            rangeTimeZone: batch.rangeTimeZone,
            expectedRecords: batch.expectedRecords
        )
    }
}

/// One stored audit row: what a single destination acknowledged for a single batch.
public struct DeliveryAuditRow: Hashable, Sendable {
    public var deliveryID: DeliveryID
    public var accepted: Int
    public var unconfirmed: Int

    public init(deliveryID: DeliveryID, accepted: Int, unconfirmed: Int = 0) {
        self.deliveryID = deliveryID
        self.accepted = accepted
        self.unconfirmed = unconfirmed
    }
}

public struct DeliveryReceipt: Sendable {
    public var batchID: BatchID
    public var accepted: Int
    public var statusOnly: Bool
    public var unconfirmed: Int
    public var traceparentAutoDisabled: Bool
    /// False when a destination that shows today live (`DestinationSink.showsCurrentDay`)
    /// took the batch but couldn't update what it shows, so today is sent again (#204).
    public var currentDayShown: Bool
    /// False when a local file was written but the CSV and other copies beside it
    /// were not (#302). The JSON Lines file is the record, so the batch still counts.
    public var sidecarsWritten: Bool
    /// False when the CSV itself is missing. The CSV is written first, so with
    /// `sidecarsWritten` false and this true, only the other copies are missing.
    public var csvWritten: Bool
    public init(
        batchID: BatchID,
        accepted: Int,
        statusOnly: Bool,
        unconfirmed: Int = 0,
        traceparentAutoDisabled: Bool = false,
        currentDayShown: Bool = true,
        sidecarsWritten: Bool = true,
        csvWritten: Bool = true
    ) {
        self.batchID = batchID
        self.accepted = accepted
        self.statusOnly = statusOnly
        self.unconfirmed = unconfirmed
        self.traceparentAutoDisabled = traceparentAutoDisabled
        self.currentDayShown = currentDayShown
        self.sidecarsWritten = sidecarsWritten
        self.csvWritten = csvWritten
    }
}

public enum RunTrigger: String, Sendable, Codable, Equatable, CaseIterable {
    case manual
    case observerQuery
    case bgAppRefresh
    case bgProcessing
    case shortcut
    case appForeground
    case widgetControl
    case launch

    /// Companion Bonjour is interactive LAN. Background wakes and Shortcuts
    /// enqueue the obligation; a foreground or Control Centre run delivers it.
    public var attemptsCompanionTransport: Bool {
        switch self {
        case .manual, .widgetControl, .appForeground:
            true
        case .observerQuery, .bgAppRefresh, .bgProcessing, .shortcut, .launch:
            false
        }
    }
}

public struct RunStepTiming: Sendable, Equatable, Codable {
    public var name: String
    public var durationMillis: Int

    public init(name: String, durationMillis: Int) {
        self.name = name
        self.durationMillis = durationMillis
    }
}

/// UX-40 fields that sit beside the journal row. Exact payload bytes stay on disk
/// (`payloadPath`); SQLite keeps a redacted summary and a digest.
public struct RunHistoryFacts: Sendable, Equatable, Codable {
    public var destinationID: String?
    public var metric: String?
    public var windowStartDay: String?
    public var windowEndDay: String?
    public var byteCount: Int
    public var durationMillis: Int
    public var stepTimings: [RunStepTiming]
    public var payloadSHA256: String?
    public var redactedPayload: String?
    public var payloadPath: String?
    /// Set on the per-destination rows that hang under one read's parent row.
    /// `nil` on a parent, and on every row written before fan-out existed.
    public var parentRunID: String?

    public static let empty = RunHistoryFacts()

    public init(
        destinationID: String? = nil,
        metric: String? = nil,
        windowStartDay: String? = nil,
        windowEndDay: String? = nil,
        byteCount: Int = 0,
        durationMillis: Int = 0,
        stepTimings: [RunStepTiming] = [],
        payloadSHA256: String? = nil,
        redactedPayload: String? = nil,
        payloadPath: String? = nil,
        parentRunID: String? = nil
    ) {
        self.destinationID = destinationID
        self.metric = metric
        self.windowStartDay = windowStartDay
        self.windowEndDay = windowEndDay
        self.byteCount = byteCount
        self.durationMillis = durationMillis
        self.stepTimings = stepTimings
        self.payloadSHA256 = payloadSHA256
        self.redactedPayload = redactedPayload
        self.payloadPath = payloadPath
        self.parentRunID = parentRunID
    }

    public var isEmpty: Bool { self == .empty }

    public func jsonString() -> String? {
        guard !isEmpty else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    public static func decode(_ json: String?) -> RunHistoryFacts {
        guard let json, let data = json.data(using: .utf8),
              let facts = try? JSONDecoder().decode(RunHistoryFacts.self, from: data)
        else {
            return .empty
        }
        return facts
    }
}

/// A non-terminal export still on disk. Next launch infers interruption from this row
/// (UX-26 / architecture run machine); the killed process cannot write the outcome.
public struct OpenRun: Sendable, Equatable {
    public var destinationID: String
    public var metric: MetricID
    public var phase: String
    public var trigger: RunTrigger
    public var startedAtEpoch: TimeInterval
    public var samplesRead: Int
    public var samplesCommitted: Int
    public var samplesAcked: Int

    public init(
        destinationID: String,
        metric: MetricID,
        phase: String,
        trigger: RunTrigger,
        startedAtEpoch: TimeInterval,
        samplesRead: Int = 0,
        samplesCommitted: Int = 0,
        samplesAcked: Int = 0
    ) {
        self.destinationID = destinationID
        self.metric = metric
        self.phase = phase
        self.trigger = trigger
        self.startedAtEpoch = startedAtEpoch
        self.samplesRead = samplesRead
        self.samplesCommitted = samplesCommitted
        self.samplesAcked = samplesAcked
    }
}

public struct RunEvent: Sendable, Equatable {
    public var runID: RunID
    public var outcomeKind: String
    public var detail: String
    public var trigger: RunTrigger
    public var samplesRead: Int
    public var samplesCommitted: Int
    public var samplesAcked: Int
    public var wallTimeEpoch: TimeInterval
    public var errorClass: String?
    public var projectedAtEpoch: TimeInterval?
    public var facts: RunHistoryFacts
    /// The journal row's own key. Every run of one type shares `run-<metric>`, so this
    /// is what tells one run's row from the next (#319). Nil until the row is stored.
    public var journalID: Int64?

    public init(
        runID: RunID,
        outcomeKind: String,
        detail: String,
        trigger: RunTrigger = .manual,
        samplesRead: Int = 0,
        samplesCommitted: Int = 0,
        samplesAcked: Int = 0,
        wallTimeEpoch: TimeInterval = 0,
        errorClass: String? = nil,
        projectedAtEpoch: TimeInterval? = nil,
        facts: RunHistoryFacts = .empty,
        journalID: Int64? = nil
    ) {
        self.runID = runID
        self.outcomeKind = outcomeKind
        self.detail = detail
        self.trigger = trigger
        self.samplesRead = samplesRead
        self.samplesCommitted = samplesCommitted
        self.samplesAcked = samplesAcked
        self.wallTimeEpoch = wallTimeEpoch
        self.errorClass = errorClass
        self.projectedAtEpoch = projectedAtEpoch
        self.facts = facts
        self.journalID = journalID
    }

    public var isProblemOutcome: Bool {
        switch outcomeKind {
        case "success", "successNothingDue", RunEvent.queuedOutcomeKind,
             RunEvent.traceparentAutoDisabledOutcomeKind:
            false
        default:
            true
        }
    }

    /// A destination that was owed this batch but is not attempted from this trigger,
    /// so it is waiting rather than failing. Only ever used on a child row.
    public static let queuedOutcomeKind = "queued"

    /// A delivered local file whose CSV and other copies weren't written (#302).
    public static let sidecarsNotWrittenOutcomeKind = "sidecars_not_written"
    /// `detail` of a `sidecarsNotWrittenOutcomeKind` row when the CSV was written and
    /// only the other copies weren't. Any other detail means the CSV is missing.
    public static let sidecarsCSVWrittenDetail = "csv_written"
    /// A destination refused the trace header, so the batch was sent again without it.
    public static let traceparentAutoDisabledOutcomeKind = "traceparent_auto_disabled"

    /// A note about a delivered batch, not a run of its own. History lists it as one
    /// row, and it takes one place in the cap, so a note that repeats every run can't
    /// grow the list without bound. It is never counted as a delivered run.
    public var isNotice: Bool {
        outcomeKind == Self.sidecarsNotWrittenOutcomeKind
            || outcomeKind == Self.traceparentAutoDisabledOutcomeKind
    }

    /// One of the per-destination rows written under a parent read.
    public var isDestinationChild: Bool {
        facts.parentRunID?.isEmpty == false
    }
}

/// Newest problems first, then remaining runs newest-first. Caps the on-device history list.
/// Ranking applies to parent rows; a read's per-destination children stay with their
/// parent rather than competing with it for the cap.
public enum RunHistory {
    public static func problemsFirst(_ events: [RunEvent], limit: Int = 50) -> [RunEvent] {
        let parents = events.enumerated().filter { !$0.element.isDestinationChild }
        let ranked = parents.sorted { lhs, rhs in
            if lhs.element.isProblemOutcome != rhs.element.isProblemOutcome {
                return lhs.element.isProblemOutcome
            }
            return lhs.offset > rhs.offset
        }
        var childrenByParent: [String: [(offset: Int, element: RunEvent)]] = [:]
        for entry in events.enumerated() where entry.element.isDestinationChild {
            guard let parent = entry.element.facts.parentRunID else { continue }
            childrenByParent[
                childKey(runID: parent, wallTimeEpoch: entry.element.wallTimeEpoch),
                default: []
            ].append((entry.offset, entry.element))
        }
        var rows: [RunEvent] = []
        for parent in ranked.prefix(limit).map(\.element) {
            rows.append(parent)
            let key = childKey(
                runID: parent.runID.rawValue,
                wallTimeEpoch: parent.wallTimeEpoch
            )
            let children = childrenByParent[key] ?? []
            rows.append(contentsOf: children.sorted { $0.offset < $1.offset }.map(\.element))
        }
        return rows
    }

    private static func childKey(runID: String, wallTimeEpoch: TimeInterval) -> String {
        "\(runID)|\(Int(wallTimeEpoch))"
    }
}

public struct EgressEntry: Sendable, Equatable {
    public var destination: String
    public var sampleCount: Int
    public var outcomeKind: String
    public var byteCount: Int
    public var detail: String
    public var wallTimeEpoch: TimeInterval
    public var sequence: Int
    public var previousHash: String
    public var entryHash: String

    public init(
        destination: String,
        sampleCount: Int,
        outcomeKind: String,
        byteCount: Int = 0,
        detail: String = "",
        wallTimeEpoch: TimeInterval = 0,
        sequence: Int = 0,
        previousHash: String = "",
        entryHash: String = ""
    ) {
        self.destination = destination
        self.sampleCount = sampleCount
        self.outcomeKind = outcomeKind
        self.byteCount = byteCount
        self.detail = detail
        self.wallTimeEpoch = wallTimeEpoch
        self.sequence = sequence
        self.previousHash = previousHash
        self.entryHash = entryHash
    }
}

public struct CursorSnapshot: Sendable, Equatable {
    public var metric: MetricID
    public var epoch: UInt32
    public var anchorBlob: Data

    public init(metric: MetricID, epoch: UInt32, anchorBlob: Data) {
        self.metric = metric
        self.epoch = epoch
        self.anchorBlob = anchorBlob
    }
}

public struct CensusRow: Sendable, Equatable {
    public var metric: MetricID
    public var day: String
    public var sampleCount: Int
    public var digest: String

    public init(metric: MetricID, day: String, sampleCount: Int, digest: String) {
        self.metric = metric
        self.day = day
        self.sampleCount = sampleCount
        self.digest = digest
    }
}

public struct EmittedIndexRow: Sendable, Equatable {
    public var uuid: String
    public var metric: MetricID
    public var day: String
    public var digest: String
    public var batchID: BatchID

    public init(uuid: String, metric: MetricID, day: String, digest: String, batchID: BatchID) {
        self.uuid = uuid
        self.metric = metric
        self.day = day
        self.digest = digest
        self.batchID = batchID
    }
}

public enum BatchSequenceError: Error, Sendable, Equatable {
    case exhausted
}

public enum BatchIdentityError: Error, Sendable, Equatable {
    case duplicate(BatchID)
}

public enum FanoutStateError: Error, Sendable, Equatable {
    case duplicateDestination(DestinationID)
    case scopeDestinationMismatch(DestinationID)
    case negativeExpectedRecords(DestinationID)
}

public protocol StateTransaction: AnyObject {
    func loadCursor(metric: MetricID) throws -> CursorSnapshot?
    /// AR-14: durable, installation-scoped batch sequence. Gaps are permitted;
    /// reuse or reset is not.
    func reserveBatchSequence(exporterID: String) throws -> Int
    func loadBackfillCheckpoint(jobID: String) throws -> Data?
    func upsertBackfillCheckpoint(jobID: String, bytes: Data) throws
    func enqueuePending(_ batch: PendingBatch) throws
    func commitBatch(_ batch: PendingBatch, advancing: CursorAdvance) throws
    func enqueueFanout(_ batch: PendingBatch, destinations: [BatchDestination]) throws
    func commitFanout(
        _ batch: PendingBatch,
        destinations: [BatchDestination],
        advancing: CursorAdvance
    ) throws
    func pendingDeliveries(
        destinationID: DestinationID,
        limit: Int
    ) throws -> [PendingDelivery]
    func hasDeliveryObligations(batchID: BatchID) throws -> Bool
    /// #120: the destinations still owed this batch, sorted, so a loss is counted
    /// against each one that never got it and not against one that already has it.
    /// Nil when the batch carries no per-destination obligations at all.
    func outstandingDestinations(batchID: BatchID) throws -> [String]?
    func settleDelivery(_ receipt: DestinationDeliveryReceipt) throws -> DeliverySettlement
    /// Drops every delivery still owed to a destination the person removed (#215).
    /// A batch no other destination is owed is released, and its payload is returned
    /// for the caller to unlink.
    func purgeDeliveries(destinationID: DestinationID) throws -> DeliverySettlement
    /// Batches survive process death until a receipt confirms every expected record.
    func pendingBatches() throws -> [PendingBatch]
    func queuedBytes() throws -> Int
    func loadGaps() throws -> [GapRecord]
    func evict(_ batchID: BatchID, recording: GapRecord) throws
    /// Records the audit row. Reports a release when this receipt alone retires a batch
    /// that carries no per-destination obligations, so the caller can unlink the payload.
    @discardableResult
    func recordDelivery(
        _ receipt: DeliveryReceipt,
        destinationID: DestinationID
    ) throws -> DeliverySettlement
    /// Sum of `accepted` on stored receipts. Used with gaps and pending for
    /// `delivered ∪ gap ⊇ read`.
    func deliveredAccepted() throws -> Int
    /// Audit rows for one batch, one per destination that has acknowledged it.
    func deliveryAudit(batchID: BatchID) throws -> [DeliveryAuditRow]
    func appendJournal(_ event: RunEvent) throws
    func upsertOpenRun(_ run: OpenRun) throws
    func loadOpenRuns() throws -> [OpenRun]
    func closeOpenRun(destinationID: String, metric: MetricID) throws
    func appendFreshnessLatency(_ observation: RunFreshnessLatency) throws
    func loadFreshnessLatencies(
        destinationID: String,
        freshnessClass: FreshnessClass
    ) throws -> [RunFreshnessLatency]
    /// OBS-02: drop runs older than `sinceEpoch`, then anything beyond the most recent
    /// `maximumRuns`. Returns how many rows went, so a caller can assert it happened.
    func pruneJournal(sinceEpoch: TimeInterval, maximumRuns: Int) throws -> Int
    func unprojectedJournal(limit: Int) throws -> [RunEvent]
    /// By journal row, not run ID: every run of one type shares `run-<metric>` (#319).
    func markJournalProjected(journalIDs: [Int64], atEpoch: TimeInterval) throws
    func appendLedger(_ entry: EgressEntry) throws
    func loadLedger() throws -> [EgressEntry]
    func upsertCensus(_ row: CensusRow) throws
    func loadCensus(metric: MetricID, day: String) throws -> CensusRow?
    func loadCensusDays(metric: MetricID) throws -> [String]
    func markDirty(metric: MetricID, day: String) throws
    func dirtyDays(metric: MetricID) throws -> [String]
    func clearDirty(metric: MetricID, day: String) throws
    func upsertEmittedIndex(_ row: EmittedIndexRow) throws
    func loadEmittedIndex(uuid: String) throws -> EmittedIndexRow?
    func removeEmittedIndex(uuid: String) throws
    func loadEmittedIndex(metric: MetricID, day: String) throws -> [EmittedIndexRow]
    /// R-69: the latest day this metric has actually been emitted for, so the browser
    /// can say what was sent from the export's own record rather than from a guess.
    func latestEmittedDay(metric: MetricID) throws -> String?
    /// ADR-HK-7: row count for the 48 MB oldest-day cap (counted at ~40 bytes/row).
    func emittedIndexRowCount() throws -> Int
    func oldestEvictableEmittedDay(excluding metrics: Set<MetricID>) throws -> String?
    func emittedIndexMetrics(day: String, excluding metrics: Set<MetricID>) throws -> [MetricID]
    func removeEmittedIndex(day: String, excluding metrics: Set<MetricID>) throws
    func emittedIndexHorizonDay(excluding metrics: Set<MetricID>) throws -> String?
    func loadIndexHorizonDay() throws -> String?
    func upsertIndexHorizonDay(_ day: String) throws
    func loadVerifiedThroughDay(metric: MetricID) throws -> String?
    func clampVerifiedThroughDay(metric: MetricID, horizonDay: String) throws
    /// #223: the IANA zone every durable day label in this store is a local day in.
    /// Pins `candidate` when none is pinned yet and returns the pinned zone. A store
    /// that already holds day labels without a pin wrote them as UTC days, so it pins
    /// "UTC" instead.
    func pinDayZone(_ candidate: String) throws -> String
    /// #241: pins `zone` after a permanent move, clearing every durable bare day label
    /// written in the old zone (census, dirty days, the emitted index, backfill
    /// checkpoints, the index horizon and the verified-through and current-day marks),
    /// with the cursors and anchor holds that lead back to them, and the queue gaps,
    /// which a re-export would rebuild in the old zone. The caller owes the full
    /// history again, which covers them. Queued batches keep the zone they recorded.
    func repinDayZone(_ zone: String) throws
    /// #204: the last local day whose daily total for `metric` was sent to a destination
    /// that shows today's value live, so a new day, or a destination added later, is sent
    /// today's total even when no new sample arrives.
    func loadCurrentDaySent(destinationID: String, metric: MetricID) throws -> String?
    func saveCurrentDaySent(destinationID: String, metric: MetricID, day: String) throws
    func loadAggregateEmitSeq(bucketKey: String) throws -> Int?
    func upsertAggregateEmitSeq(bucketKey: String, emitSeq: Int) throws
    func loadJournal() throws -> [RunEvent]
    func loadTypeStatus(metric: MetricID) throws -> TypeStatus?
    func upsertTypeStatus(_ status: TypeStatus) throws
    func loadAnchorHold(metric: MetricID) throws -> AnchorHold?
    func upsertAnchorHold(_ hold: AnchorHold) throws
    func clearAnchorHold(metric: MetricID) throws
    func loadAnchorHolds() throws -> [AnchorHold]
    /// SEC-16: `nil` is "no scope was ever stored", which the app migration must be able
    /// to tell apart from a stored scope that happens to grant nothing.
    func loadDestinationScope(destinationID: String) throws -> DestinationExportScope?
    func upsertDestinationScope(_ scope: DestinationExportScope) throws
    /// Per-sink breaker blob (`BreakerSnapshot` JSON). Catch-up reads this so a
    /// one-tap re-export into a still-broken destination cannot evict live data.
    func loadDestinationBreaker(destinationID: String) throws -> Data?
    func upsertDestinationBreaker(destinationID: String, bytes: Data) throws
    func purgeMetricState(metric: MetricID) throws
    /// Clears every table. Returns pending payload paths to unlink after COMMIT (R-43).
    func wipe(atEpoch: TimeInterval) throws -> [String]
}

public protocol StateStore: Sendable {
    /// Synchronous body: no suspension point inside the transaction.
    func transact<T: Sendable>(
        _ body: (any StateTransaction) throws -> T
    ) async throws -> T
    /// R-43: drop durable state. Payload files named by wipe() are unlinked after COMMIT.
    func wipe(atEpoch: TimeInterval) async throws
}

public protocol StatisticsSource: Sendable {
    /// P1D bucket from HealthKit statistics. Unimplemented until the HealthKit wedge.
    func dailyBucket(metric: MetricID, day: String) async throws -> AggregateRecord?
}

public protocol SampleSource: Sendable {
    func page(metric: MetricID, afterAnchor: Data?) async throws -> SamplePage
}

/// On-demand HealthKit characteristic read. Never an anchored sample query (HK-30).
public protocol CharacteristicSource: Sendable {
    func read(metric: MetricID, observedAt: String) async throws -> CharacteristicRecord?
}

/// Date-ranged observations for R-08. Does not use the HealthKit anchored query.
public protocol DayObservationSource: Sendable {
    func samples(metric: MetricID, day: String) async throws -> [SampleRecord]
    /// The category records starting on `day`, for category types (Sleep, Mindful
    /// minutes). Quantity-only sources have none.
    func categories(metric: MetricID, day: String) async throws -> [CategoryRecord]
}

extension DayObservationSource {
    public func categories(metric: MetricID, day: String) async throws -> [CategoryRecord] { [] }
}

/// A date-ranged source that can discover the complete day span available for a metric.
public protocol BoundedDayObservationSource: DayObservationSource {
    func availableDayRange(metric: MetricID) async throws -> ClosedRange<String>?
}

/// Classified destination failure. Call sites must not invent a `RunOutcome`.
public enum DestinationSendError: Error, Sendable, Equatable, LocalizedError {
    case localNetworkDenied
    case destinationUnreachable
    case cancelledBySystem
    case budgetExhausted
    case deviceLocked
    case healthDataRestricted
    case lowPowerMode
    case awaitingUnmetered
    case internalFault(String)

    public var errorClass: ErrorClass {
        switch self {
        case .localNetworkDenied: .localNetworkDenied
        case .destinationUnreachable: .destinationUnreachable
        case .cancelledBySystem: .cancelledBySystem
        case .budgetExhausted: .budgetExhausted
        case .deviceLocked: .deviceLocked
        case .healthDataRestricted: .healthDataRestricted
        case .lowPowerMode: .lowPowerMode
        case .awaitingUnmetered: .awaitingUnmetered
        case .internalFault: .internalFault
        }
    }

    public var errorDescription: String? {
        let copy = ErrorClassManifest.record(for: errorClass).userFacingCopy
        return copy.isEmpty ? nil : copy
    }
}

public protocol DestinationSink: Sendable {
    func send(fileHandle: String, idempotencyKey: BatchID) async throws -> DeliveryReceipt
    /// The destination shows "today's" daily total as a live value (Home Assistant's
    /// state topics), so a new day must reach it even before it has samples (#204).
    var showsCurrentDay: Bool { get }
}

extension DestinationSink {
    public var showsCurrentDay: Bool { false }
}

/// R-40 / DP-6: a classified notice, never prose. `kind` is the registry key the
/// renderer joins on; the stored strings are identifiers the copy interpolates.
/// Adding a title or body here would move user copy to the call site.
public struct UserNotice: Sendable, Equatable {
    public enum Kind: String, Sendable, CaseIterable {
        case destinationVerified
        case destinationPinned
        case destinationRepointed
        case destinationEnabled
        case destinationTrustLost
        case queueEvicted
        case queueExpired
        case queueApproachingLoss
        case exportFailed
        case exportOverdue
        case healthAccessRevoked
        case anchorInvalidated
        case exportInterrupted
    }

    public var kind: Kind
    public var destinationID: String
    public var destination: String
    public var fingerprint: String?
    public var previousFingerprint: String?
    /// Closed error class for UX-32 deep links. Never interpolated into Lock Screen copy.
    public var errorClass: String?
    /// Wall time the interrupted export started. Copy interpolates a clock; never a health value.
    public var startedAtEpoch: TimeInterval?

    public init(
        kind: Kind,
        destinationID: String? = nil,
        destination: String,
        fingerprint: String? = nil,
        previousFingerprint: String? = nil,
        errorClass: String? = nil,
        startedAtEpoch: TimeInterval? = nil
    ) {
        self.kind = kind
        self.destinationID = destinationID ?? destination
        self.destination = destination
        self.fingerprint = fingerprint
        self.previousFingerprint = previousFingerprint
        self.errorClass = errorClass
        self.startedAtEpoch = startedAtEpoch
    }
}

/// Outcome of a notify attempt. Call sites cannot suppress; the OS can still deny (R-40).
public enum NoticeDelivery: Sendable, Equatable {
    case posted
    case skippedAuthorizationDenied
    case skippedRateLimited
    case notRequired
}

/// R-41: no suppression parameter exists, so no call site can decline to notify.
public protocol UserNotifier: Sendable {
    func notify(_ notice: UserNotice) async throws -> NoticeDelivery
}

/// Opaque Keychain (or test-double) reference. The bytes never travel with the handle (AR-18).
public struct SecretHandle: Hashable, Sendable, Codable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

public enum SecretStoreError: Error, Equatable, LocalizedError {
    case notFound
    case emptyHandle
    case emptySecret
    /// The Data Protection keychain refused the operation, most often because the
    /// host is unsigned (`errSecMissingEntitlement`). Callers must not treat this
    /// as a missing item.
    case unavailable
    /// The keychain is sealed because the device has not been unlocked since boot
    /// (`errSecInteractionNotAllowed`). A background wake can hit this; it is a reason
    /// to defer and retry, never a missing credential (#62).
    case locked
    /// Any other keychain status, kept so a failure says what actually happened
    /// instead of passing for a missing item (#62).
    case failed(Int32)

    public var errorDescription: String? {
        switch self {
        case .notFound, .emptyHandle, .emptySecret:
            "The saved credential was not found."
        case .unavailable:
            "Saved credentials are unavailable on this device."
        case .locked:
            "Saved credentials are locked until the device is unlocked."
        case .failed(let status):
            "The credential store reported an error (OSStatus \(status))."
        }
    }
}

/// PSK and similar material. Implementations must not synchronise via iCloud (R-33).
public protocol SecretStore: Sendable {
    func store(_ bytes: [UInt8], handle: SecretHandle) async throws
    func load(_ handle: SecretHandle) async throws -> [UInt8]
    func delete(_ handle: SecretHandle) async throws
    /// R-43: wipe every secret this store owns, not one handle at a time.
    func deleteAll() async throws
}
