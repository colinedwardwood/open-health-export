// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import Foundation
import MetricCatalog

public struct WireEnvelope: Sendable, Equatable {
    public var exporterId: String
    public var seq: Int
    public var emittedAt: String
    public var observedAt: String
    public var reason: String
    public var producerName: String
    public var producerVersion: String
    public var mode: String
    public var spec: String
    public var specVersion: String
    public var demo: Bool
    public var completeThrough: String?
    public var verifiedThrough: String?
    public var tzDatabaseVersion: String?

    /// What this app writes in a batch header's `producer.name` and `spec`.
    public static let appProducerName = "open-health-exporter"
    public static let wireSpec = "ohe.wire/1"
    /// The `specVersion` every batch header carries. A test keeps it equal to the schema's.
    public static let wireSpecVersion = "1.0"

    public init(
        exporterId: String,
        seq: Int,
        emittedAt: String,
        observedAt: String,
        reason: String = "delta",
        producerName: String = WireEnvelope.appProducerName,
        producerVersion: String = "0.1.0",
        mode: String = "samples",
        spec: String = WireEnvelope.wireSpec,
        specVersion: String = WireEnvelope.wireSpecVersion,
        demo: Bool = false,
        completeThrough: String? = nil,
        verifiedThrough: String? = nil,
        tzDatabaseVersion: String? = nil
    ) {
        self.exporterId = exporterId
        self.seq = seq
        self.emittedAt = emittedAt
        self.observedAt = observedAt
        self.reason = reason
        self.producerName = producerName
        self.producerVersion = producerVersion
        self.mode = mode
        self.spec = spec
        self.specVersion = specVersion
        self.demo = demo
        self.completeThrough = completeThrough
        self.verifiedThrough = verifiedThrough
        self.tzDatabaseVersion = tzDatabaseVersion
    }
}

public enum NativeWire {
    /// RFC 9562 UUIDv7 delivery identity. The clock and random UUID are inputs
    /// so deterministic encoder tests do not need ambient time or randomness.
    public static func mintBatchID(at date: Date, randomness: UUID = UUID()) -> BatchID {
        let rawMilliseconds = date.timeIntervalSince1970 * 1_000
        let milliseconds = UInt64(
            max(0, min(rawMilliseconds, Double(0xffff_ffff_ffff)))
        )
        var bytes = withUnsafeBytes(of: randomness.uuid) { Array($0) }
        bytes[0] = UInt8(truncatingIfNeeded: milliseconds >> 40)
        bytes[1] = UInt8(truncatingIfNeeded: milliseconds >> 32)
        bytes[2] = UInt8(truncatingIfNeeded: milliseconds >> 24)
        bytes[3] = UInt8(truncatingIfNeeded: milliseconds >> 16)
        bytes[4] = UInt8(truncatingIfNeeded: milliseconds >> 8)
        bytes[5] = UInt8(truncatingIfNeeded: milliseconds)
        bytes[6] = 0x70 | (bytes[6] & 0x0f)
        bytes[8] = 0x80 | (bytes[8] & 0x3f)
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return BatchID(
            rawValue: "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20))"
        )
    }

    /// Stable fixture identity for tests that need repeatable encoder inputs.
    /// Production delivery paths must use `mintBatchID(at:)`.
    public static func deterministicFixtureBatchID(
        metric: MetricID,
        anchorBlob: Data
    ) -> BatchID {
        deterministicFixtureBatchID(
            metric: metric,
            anchorBlob: anchorBlob,
            aggregateVersions: []
        )
    }

    public static func deterministicFixtureBatchID(
        metric: MetricID,
        anchorBlob: Data,
        aggregateVersions: [String]
    ) -> BatchID {
        var material = Data(metric.rawValue.utf8)
        material.append(0)
        material.append(anchorBlob)
        for version in aggregateVersions.sorted() {
            material.append(0)
            material.append(Data(version.utf8))
        }
        let digest = SHA256.hash(material)
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        let id = "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20))"
        return BatchID(rawValue: String(id))
    }

    public static let demoFilePrefix = "DEMO-"

    /// Kinds `exportruncheck` counts as structural T1/T2 input (not paged as quantities).
    public static let volumeStructuralKinds: Set<String> = [
        "sample.category",
        "sample.correlation",
        "workout",
        "sample.stateOfMind",
        "sample.ecg",
        "series.ecgVoltage",
        "series.heartbeat",
        "series.workoutRoute",
        "series.workoutMetric",
        "sample.audiogram",
        "medicationDose",
        "tombstone",
    ]

    public static func outputFileName(batchID: BatchID, demo: Bool) -> String {
        "\(demo ? demoFilePrefix : "")\(batchID.rawValue).ndjson"
    }

    public static func payloadIsDemo(_ data: Data) -> Bool {
        guard let first = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first else {
            return false
        }
        return first.contains("\"demo\":true")
    }

    public static func payloadIsDemo(at url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var reader = NDJSONLineReader(handle: handle)
        guard let first = try reader.next() else { return false }
        return payloadIsDemo(first)
    }

    public static func countRecords(in text: String) -> Int {
        text.split(whereSeparator: \.isNewline).filter { line in
            if line.isEmpty { return false }
            if line.contains("\"kind\":\"batch.header\"") { return false }
            if line.contains("\"kind\":\"batch.footer\"") { return false }
            return true
        }.count
    }

    public static func countRecords(in data: Data) -> Int {
        countLines(in: data) { line in
            guard !line.isEmpty else { return false }
            if line.range(of: headerKind) != nil { return false }
            if line.range(of: footerKind) != nil { return false }
            return true
        }
    }

    public static func countQuantityRecords(in data: Data) -> Int {
        volumeReceiptCounts(in: data).quantityRecords
    }

    /// Quantity lines plus every non-framing record, in one NDJSON walk.
    public static func volumeReceiptCounts(in data: Data) -> (
        quantityRecords: Int,
        acceptedRecords: Int
    ) {
        var quantityRecords = 0
        var acceptedRecords = 0
        enumerateLines(in: data) { line in
            guard !line.isEmpty else { return }
            if line.range(of: headerKind) != nil { return }
            if line.range(of: footerKind) != nil { return }
            acceptedRecords += 1
            if line.range(of: quantityKind) != nil {
                quantityRecords += 1
            }
        }
        return (quantityRecords, acceptedRecords)
    }

    public static func volumeReceiptCounts(at url: URL) throws -> (
        quantityRecords: Int,
        acceptedRecords: Int
    ) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var reader = NDJSONLineReader(handle: handle)
        var quantityRecords = 0
        var acceptedRecords = 0
        while let line = try reader.next() {
            guard !line.isEmpty else { continue }
            if line.range(of: headerKind) != nil { continue }
            if line.range(of: footerKind) != nil { continue }
            acceptedRecords += 1
            if line.range(of: quantityKind) != nil {
                quantityRecords += 1
            }
        }
        return (quantityRecords, acceptedRecords)
    }

    public static func countRecords(at url: URL) throws -> Int {
        try volumeReceiptCounts(at: url).acceptedRecords
    }

    private static let headerKind = Data(#""kind":"batch.header""#.utf8)
    private static let footerKind = Data(#""kind":"batch.footer""#.utf8)
    private static let quantityKind = Data(#""kind":"sample.quantity""#.utf8)

    private static func countLines(in data: Data, where matches: (Data) -> Bool) -> Int {
        var count = 0
        enumerateLines(in: data) { line in
            if matches(line) { count += 1 }
        }
        return count
    }

    static func enumerateLines(in data: Data, body: (Data) -> Void) {
        var start = data.startIndex
        while start < data.endIndex {
            var end = start
            while end < data.endIndex, data[end] != 0x0A {
                end = data.index(after: end)
            }
            var line = data[start..<end]
            if line.last == 0x0D {
                line = line.dropLast()
            }
            body(line)
            start = end < data.endIndex ? data.index(after: end) : end
        }
    }

    public static func encode(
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
        aggregates: [AggregateRecord] = [],
        characteristics: [CharacteristicRecord] = [],
        metric: MetricID,
        batchID: BatchID,
        envelope: WireEnvelope
    ) throws -> Data {
        var out = Data()
        try writeEncoded(
            samples: samples,
            categories: categories,
            correlations: correlations,
            workouts: workouts,
            minds: minds,
            electrocardiograms: electrocardiograms,
            audiograms: audiograms,
            medicationDoses: medicationDoses,
            series: series,
            tombstones: tombstones,
            aggregates: aggregates,
            characteristics: characteristics,
            metric: metric,
            batchID: batchID,
            envelope: envelope,
            emit: { out.append($0) }
        )
        return out
    }

    /// Streams exactly the bytes the `Data` overload returns into `handle`, one record
    /// at a time. A full T1 page encoded in memory costs three simultaneous copies of
    /// itself — the `[String]` lines, the body, and the assembled payload — which is
    /// what pushed R-74's 100 MiB ceiling to 141 MiB. Use this on the delivery path.
    @discardableResult
    public static func encode(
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
        aggregates: [AggregateRecord] = [],
        characteristics: [CharacteristicRecord] = [],
        metric: MetricID,
        batchID: BatchID,
        envelope: WireEnvelope,
        to handle: FileHandle
    ) throws -> Int {
        try writeEncoded(
            samples: samples,
            categories: categories,
            correlations: correlations,
            workouts: workouts,
            minds: minds,
            electrocardiograms: electrocardiograms,
            audiograms: audiograms,
            medicationDoses: medicationDoses,
            series: series,
            tombstones: tombstones,
            aggregates: aggregates,
            characteristics: characteristics,
            metric: metric,
            batchID: batchID,
            envelope: envelope,
            emit: { try handle.write(contentsOf: $0) }
        )
    }

    private static let encodeFlushBytes = 64 * 1_024

    /// Single source of the wire bytes. `emit` receives them in order, in chunks; the
    /// footer digest covers the record lines only, so it is hashed as it is written.
    @discardableResult
    private static func writeEncoded(
        samples: [SampleRecord],
        categories: [CategoryRecord],
        correlations: [CorrelationRecord],
        workouts: [WorkoutRecord],
        minds: [StateOfMindRecord],
        electrocardiograms: [ECGRecord],
        audiograms: [AudiogramRecord],
        medicationDoses: [MedicationDoseRecord],
        series: [SeriesRecord],
        tombstones: [TombstoneRecord],
        aggregates: [AggregateRecord],
        characteristics: [CharacteristicRecord],
        metric: MetricID,
        batchID: BatchID,
        envelope: WireEnvelope,
        emit: (Data) throws -> Void
    ) throws -> Int {
        let recordCount = samples.count + categories.count + correlations.count
            + workouts.count + minds.count + electrocardiograms.count
            + audiograms.count + medicationDoses.count + series.count
            + tombstones.count + aggregates.count + characteristics.count

        var buffer = Data()
        buffer.reserveCapacity(encodeFlushBytes + 1_024)
        var bodyHasher = SHA256.Hasher()
        var byteCount = 0

        func flush() throws {
            guard !buffer.isEmpty else { return }
            try emit(buffer)
            buffer.removeAll(keepingCapacity: true)
        }

        func append(_ line: String, hashed: Bool) throws {
            var data = Data(line.utf8)
            data.append(0x0A)
            if hashed { bodyHasher.update(data) }
            byteCount += data.count
            buffer.append(data)
            if buffer.count >= encodeFlushBytes { try flush() }
        }

        /// Sorting a copy is the one array the page still pays for; the encoded lines
        /// are no longer accumulated, which is where the real footprint was.
        func appendRecords<T>(
            _ items: [T],
            by areInIncreasingOrder: (T, T) throws -> Bool,
            line: (T) throws -> String
        ) throws {
            for item in try items.sorted(by: areInIncreasingOrder) {
                try append(try line(item), hashed: true)
            }
        }

        try append(
            try encodeHeader(
                batchID: batchID,
                envelope: envelope,
                types: headerTypes(
                    metric: metric,
                    samples: samples,
                    categories: categories,
                    correlations: correlations,
                    workouts: workouts,
                    minds: minds,
                    electrocardiograms: electrocardiograms,
                    audiograms: audiograms,
                    medicationDoses: medicationDoses,
                    characteristics: characteristics
                ),
                recordCount: recordCount
            ),
            hashed: false
        )

        try appendRecords(samples) { lhs, rhs in
            (lhs.start, lhs.key.uuid.lowercased()) < (rhs.start, rhs.key.uuid.lowercased())
        } line: {
            try encodeQuantity($0, metric: $0.metric, envelope: envelope)
        }
        try appendRecords(categories) { lhs, rhs in
            (lhs.start, lhs.key.uuid.lowercased()) < (rhs.start, rhs.key.uuid.lowercased())
        } line: {
            try encodeCategory($0, envelope: envelope)
        }
        try appendRecords(correlations) {
            $0.key.uuid.lowercased() < $1.key.uuid.lowercased()
        } line: {
            try encodeCorrelation($0, envelope: envelope)
        }
        try appendRecords(workouts) { lhs, rhs in
            (lhs.start, lhs.key.uuid.lowercased()) < (rhs.start, rhs.key.uuid.lowercased())
        } line: {
            try encodeWorkout($0, envelope: envelope)
        }
        try appendRecords(minds) { lhs, rhs in
            (lhs.start, lhs.key.uuid.lowercased()) < (rhs.start, rhs.key.uuid.lowercased())
        } line: {
            try encodeStateOfMind($0, envelope: envelope)
        }
        try appendRecords(electrocardiograms) { lhs, rhs in
            (lhs.start, lhs.key.uuid.lowercased()) < (rhs.start, rhs.key.uuid.lowercased())
        } line: {
            try encodeECG($0, envelope: envelope)
        }
        try appendRecords(audiograms) { lhs, rhs in
            (lhs.start, lhs.key.uuid.lowercased()) < (rhs.start, rhs.key.uuid.lowercased())
        } line: {
            try encodeAudiogram($0, envelope: envelope)
        }
        try appendRecords(medicationDoses) { lhs, rhs in
            (lhs.start, lhs.key.uuid.lowercased()) < (rhs.start, rhs.key.uuid.lowercased())
        } line: {
            try encodeMedicationDose($0, envelope: envelope)
        }
        try appendRecords(series) { lhs, rhs in
            (lhs.parentUUID.lowercased(), lhs.payload.wireKind, lhs.chunkIndex)
                < (rhs.parentUUID.lowercased(), rhs.payload.wireKind, rhs.chunkIndex)
        } line: {
            try encodeSeries($0, envelope: envelope)
        }
        try appendRecords(tombstones) {
            $0.key.uuid.lowercased() < $1.key.uuid.lowercased()
        } line: {
            try encodeTombstone($0, metric: metric, envelope: envelope)
        }
        try appendRecords(aggregates) { lhs, rhs in
            (lhs.bucketStart, lhs.bucketKey) < (rhs.bucketStart, rhs.bucketKey)
        } line: {
            try encodeAggregate($0, envelope: envelope)
        }
        try appendRecords(characteristics) {
            $0.characteristicId < $1.characteristicId
        } line: {
            try encodeCharacteristic($0, envelope: envelope)
        }

        let digest = "sha256:" + bodyHasher.finalize()
            .map { String(format: "%02x", $0) }
            .joined()
        try append(
            try encodeFooter(
                batchID: batchID,
                sampleCount: samples.count,
                categoryCount: categories.count,
                correlationCount: correlations.count,
                workoutCount: workouts.count,
                mindCount: minds.count,
                ecgCount: electrocardiograms.count,
                audiogramCount: audiograms.count,
                medicationCount: medicationDoses.count,
                seriesCounts: Dictionary(
                    grouping: series,
                    by: { $0.payload.wireKind }
                ).mapValues(\.count),
                tombstoneCount: tombstones.count,
                canaryCount: 0,
                digest: digest,
                aggregateCount: aggregates.count,
                characteristicCount: characteristics.count
            ),
            hashed: false
        )
        try flush()
        return byteCount
    }

    public static func encode(_ sample: SampleRecord, envelope: WireEnvelope) throws -> String {
        try encodeQuantity(sample, metric: sample.metric, envelope: envelope)
    }

    public static func encode(_ category: CategoryRecord, envelope: WireEnvelope) throws -> String {
        try encodeCategory(category, envelope: envelope)
    }

    public static func encode(
        _ correlation: CorrelationRecord,
        envelope: WireEnvelope
    ) throws -> String {
        try encodeCorrelation(correlation, envelope: envelope)
    }

    public static func encode(_ workout: WorkoutRecord, envelope: WireEnvelope) throws -> String {
        try encodeWorkout(workout, envelope: envelope)
    }

    public static func encode(_ mind: StateOfMindRecord, envelope: WireEnvelope) throws -> String {
        try encodeStateOfMind(mind, envelope: envelope)
    }

    public static func encode(_ ecg: ECGRecord, envelope: WireEnvelope) throws -> String {
        try encodeECG(ecg, envelope: envelope)
    }

    public static func encode(_ audiogram: AudiogramRecord, envelope: WireEnvelope) throws -> String {
        try encodeAudiogram(audiogram, envelope: envelope)
    }

    public static func encode(_ dose: MedicationDoseRecord, envelope: WireEnvelope) throws -> String {
        try encodeMedicationDose(dose, envelope: envelope)
    }

    public static func encode(_ series: SeriesRecord, envelope: WireEnvelope) throws -> String {
        try encodeSeries(series, envelope: envelope)
    }

    public static func encode(
        _ tombstone: TombstoneRecord,
        envelope: WireEnvelope
    ) throws -> String {
        try encodeTombstone(
            tombstone,
            metric: tombstone.metric,
            envelope: envelope
        )
    }

    public static func encodeCanary(code: String, batchID: BatchID, envelope: WireEnvelope) throws -> Data {
        var canaryEnvelope = envelope
        canaryEnvelope.reason = "destinationTest"
        let line = try encodeCanaryLine(code: code, envelope: canaryEnvelope)
        var body = Data()
        body.append(contentsOf: line.utf8)
        body.append(0x0A)
        let digest = "sha256:" + SHA256.hex(body)
        let header = try encodeHeader(
            batchID: batchID,
            envelope: canaryEnvelope,
            types: [],
            recordCount: 1
        )
        let footer = try encodeFooter(
            batchID: batchID,
            sampleCount: 0,
            tombstoneCount: 0,
            canaryCount: 1,
            digest: digest
        )
        var out = Data()
        out.append(contentsOf: header.utf8)
        out.append(0x0A)
        out.append(body)
        out.append(contentsOf: footer.utf8)
        out.append(0x0A)
        return out
    }

    /// Rebuilds header, kept record lines, and footer digest from one canonical
    /// batch so a destination with a narrower grant receives only its records.
    public static func project(
        from source: URL,
        to dest: URL,
        keepingRecord: (Data) throws -> Bool
    ) throws -> Int {
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        var reader = NDJSONLineReader(handle: handle)
        var headerLine: Data?
        var footerLine: Data?
        var kept: [Data] = []
        var kinds: [String: Int] = [:]
        while let line = try reader.next() {
            guard !line.isEmpty else { continue }
            if line.range(of: headerKind) != nil {
                headerLine = line
                continue
            }
            if line.range(of: footerKind) != nil {
                footerLine = line
                continue
            }
            guard try keepingRecord(line) else { continue }
            kept.append(line)
            if let kind = jsonString(line, "kind") {
                kinds[kind, default: 0] += 1
            }
        }
        guard let headerLine, let footerLine else {
            throw WireError.malformedBatch
        }
        var hasher = SHA256.Hasher()
        var body = Data()
        body.reserveCapacity(kept.reduce(0) { $0 + $1.count + 1 })
        for line in kept {
            var record = line
            record.append(0x0A)
            hasher.update(record)
            body.append(record)
        }
        let digest = "sha256:" + hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let header = try rewriteHeader(headerLine, recordCount: kept.count)
        let footer = try rewriteFooter(footerLine, counts: kinds, digest: digest)
        var out = Data()
        out.append(contentsOf: header.utf8)
        out.append(0x0A)
        out.append(body)
        out.append(contentsOf: footer.utf8)
        out.append(0x0A)
        try out.write(to: dest, options: .atomic)
        return kept.count
    }

    private static func jsonString(_ line: Data, _ key: String) -> String? {
        guard
            let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
        else {
            return nil
        }
        return object[key] as? String
    }

    private static func rewriteHeader(_ line: Data, recordCount: Int) throws -> String {
        let object = try JSONSerialization.jsonObject(with: line)
        guard case .object(var fields) = try CanonicalJSON.parse(object) else {
            throw WireError.malformedBatch
        }
        fields["recordCount"] = .integer(recordCount)
        return try CanonicalJSON.object(fields).serialized()
    }

    private static func rewriteFooter(
        _ line: Data,
        counts: [String: Int],
        digest: String
    ) throws -> String {
        let object = try JSONSerialization.jsonObject(with: line)
        guard case .object(var fields) = try CanonicalJSON.parse(object) else {
            throw WireError.malformedBatch
        }
        fields["contentDigest"] = .string(digest)
        var encoded: [String: CanonicalJSON] = [:]
        for (kind, count) in counts.sorted(by: { $0.key < $1.key }) where count > 0 {
            encoded[kind] = .integer(count)
        }
        fields["counts"] = .object(encoded)
        return try CanonicalJSON.object(fields).serialized()
    }
}

public enum WireError: Error, Equatable {
    case utf8
    case nonFiniteNumber
    case invertedInterval
    case documentExceedsByteLimit
    case malformedBatch
}

private extension NativeWire {
    static func encodeHeader(
        batchID: BatchID,
        envelope: WireEnvelope,
        types: [String],
        recordCount: Int
    ) throws -> String {
        var object: [String: CanonicalJSON] = [
            "batchId": .string(batchID.rawValue),
            "emittedAt": .string(envelope.emittedAt),
            "exporterId": .string(envelope.exporterId),
            "kind": .string("batch.header"),
            "mode": .string(envelope.mode),
            "producer": .object([
                "name": .string(envelope.producerName),
                "version": .string(envelope.producerVersion),
            ]),
            "reason": .string(envelope.reason),
            "recordCount": .integer(recordCount),
            "seq": .integer(envelope.seq),
            "spec": .string(envelope.spec),
            "specVersion": .string(envelope.specVersion),
            "types": .array(types.map { .string($0) }),
        ]
        if envelope.demo {
            object["demo"] = .bool(true)
        }
        if let completeThrough = envelope.completeThrough {
            object["completeThrough"] = .string(completeThrough)
        }
        if let verifiedThrough = envelope.verifiedThrough {
            object["verifiedThrough"] = .string(verifiedThrough)
        }
        if let tzDatabaseVersion = envelope.tzDatabaseVersion, !tzDatabaseVersion.isEmpty {
            object["tzDatabaseVersion"] = .string(tzDatabaseVersion)
        }
        return try CanonicalJSON.object(object).serialized()
    }

    static func encodeFooter(
        batchID: BatchID,
        sampleCount: Int,
        categoryCount: Int = 0,
        correlationCount: Int = 0,
        workoutCount: Int = 0,
        mindCount: Int = 0,
        ecgCount: Int = 0,
        audiogramCount: Int = 0,
        medicationCount: Int = 0,
        seriesCounts: [String: Int] = [:],
        tombstoneCount: Int,
        canaryCount: Int,
        digest: String,
        aggregateCount: Int = 0,
        characteristicCount: Int = 0
    ) throws -> String {
        var counts: [String: CanonicalJSON] = [:]
        if sampleCount > 0 {
            counts["sample.quantity"] = .integer(sampleCount)
        }
        if categoryCount > 0 {
            counts["sample.category"] = .integer(categoryCount)
        }
        if correlationCount > 0 {
            counts["sample.correlation"] = .integer(correlationCount)
        }
        if workoutCount > 0 {
            counts["workout"] = .integer(workoutCount)
        }
        if mindCount > 0 {
            counts["sample.stateOfMind"] = .integer(mindCount)
        }
        if ecgCount > 0 {
            counts["sample.ecg"] = .integer(ecgCount)
        }
        if audiogramCount > 0 {
            counts["sample.audiogram"] = .integer(audiogramCount)
        }
        if medicationCount > 0 {
            counts["medicationDose"] = .integer(medicationCount)
        }
        for (kind, count) in seriesCounts.sorted(by: { $0.key < $1.key }) where count > 0 {
            counts[kind] = .integer(count)
        }
        if tombstoneCount > 0 {
            counts["tombstone"] = .integer(tombstoneCount)
        }
        if aggregateCount > 0 {
            counts["aggregate"] = .integer(aggregateCount)
        }
        if characteristicCount > 0 {
            counts["characteristic"] = .integer(characteristicCount)
        }
        if canaryCount > 0 {
            counts["canary"] = .integer(canaryCount)
        }
        let json: CanonicalJSON = .object([
            "batchId": .string(batchID.rawValue),
            "complete": .bool(true),
            "contentDigest": .string(digest),
            "counts": .object(counts),
            "kind": .string("batch.footer"),
        ])
        return try json.serialized()
    }

    static func encodeQuantity(_ sample: SampleRecord, metric: MetricID, envelope: WireEnvelope) throws -> String {
        if sample.end < sample.start {
            throw WireError.invertedInterval
        }
        let decl = MetricCatalog.declaration(for: metric)
        var object: [String: CanonicalJSON] = [
            "batchSeq": .integer(envelope.seq),
            "end": .string(sample.end),
            "hkIdentifier": .string(decl?.hkIdentifier ?? metric.rawValue),
            "kind": .string("sample.quantity"),
            "metricId": .string(decl?.wireId ?? metric.rawValue),
            "observedAt": .string(sample.observedAt),
            "semantics": .string(decl == nil ? "unmapped" : "curated"),
            "start": .string(sample.start),
            "tzOffsetMinutes": .integer(sample.timeZoneOffsetMinutes),
            "tzSource": .string(sample.timeZoneSource.rawValue),
            "unit": .string(decl?.wireUnit ?? sample.unit.symbol),
            "uuid": .string(sample.key.uuid.lowercased()),
            "v": .integer(1),
            "value": .number(sample.value),
        ]
        if envelope.demo {
            object["demo"] = .bool(true)
        }
        appendProvenance(
            source: sample.source,
            device: sample.device,
            wasUserEntered: sample.wasUserEntered,
            to: &object
        )
        return try CanonicalJSON.object(object).serialized()
    }

    static func encodeCategory(
        _ category: CategoryRecord,
        envelope: WireEnvelope
    ) throws -> String {
        if category.end < category.start {
            throw WireError.invertedInterval
        }
        var object: [String: CanonicalJSON] = [
            "batchSeq": .integer(envelope.seq),
            "categoryName": .string(category.categoryName),
            "categoryValue": .integer(category.categoryValue),
            "end": .string(category.end),
            "hkIdentifier": .string(category.healthKitIdentifier),
            "kind": .string("sample.category"),
            "metricId": .string(category.metric.rawValue),
            "observedAt": .string(category.observedAt),
            "semantics": .string("unmapped"),
            "start": .string(category.start),
            "tzOffsetMinutes": .integer(category.timeZoneOffsetMinutes),
            "tzSource": .string(category.timeZoneSource.rawValue),
            "uuid": .string(category.key.uuid.lowercased()),
            "v": .integer(1),
        ]
        if let durationSeconds = category.durationSeconds {
            object["durationSeconds"] = .number(durationSeconds)
        }
        if envelope.demo {
            object["demo"] = .bool(true)
        }
        appendProvenance(
            source: category.source,
            device: category.device,
            wasUserEntered: category.wasUserEntered,
            to: &object
        )
        return try CanonicalJSON.object(object).serialized()
    }

    static func encodeCorrelation(
        _ correlation: CorrelationRecord,
        envelope: WireEnvelope
    ) throws -> String {
        if correlation.end < correlation.start {
            throw WireError.invertedInterval
        }
        let components: [CanonicalJSON] = correlation.components
            .sorted { $0.key.uuid.lowercased() < $1.key.uuid.lowercased() }
            .map {
                .object([
                    "hkIdentifier": .string($0.healthKitIdentifier),
                    "metricId": .string($0.metric.rawValue),
                    "unit": .string($0.unit.symbol),
                    "uuid": .string($0.key.uuid.lowercased()),
                    "value": .number($0.value),
                ])
            }
        var object: [String: CanonicalJSON] = [
            "batchSeq": .integer(envelope.seq),
            "components": .array(components),
            "correlationType": .string(correlation.correlationType),
            "end": .string(correlation.end),
            "hkIdentifier": .string(correlation.healthKitIdentifier),
            "kind": .string("sample.correlation"),
            "metricId": .string(correlation.metric.rawValue),
            "observedAt": .string(correlation.observedAt),
            "start": .string(correlation.start),
            "tzOffsetMinutes": .integer(correlation.timeZoneOffsetMinutes),
            "tzSource": .string(correlation.timeZoneSource.rawValue),
            "uuid": .string(correlation.key.uuid.lowercased()),
            "v": .integer(1),
        ]
        if envelope.demo { object["demo"] = .bool(true) }
        appendProvenance(
            source: correlation.source,
            device: correlation.device,
            wasUserEntered: correlation.wasUserEntered,
            to: &object
        )
        return try CanonicalJSON.object(object).serialized()
    }

    static func encodeWorkout(
        _ workout: WorkoutRecord,
        envelope: WireEnvelope
    ) throws -> String {
        if workout.end < workout.start {
            throw WireError.invertedInterval
        }
        let totals = workout.totals.reduce(into: [String: CanonicalJSON]()) {
            $0[$1.key] = .object([
                "statistic": .string($1.value.statistic.rawValue),
                "unit": .string($1.value.unit.symbol),
                "value": .number($1.value.value),
            ])
        }
        let events: [CanonicalJSON] = workout.events
            .sorted { ($0.timestamp, $0.type) < ($1.timestamp, $1.type) }
            .map {
                .object([
                    "durationSeconds": .number($0.durationSeconds),
                    "t": .string($0.timestamp),
                    "type": .string($0.type),
                ])
            }
        var object: [String: CanonicalJSON] = [
            "activityType": .string(workout.activityType),
            "activityTypeRaw": .integer(workout.activityTypeRaw),
            "batchSeq": .integer(envelope.seq),
            "durationSeconds": .number(workout.durationSeconds),
            "end": .string(workout.end),
            "events": .array(events),
            "hasRoute": .bool(workout.hasRoute),
            "kind": .string("workout"),
            "metricId": .string(workout.metric.rawValue),
            "observedAt": .string(workout.observedAt),
            "seriesIncluded": .array(
                workout.seriesIncluded.sorted().map { .string($0) }
            ),
            "start": .string(workout.start),
            "totals": .object(totals),
            "tzOffsetMinutes": .integer(workout.timeZoneOffsetMinutes),
            "tzSource": .string(workout.timeZoneSource.rawValue),
            "uuid": .string(workout.key.uuid.lowercased()),
            "v": .integer(1),
        ]
        if let isIndoor = workout.isIndoor {
            object["isIndoor"] = .bool(isIndoor)
        }
        if envelope.demo { object["demo"] = .bool(true) }
        appendProvenance(
            source: workout.source,
            device: workout.device,
            wasUserEntered: workout.wasUserEntered,
            to: &object
        )
        return try CanonicalJSON.object(object).serialized()
    }

    static func encodeStateOfMind(
        _ mind: StateOfMindRecord,
        envelope: WireEnvelope
    ) throws -> String {
        if mind.end < mind.start { throw WireError.invertedInterval }
        var object: [String: CanonicalJSON] = [
            "associations": .array(mind.associations.sorted().map { .string($0) }),
            "batchSeq": .integer(envelope.seq),
            "end": .string(mind.end),
            "kind": .string("sample.stateOfMind"),
            "kindOfEntry": .string(mind.kindOfEntry),
            "labels": .array(mind.labels.sorted().map { .string($0) }),
            "metricId": .string(mind.metric.rawValue),
            "observedAt": .string(mind.observedAt),
            "start": .string(mind.start),
            "tzOffsetMinutes": .integer(mind.timeZoneOffsetMinutes),
            "tzSource": .string(mind.timeZoneSource.rawValue),
            "uuid": .string(mind.key.uuid.lowercased()),
            "v": .integer(1),
            "valence": .number(mind.valence),
            "valenceClassification": .string(mind.valenceClassification),
        ]
        if envelope.demo { object["demo"] = .bool(true) }
        appendProvenance(
            source: mind.source,
            device: mind.device,
            wasUserEntered: mind.wasUserEntered,
            to: &object
        )
        return try CanonicalJSON.object(object).serialized()
    }

    static func encodeECG(_ ecg: ECGRecord, envelope: WireEnvelope) throws -> String {
        if ecg.end < ecg.start { throw WireError.invertedInterval }
        var object: [String: CanonicalJSON] = [
            "batchSeq": .integer(envelope.seq),
            "classification": .string(ecg.classification),
            "end": .string(ecg.end),
            "kind": .string("sample.ecg"),
            "metricId": .string(ecg.metric.rawValue),
            "observedAt": .string(ecg.observedAt),
            "samplingHz": .number(ecg.samplingHz),
            "start": .string(ecg.start),
            "tzOffsetMinutes": .integer(ecg.timeZoneOffsetMinutes),
            "tzSource": .string(ecg.timeZoneSource.rawValue),
            "uuid": .string(ecg.key.uuid.lowercased()),
            "v": .integer(1),
            "voltageCount": .integer(ecg.voltageCount),
        ]
        if let averageHeartRate = ecg.averageHeartRate {
            object["averageHeartRate"] = .number(averageHeartRate)
        }
        if let symptomsStatus = ecg.symptomsStatus {
            object["symptomsStatus"] = .string(symptomsStatus)
        }
        if envelope.demo { object["demo"] = .bool(true) }
        appendProvenance(
            source: ecg.source,
            device: ecg.device,
            wasUserEntered: ecg.wasUserEntered,
            to: &object
        )
        return try CanonicalJSON.object(object).serialized()
    }

    static func encodeAudiogram(
        _ audiogram: AudiogramRecord,
        envelope: WireEnvelope
    ) throws -> String {
        if audiogram.end < audiogram.start { throw WireError.invertedInterval }
        let points: [CanonicalJSON] = audiogram.sensitivityPoints
            .sorted { $0.frequencyHz < $1.frequencyHz }
            .map { point in
                var object: [String: CanonicalJSON] = [
                    "frequencyHz": .number(point.frequencyHz),
                ]
                if let leftEarDbHL = point.leftEarDbHL {
                    object["leftEarDbHL"] = .number(leftEarDbHL)
                }
                if let rightEarDbHL = point.rightEarDbHL {
                    object["rightEarDbHL"] = .number(rightEarDbHL)
                }
                if let leftEarMasked = point.leftEarMasked {
                    object["leftEarMasked"] = .bool(leftEarMasked)
                }
                if let rightEarMasked = point.rightEarMasked {
                    object["rightEarMasked"] = .bool(rightEarMasked)
                }
                return .object(object)
            }
        var object: [String: CanonicalJSON] = [
            "batchSeq": .integer(envelope.seq),
            "end": .string(audiogram.end),
            "kind": .string("sample.audiogram"),
            "metricId": .string(audiogram.metric.rawValue),
            "observedAt": .string(audiogram.observedAt),
            "sensitivityPoints": .array(points),
            "start": .string(audiogram.start),
            "tzOffsetMinutes": .integer(audiogram.timeZoneOffsetMinutes),
            "tzSource": .string(audiogram.timeZoneSource.rawValue),
            "uuid": .string(audiogram.key.uuid.lowercased()),
            "v": .integer(1),
        ]
        if envelope.demo { object["demo"] = .bool(true) }
        appendProvenance(
            source: audiogram.source,
            device: audiogram.device,
            wasUserEntered: audiogram.wasUserEntered,
            to: &object
        )
        return try CanonicalJSON.object(object).serialized()
    }

    static func encodeMedicationDose(
        _ dose: MedicationDoseRecord,
        envelope: WireEnvelope
    ) throws -> String {
        if dose.end < dose.start { throw WireError.invertedInterval }
        var object: [String: CanonicalJSON] = [
            "batchSeq": .integer(envelope.seq),
            "end": .string(dose.end),
            "kind": .string("medicationDose"),
            "medicationName": .string(dose.medicationName),
            "metricId": .string(dose.metric.rawValue),
            "observedAt": .string(dose.observedAt),
            "start": .string(dose.start),
            "status": .string(dose.status),
            "tzOffsetMinutes": .integer(dose.timeZoneOffsetMinutes),
            "tzSource": .string(dose.timeZoneSource.rawValue),
            "uuid": .string(dose.key.uuid.lowercased()),
            "v": .integer(1),
        ]
        if let doseQuantity = dose.doseQuantity {
            object["doseQuantity"] = .number(doseQuantity)
        }
        if let doseUnit = dose.doseUnit {
            object["doseUnit"] = .string(doseUnit)
        }
        if let scheduledAt = dose.scheduledAt {
            object["scheduledAt"] = .string(scheduledAt)
        }
        if envelope.demo { object["demo"] = .bool(true) }
        appendProvenance(
            source: dose.source,
            device: dose.device,
            wasUserEntered: dose.wasUserEntered,
            to: &object
        )
        return try CanonicalJSON.object(object).serialized()
    }

    static func encodeSeries(_ series: SeriesRecord, envelope: WireEnvelope) throws -> String {
        var object: [String: CanonicalJSON] = [
            "batchSeq": .integer(envelope.seq),
            "chunkIndex": .integer(series.chunkIndex),
            "kind": .string(series.payload.wireKind),
            "parentUuid": .string(series.parentUUID.lowercased()),
            "startIndex": .integer(series.startIndex),
            "uuid": .string(series.uuid),
            "v": .integer(1),
        ]
        if let chunkCount = series.chunkCount {
            object["chunkCount"] = .integer(chunkCount)
        }
        if envelope.demo { object["demo"] = .bool(true) }
        switch series.payload {
        case .ecgVoltage(let voltages, let samplingHz):
            object["samplingHz"] = .number(samplingHz)
            object["unit"] = .string("uV")
            object["voltages"] = .array(voltages.map { .number($0) })
        case .heartbeat(let intervalsMs, let precededByGap):
            object["intervalsMs"] = .array(intervalsMs.map { .number($0) })
            object["precededByGap"] = .array(precededByGap.map { .bool($0) })
        case .workoutRoute(let points):
            object["points"] = .array(points.map { point in
                var row: [String: CanonicalJSON] = [
                    "lat": .jsonNumber(coordinateToken(point.latitude)),
                    "lon": .jsonNumber(coordinateToken(point.longitude)),
                    "t": .string(point.timestamp),
                ]
                if let altitudeM = point.altitudeM { row["altitudeM"] = .number(altitudeM) }
                if let horizontalAccuracyM = point.horizontalAccuracyM {
                    row["horizontalAccuracyM"] = .number(horizontalAccuracyM)
                }
                if let verticalAccuracyM = point.verticalAccuracyM {
                    row["verticalAccuracyM"] = .number(verticalAccuracyM)
                }
                if let speedMps = point.speedMps { row["speedMps"] = .number(speedMps) }
                if let speedAccuracyMps = point.speedAccuracyMps {
                    row["speedAccuracyMps"] = .number(speedAccuracyMps)
                }
                if let courseDeg = point.courseDeg { row["courseDeg"] = .number(courseDeg) }
                if let courseAccuracyDeg = point.courseAccuracyDeg {
                    row["courseAccuracyDeg"] = .number(courseAccuracyDeg)
                }
                return .object(row)
            })
        case .workoutMetric(let metricId, let unit, let points):
            object["metricId"] = .string(metricId)
            object["unit"] = .string(unit)
            object["points"] = .array(points.map {
                .object(["t": .string($0.timestamp), "value": .number($0.value)])
            })
        }
        return try CanonicalJSON.object(object).serialized()
    }

    static func roundedCoordinate(_ value: Double) -> Double {
        (value * 10_000_000).rounded() / 10_000_000
    }

    static func coordinateToken(_ value: Double) -> String {
        String(format: "%.7f", roundedCoordinate(value))
    }

    static func appendProvenance(
        source: SampleSourceIdentity?,
        device: SampleDevice?,
        wasUserEntered: Bool?,
        to object: inout [String: CanonicalJSON]
    ) {
        if let source {
            var sourceObject: [String: CanonicalJSON] = [
                "name": .string(source.name),
            ]
            if let bundleIdentifier = source.bundleIdentifier {
                sourceObject["bundleId"] = .string(bundleIdentifier)
            }
            if let productType = source.productType {
                sourceObject["productType"] = .string(productType)
            }
            object["source"] = .object(sourceObject)
        }
        if let device {
            var deviceObject: [String: CanonicalJSON] = [:]
            if let name = device.name { deviceObject["name"] = .string(name) }
            if let manufacturer = device.manufacturer {
                deviceObject["manufacturer"] = .string(manufacturer)
            }
            if let model = device.model { deviceObject["model"] = .string(model) }
            if let hardwareVersion = device.hardwareVersion {
                deviceObject["hardwareVersion"] = .string(hardwareVersion)
            }
            if let softwareVersion = device.softwareVersion {
                deviceObject["softwareVersion"] = .string(softwareVersion)
            }
            if !deviceObject.isEmpty {
                object["device"] = .object(deviceObject)
            }
        }
        if let wasUserEntered {
            object["wasUserEntered"] = .bool(wasUserEntered)
        }
    }

    static func encodeTombstone(_ tomb: TombstoneRecord, metric: MetricID, envelope: WireEnvelope) throws -> String {
        let decl = MetricCatalog.declaration(for: metric)
        var object: [String: CanonicalJSON] = [
            "batchSeq": .integer(envelope.seq),
            "bestEffort": .bool(true),
            "hkIdentifier": .string(decl?.hkIdentifier ?? metric.rawValue),
            "kind": .string("tombstone"),
            "metricId": .string(decl?.wireId ?? metric.rawValue),
            "observedAt": .string(envelope.observedAt),
            "reason": .string("healthKitDeleted"),
            "uuid": .string(tomb.key.uuid.lowercased()),
            "v": .integer(1),
        ]
        if envelope.demo {
            object["demo"] = .bool(true)
        }
        return try CanonicalJSON.object(object).serialized()
    }

    static func encodeAggregate(_ record: AggregateRecord, envelope: WireEnvelope) throws -> String {
        let decl = MetricCatalog.declaration(for: record.metric)
        var object: [String: CanonicalJSON] = [
            "batchSeq": .integer(envelope.seq),
            "bucketDurationSeconds": .integer(record.bucketDurationSeconds),
            "bucketEnd": .string(record.bucketEnd),
            "bucketKey": .string(record.bucketKey),
            "bucketStart": .string(record.bucketStart),
            "computation": .string(record.computation.rawValue),
            "computedAt": .string(record.computedAt),
            "emitSeq": .integer(record.emitSeq),
            "granularity": .string(record.granularity),
            "kind": .string("aggregate"),
            "localStart": .string(record.localStart),
            "metricId": .string(decl?.wireId ?? record.metric.rawValue),
            "observedAt": .string(record.observedAt),
            "sampleCount": .integer(record.sampleCount),
            "sourceScope": .string(record.sourceScope.rawValue),
            "state": .string(record.state.rawValue),
            "statistic": .string(record.statistic.rawValue),
            "tzId": .string(record.timeZoneIdentifier),
            "unit": .string(decl?.wireUnit ?? record.unit.symbol),
            "v": .integer(1),
        ]
        if let value = record.value {
            object["value"] = .number(value)
        }
        if let supersedes = record.supersedes {
            object["supersedes"] = .integer(supersedes)
        }
        if envelope.demo {
            object["demo"] = .bool(true)
        }
        return try CanonicalJSON.object(object).serialized()
    }

    static func encodeCharacteristic(
        _ record: CharacteristicRecord,
        envelope: WireEnvelope
    ) throws -> String {
        var object: [String: CanonicalJSON] = [
            "batchSeq": .integer(envelope.seq),
            "characteristicId": .string(record.characteristicId),
            "kind": .string("characteristic"),
            "observedAt": .string(record.observedAt),
            "reidentifying": .bool(true),
            "v": .integer(1),
            "value": .string(record.value),
        ]
        if envelope.demo {
            object["demo"] = .bool(true)
        }
        return try CanonicalJSON.object(object).serialized()
    }

    static func encodeCanaryLine(code: String, envelope: WireEnvelope) throws -> String {
        let json: CanonicalJSON = .object([
            "batchSeq": .integer(envelope.seq),
            "code": .string(code),
            "kind": .string("canary"),
            "observedAt": .string(envelope.observedAt),
            "v": .integer(1),
        ])
        return try json.serialized()
    }

    static func wireMetricID(_ metric: MetricID) -> String {
        MetricCatalog.declaration(for: metric)?.wireId ?? metric.rawValue
    }

    /// Quantity pages are one metric. Walk extras only when a row disagrees,
    /// instead of allocating a `wireMetricID` string for every sample.
    static func headerTypes(
        metric: MetricID,
        samples: [SampleRecord],
        categories: [CategoryRecord],
        correlations: [CorrelationRecord],
        workouts: [WorkoutRecord],
        minds: [StateOfMindRecord],
        electrocardiograms: [ECGRecord],
        audiograms: [AudiogramRecord],
        medicationDoses: [MedicationDoseRecord],
        characteristics: [CharacteristicRecord]
    ) -> [String] {
        var types: Set<String> = [wireMetricID(metric)]
        for sample in samples where sample.metric != metric {
            types.insert(wireMetricID(sample.metric))
        }
        for record in categories {
            types.insert(record.metric.rawValue)
        }
        for record in correlations {
            types.insert(record.metric.rawValue)
        }
        for record in workouts {
            types.insert(record.metric.rawValue)
        }
        for record in minds {
            types.insert(record.metric.rawValue)
        }
        for record in electrocardiograms {
            types.insert(record.metric.rawValue)
        }
        for record in audiograms {
            types.insert(record.metric.rawValue)
        }
        for record in medicationDoses {
            types.insert(record.metric.rawValue)
        }
        for record in characteristics {
            types.insert(record.characteristicId)
        }
        return types.sorted()
    }
}
