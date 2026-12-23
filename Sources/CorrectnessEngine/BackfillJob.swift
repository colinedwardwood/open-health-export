// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import CoreTemporal
import EnginePorts
import FileWriteKit
import Foundation
import WireFormat

public enum BackfillMode: String, Codable, Sendable {
    case aggregateOnly
    case raw
}

public struct BackfillPlan: Codable, Sendable, Equatable {
    public var windowStartDay: String
    public var windowEndDay: String
    public var order: String
    public var chunkTargetSamples: Int
    public var chunkTargetBytes: Int
    public var mode: BackfillMode
    public var metrics: [MetricID]
    public var destinations: [String]

    public init(
        windowStartDay: String,
        windowEndDay: String,
        order: String = "newestFirst",
        chunkTargetSamples: Int = 5_000,
        chunkTargetBytes: Int = 4 * 1_024 * 1_024,
        mode: BackfillMode = .aggregateOnly,
        metrics: [MetricID],
        destinations: [String]
    ) {
        self.windowStartDay = windowStartDay
        self.windowEndDay = windowEndDay
        self.order = order
        self.chunkTargetSamples = chunkTargetSamples
        self.chunkTargetBytes = chunkTargetBytes
        self.mode = mode
        self.metrics = metrics
        self.destinations = destinations
    }
}

public struct BackfillCompletedRange: Codable, Sendable, Equatable {
    public var metric: MetricID
    public var days: [String]
    public var samplesRead: Int

    public init(metric: MetricID, days: [String] = [], samplesRead: Int = 0) {
        self.metric = metric
        self.days = days
        self.samplesRead = samplesRead
    }
}

public struct BackfillCursor: Codable, Sendable, Equatable {
    public var metricIndex: Int
    public var day: String

    public init(metricIndex: Int, day: String) {
        self.metricIndex = metricIndex
        self.day = day
    }
}

public struct BackfillProgress: Codable, Sendable, Equatable {
    public var completed: [BackfillCompletedRange]
    public var cursor: BackfillCursor?
    public var samplesRead: Int
    public var batchesEnqueued: Int
    public var pausedReason: String?

    public init(
        completed: [BackfillCompletedRange] = [],
        cursor: BackfillCursor? = nil,
        samplesRead: Int = 0,
        batchesEnqueued: Int = 0,
        pausedReason: String? = nil
    ) {
        self.completed = completed
        self.cursor = cursor
        self.samplesRead = samplesRead
        self.batchesEnqueued = batchesEnqueued
        self.pausedReason = pausedReason
    }
}

public struct BackfillIntegrity: Codable, Sendable, Equatable {
    public var algorithm: String
    public var value: String

    public init(algorithm: String = "sha256", value: String) {
        self.algorithm = algorithm
        self.value = value
    }
}

public struct BackfillCheckpoint: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int
    public var jobID: String
    public var jobKind: String
    public var createdAt: String
    public var updatedAt: String
    public var hostModel: String
    public var plan: BackfillPlan
    public var progress: BackfillProgress
    public var integrity: BackfillIntegrity

    public init(
        jobID: String,
        createdAt: String,
        hostModel: String,
        plan: BackfillPlan
    ) throws {
        schemaVersion = Self.currentSchemaVersion
        self.jobID = jobID
        jobKind = "backfill"
        self.createdAt = createdAt
        updatedAt = createdAt
        self.hostModel = hostModel
        self.plan = plan
        progress = BackfillProgress(
            completed: plan.metrics.map { BackfillCompletedRange(metric: $0) }
        )
        integrity = BackfillIntegrity(value: "")
        try reseal()
    }

    public mutating func reseal() throws {
        integrity = BackfillIntegrity(value: "")
        integrity.value = ContentSHA256.hex(try unsignedBytes())
    }

    public func validated() throws -> BackfillCheckpoint {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw BackfillError.unsupportedSchema(schemaVersion)
        }
        guard jobKind == "backfill", integrity.algorithm == "sha256" else {
            throw BackfillError.corruptCheckpoint
        }
        var unsigned = self
        let expected = unsigned.integrity.value
        unsigned.integrity.value = ""
        guard expected == ContentSHA256.hex(try unsigned.unsignedBytes()) else {
            throw BackfillError.corruptCheckpoint
        }
        _ = try ReconcilePlanner.days(
            from: plan.windowStartDay,
            through: plan.windowEndDay
        )
        guard plan.order == "newestFirst",
              plan.chunkTargetSamples > 0,
              plan.chunkTargetBytes > 0,
              !plan.metrics.isEmpty,
              !plan.destinations.isEmpty
        else {
            throw BackfillError.invalidPlan
        }
        return self
    }

    public static func read(from url: URL) throws -> BackfillCheckpoint {
        try decodeValidating(Data(contentsOf: url)).checkpoint
    }

    public static func decodeValidating(_ data: Data) throws -> (
        checkpoint: BackfillCheckpoint,
        upgradedFromV1: Bool
    ) {
        let raw = try JSONSerialization.jsonObject(with: data)
        let version = (raw as? [String: Any])?["schemaVersion"] as? Int
        if version == 1 {
            let legacy = try JSONDecoder().decode(BackfillCheckpointV1.self, from: data)
            try legacy.verifyIntegrity()
            var upgraded = try legacy.upgraded()
            try upgraded.reseal()
            return (upgraded, true)
        }
        let decoded = try JSONDecoder().decode(BackfillCheckpoint.self, from: data)
        return (try decoded.validated(), false)
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(self)
        data.append(0x0A)
        return data
    }

    private func unsignedBytes() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }
}

public struct BackfillChunkResult: Sendable, Equatable {
    public var samplesRead: Int
    public var batchesEnqueued: Int

    public init(samplesRead: Int, batchesEnqueued: Int) {
        self.samplesRead = samplesRead
        self.batchesEnqueued = batchesEnqueued
    }
}

public protocol BackfillChunkProcessor: Sendable {
    func process(
        metric: MetricID,
        days: [String],
        mode: BackfillMode
    ) async throws -> BackfillChunkResult
}

public enum BackfillError: Error, Equatable {
    case unsupportedSchema(Int)
    case corruptCheckpoint
    case invalidPlan
}

/// R-11: resumable, newest-first backfill. A day is marked complete only after
/// its processor returns, so abrupt termination can repeat at most one chunk
/// and can never skip a range. This state never reads or advances live anchors.
public struct BackfillJob: Sendable {
    public var checkpointURL: URL
    public var processor: any BackfillChunkProcessor
    public var clock: any Clock
    public var store: (any StateStore)?
    public var deferForLowPower: Bool
    public var deferForThermal: Bool
    /// The zone this job's day labels are in. With a store, every checkpoint write
    /// checks it is still pinned, so a job a re-pin overtook stops (#241).
    public var dayZone: String?

    public init(
        checkpointURL: URL,
        processor: any BackfillChunkProcessor,
        clock: any Clock = SystemClock(),
        store: (any StateStore)? = nil,
        deferForLowPower: Bool = false,
        deferForThermal: Bool = false,
        dayZone: String? = nil
    ) {
        self.checkpointURL = checkpointURL
        self.processor = processor
        self.clock = clock
        self.store = store
        self.deferForLowPower = deferForLowPower
        self.deferForThermal = deferForThermal
        self.dayZone = dayZone
    }

    public func create(_ checkpoint: BackfillCheckpoint) async throws {
        guard !FileManager.default.fileExists(atPath: checkpointURL.path) else {
            throw BackfillError.invalidPlan
        }
        try await persist(checkpoint)
    }

    @discardableResult
    public func run(
        onProgress: (@Sendable (String) async -> Void)? = nil
    ) async throws -> BackfillCheckpoint {
        var checkpoint = try await load()
        if let parked = parkReason() {
            checkpoint.progress.pausedReason = parked
            try await persist(&checkpoint)
            return checkpoint
        }
        let days = try ReconcilePlanner.days(
            from: checkpoint.plan.windowStartDay,
            through: checkpoint.plan.windowEndDay
        ).reversed()
        let allDays = Array(days)
        let typeCount = checkpoint.plan.metrics.count

        for (metricIndex, metric) in checkpoint.plan.metrics.enumerated() {
            let completed = Set(
                checkpoint.progress.completed.first { $0.metric == metric }?.days ?? []
            )
            for day in allDays where !completed.contains(day) {
                try Task.checkCancellation()
                let months = try ArchiveMonthProgress.completedCount(
                    from: checkpoint.plan.windowStartDay,
                    through: checkpoint.plan.windowEndDay,
                    metrics: checkpoint.plan.metrics,
                    completed: checkpoint.progress.completed
                )
                await onProgress?(
                    NamedWorkProgress.archive(
                        completedMonths: months.completed,
                        totalMonths: months.total,
                        type: metricIndex + 1,
                        types: typeCount
                    )
                )
                if let store {
                    let queued = try await store.transact { try $0.queuedBytes() }
                    if !CatchUpAdmission.allows(queuedBytes: queued) {
                        checkpoint.progress.pausedReason = CatchUpAdmission.parkedJournalDetail
                        try await persist(&checkpoint)
                        return checkpoint
                    }
                    let breakerBlocked = try await store.transact { tx -> Bool in
                        for destinationID in checkpoint.plan.destinations {
                            let snapshot = RetryPolicy.age(
                                snapshot: try DestinationBreaker.load(
                                    from: tx,
                                    destinationID: destinationID
                                ),
                                now: clock.now()
                            )
                            if !CatchUpAdmission.allows(breaker: snapshot) {
                                return true
                            }
                        }
                        return false
                    }
                    if breakerBlocked {
                        checkpoint.progress.pausedReason = CatchUpAdmission.destinationParkedJournalDetail
                        try await persist(&checkpoint)
                        return checkpoint
                    }
                }
                checkpoint.progress.cursor = BackfillCursor(
                    metricIndex: metricIndex,
                    day: day
                )
                checkpoint.progress.pausedReason = nil
                try await persist(&checkpoint)

                let result: BackfillChunkResult
                do {
                    result = try await processor.process(
                        metric: metric,
                        days: [day],
                        mode: checkpoint.plan.mode
                    )
                } catch is CancellationError {
                    checkpoint.progress.pausedReason = "cancelled"
                    try await persist(&checkpoint)
                    throw CancellationError()
                } catch {
                    // Health never asked about this type (#296): the day stays unread.
                    checkpoint.progress.pausedReason = error is SourceAccessNotDetermined
                        ? "health_access_not_determined"
                        : "processor_error"
                    try await persist(&checkpoint)
                    throw error
                }

                checkpoint.progress.samplesRead += result.samplesRead
                checkpoint.progress.batchesEnqueued += result.batchesEnqueued
                if let index = checkpoint.progress.completed.firstIndex(
                    where: { $0.metric == metric }
                ) {
                    checkpoint.progress.completed[index].days.append(day)
                    checkpoint.progress.completed[index].days.sort()
                    checkpoint.progress.completed[index].samplesRead += result.samplesRead
                } else {
                    checkpoint.progress.completed.append(
                        BackfillCompletedRange(
                            metric: metric,
                            days: [day],
                            samplesRead: result.samplesRead
                        )
                    )
                }
                try await persist(&checkpoint)
            }
        }
        checkpoint.progress.cursor = nil
        checkpoint.progress.pausedReason = nil
        // The completed checkpoint and its manifest land together, both before a re-pin
        // or neither (#241).
        try await whileZonePinned {
            try await persist(&checkpoint)
            try ArchiveCompletionManifest.make(from: checkpoint).write(
                to: ArchiveCompletionManifest.url(adjacentToCheckpoint: checkpointURL)
            )
        }
        return checkpoint
    }

    private func parkReason() -> String? {
        if deferForLowPower { return CatchUpAdmission.lowPowerParkedJournalDetail }
        if deferForThermal { return CatchUpAdmission.thermalParkedJournalDetail }
        return nil
    }

    /// Under the same zone check as a write: a re-pin between `create` and `run` has
    /// removed the checkpoint, and that is a zone change to report, not a missing file.
    private func load() async throws -> BackfillCheckpoint {
        try await whileZonePinned { try await read() }
    }

    private func read() async throws -> BackfillCheckpoint {
        let onDisk = try Data(contentsOf: checkpointURL)
        let decoded = try BackfillCheckpoint.decodeValidating(onDisk)
        if let store {
            let mirrored = try await store.transact {
                try $0.loadBackfillCheckpoint(jobID: decoded.checkpoint.jobID)
            }
            guard let mirrored, mirrored == onDisk else {
                throw BackfillError.corruptCheckpoint
            }
        }
        if decoded.upgradedFromV1 {
            try await persist(decoded.checkpoint)
        }
        return decoded.checkpoint
    }

    private func persist(_ checkpoint: inout BackfillCheckpoint) async throws {
        checkpoint.updatedAt = clock.now().ISO8601Format()
        try checkpoint.reseal()
        try await persist(checkpoint)
    }

    private func persist(_ checkpoint: BackfillCheckpoint) async throws {
        try await whileZonePinned { try await write(checkpoint) }
    }

    /// `body` under `DayZone.whilePinned` when this job knows its zone and store.
    private func whileZonePinned<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        guard let store, let dayZone else { return try await body() }
        return try await DayZone.whilePinned(dayZone, in: store, body)
    }

    private func write(_ checkpoint: BackfillCheckpoint) async throws {
        let bytes = try checkpoint.encoded()
        try FileWriteKit.writeAtomically(bytes, to: checkpointURL)
        if let store {
            try await store.transact {
                try $0.upsertBackfillCheckpoint(jobID: checkpoint.jobID, bytes: bytes)
            }
        }
    }
}

/// On-disk schema 1 (no per-type sample counts). Read path upgrades to schema 2.
private struct BackfillCompletedRangeV1: Codable {
    var metric: MetricID
    var days: [String]
}

private struct BackfillProgressV1: Codable {
    var completed: [BackfillCompletedRangeV1]
    var cursor: BackfillCursor?
    var samplesRead: Int
    var batchesEnqueued: Int
    var pausedReason: String?
}

private struct BackfillCheckpointV1: Codable {
    var schemaVersion: Int
    var jobID: String
    var jobKind: String
    var createdAt: String
    var updatedAt: String
    var hostModel: String
    var plan: BackfillPlan
    var progress: BackfillProgressV1
    var integrity: BackfillIntegrity

    func verifyIntegrity() throws {
        guard schemaVersion == 1, jobKind == "backfill", integrity.algorithm == "sha256" else {
            throw BackfillError.corruptCheckpoint
        }
        var unsigned = self
        let expected = unsigned.integrity.value
        unsigned.integrity.value = ""
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard expected == ContentSHA256.hex(try encoder.encode(unsigned)) else {
            throw BackfillError.corruptCheckpoint
        }
    }

    func upgraded() throws -> BackfillCheckpoint {
        var next = try BackfillCheckpoint(
            jobID: jobID,
            createdAt: createdAt,
            hostModel: hostModel,
            plan: plan
        )
        next.updatedAt = updatedAt
        next.progress = BackfillProgress(
            completed: progress.completed.map {
                BackfillCompletedRange(metric: $0.metric, days: $0.days, samplesRead: 0)
            },
            cursor: progress.cursor,
            samplesRead: progress.samplesRead,
            batchesEnqueued: progress.batchesEnqueued,
            pausedReason: progress.pausedReason
        )
        return next
    }
}
