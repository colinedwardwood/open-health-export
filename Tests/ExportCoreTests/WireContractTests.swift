// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import Foundation
import MetricCatalog
import Testing
import WireFormat

private enum WireContractFixture {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    static func data(_ relative: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent(relative))
    }

    static func schema() throws -> [String: Any] {
        try WireJSONSchema.load(data("spec/v1.0.0/schema/ohe.wire.1.json"))
    }

    static func clone(_ object: [String: Any]) throws -> [String: Any] {
        try #require(
            JSONSerialization.jsonObject(
                with: JSONSerialization.data(withJSONObject: object)
            ) as? [String: Any]
        )
    }
}

private func sleepCategory(value: Int = 3) -> CategoryRecord {
    CategoryRecord(
        key: RecordKey(uuid: "f0000000-0000-4000-8000-000000000001"),
        metric: MetricID(rawValue: "sleep_analysis"),
        healthKitIdentifier: "HKCategoryTypeIdentifierSleepAnalysis",
        start: "2026-09-07T22:00:00Z",
        end: "2026-09-08T06:00:00Z",
        timeZoneOffsetMinutes: 60,
        timeZoneSource: .sampleMetadata,
        categoryValue: value,
        categoryName: "asleepDeep",
        durationSeconds: 28_800,
        observedAt: "2026-09-08T08:00:00Z",
        source: SampleSourceIdentity(
            name: "Synthetic Apple Watch",
            bundleIdentifier: "com.apple.health.synthetic.watch",
            productType: "Watch6,18"
        )
    )
}

@Test func tierZeroCorpusValidatesAgainstCommittedJSONSchema() throws {
    let schema = try WireContractFixture.schema()
    let corpus = String(
        decoding: try WireContractFixture.data("spec/v1.0.0/fixtures/tier0.ndjson"),
        as: UTF8.self
    )
    try WireJSONSchema.validateNDJSON(corpus, schema: schema)
}

@Test func tierZeroCorpusDeclaresProvenanceSourcesSpansAndStructuralFamilies() throws {
    let corpus = String(
        decoding: try WireContractFixture.data("spec/v1.0.0/fixtures/tier0.ndjson"),
        as: UTF8.self
    )
    let records = try corpus.split(whereSeparator: \.isNewline).map {
        try #require(
            JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
        )
    }
    let header = try #require(records.first)
    #expect(header["synthetic"] as? Bool == true)
    #expect(header["generatorVersion"] as? Int == 1)
    #expect(header["seed"] as? Int == 1)
    #expect(header["tier"] as? String == "T0")
    #expect(header["recordCount"] as? Int == 200)
    #expect(records.count == 201)
    let kinds = Set(records.compactMap { $0["kind"] as? String })
    #expect(kinds.isSuperset(of: [
        "sample.quantity", "sample.category", "sample.correlation", "workout",
        "sample.stateOfMind", "sample.ecg", "series.ecgVoltage", "series.heartbeat",
        "series.workoutRoute", "series.workoutMetric", "sample.audiogram", "medicationDose",
    ]))
    let sourceBundles = Set(records.compactMap {
        ($0["source"] as? [String: Any])?["bundleId"] as? String
    })
    #expect(sourceBundles.count == 6)
    let interval = try #require(records.first { $0["kind"] as? String == "sample.category" })
    #expect(interval["start"] as? String != interval["end"] as? String)
}

@Test func categoryIntervalValidatesAndConvergesByUUID() throws {
    let category = sleepCategory()
    let line = try NativeWire.encode(category, envelope: testEnvelope())
    let object = try #require(
        JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
    )
    #expect(object["kind"] as? String == "sample.category")
    #expect(object["durationSeconds"] as? Double == 28_800)
    try WireJSONSchema.validate(instance: object, schema: WireContractFixture.schema())

    let batch = try NativeWire.encode(
        samples: [],
        categories: [category],
        tombstones: [],
        metric: category.metric,
        batchID: BatchID(rawValue: "f0000000-0000-4000-8000-000000000002"),
        envelope: testEnvelope()
    )
    var receiver = ReferenceReceiver()
    for _ in 0 ..< 10 {
        try receiver.ingest(ndjson: String(decoding: batch, as: UTF8.self))
    }
    #expect(receiver.categories == [category.key.uuid: 3])

    let updated = try NativeWire.encode(
        sleepCategory(value: 4),
        envelope: testEnvelope()
    )
    try receiver.ingest(line: Data(updated.utf8))
    #expect(receiver.categories[category.key.uuid] == 4)
    let tombstone = try NativeWire.encode(
        samples: [],
        tombstones: [TombstoneRecord(key: category.key, metric: category.metric)],
        metric: category.metric,
        batchID: BatchID(rawValue: "f0000000-0000-4000-8000-000000000003"),
        envelope: testEnvelope()
    )
    try receiver.ingest(ndjson: String(decoding: tombstone, as: UTF8.self))
    #expect(receiver.categories.isEmpty)
    #expect(receiver.tombstones == [category.key.uuid])
}

@Test func correlationAndWorkoutStructuralRecordsValidateAndConverge() throws {
    let correlation = CorrelationRecord(
        key: RecordKey(uuid: "f1000000-0000-4000-8000-000000000001"),
        metric: MetricID(rawValue: "blood_pressure"),
        healthKitIdentifier: "HKCorrelationTypeIdentifierBloodPressure",
        correlationType: "bloodPressure",
        start: "2026-09-08T06:00:00Z",
        end: "2026-09-08T06:00:00Z",
        timeZoneOffsetMinutes: 0,
        timeZoneSource: .unknown,
        components: [
            CorrelationComponent(
                key: RecordKey(uuid: "f1000000-0000-4000-8000-000000000002"),
                metric: MetricID(rawValue: "blood_pressure_systolic"),
                healthKitIdentifier: "HKQuantityTypeIdentifierBloodPressureSystolic",
                value: 120,
                unit: CanonicalUnit(symbol: "mmHg")
            ),
            CorrelationComponent(
                key: RecordKey(uuid: "f1000000-0000-4000-8000-000000000003"),
                metric: MetricID(rawValue: "blood_pressure_diastolic"),
                healthKitIdentifier: "HKQuantityTypeIdentifierBloodPressureDiastolic",
                value: 80,
                unit: CanonicalUnit(symbol: "mmHg")
            ),
        ],
        observedAt: "2026-09-08T06:01:00Z"
    )
    let workout = WorkoutRecord(
        key: RecordKey(uuid: "f2000000-0000-4000-8000-000000000001"),
        activityType: "running",
        activityTypeRaw: 37,
        start: "2026-09-08T07:00:00Z",
        end: "2026-09-08T08:00:00Z",
        timeZoneOffsetMinutes: 0,
        timeZoneSource: .unknown,
        durationSeconds: 3_300,
        isIndoor: false,
        totals: [
            "active_energy": WorkoutTotal(
                value: 431.2,
                unit: CanonicalUnit(symbol: "kcal"),
                statistic: .sum
            ),
        ],
        events: [
            WorkoutEventRecord(
                timestamp: "2026-09-08T07:30:00Z",
                type: "pause",
                durationSeconds: 300
            ),
        ],
        hasRoute: true,
        seriesIncluded: [],
        observedAt: "2026-09-08T08:01:00Z"
    )
    let schema = try WireContractFixture.schema()
    for line in [
        try NativeWire.encode(correlation, envelope: testEnvelope()),
        try NativeWire.encode(workout, envelope: testEnvelope()),
    ] {
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        )
        try WireJSONSchema.validate(instance: object, schema: schema)
    }
    let batch = try NativeWire.encode(
        samples: [],
        correlations: [correlation],
        workouts: [workout],
        tombstones: [],
        metric: MetricID(rawValue: "structural"),
        batchID: BatchID(rawValue: "f3000000-0000-4000-8000-000000000001"),
        envelope: testEnvelope()
    )
    var receiver = ReferenceReceiver()
    try receiver.ingest(ndjson: String(decoding: batch, as: UTF8.self))
    #expect(receiver.structuralRecords[correlation.key.uuid] == "sample.correlation")
    #expect(receiver.structuralRecords[workout.key.uuid] == "workout")
}

@Test func seriesChunkUUIDsAreStableNameBasedV5() {
    #expect(
        UUIDV5.seriesNamespace.uuidString.lowercased()
            == "048b296e-c52c-5961-87a7-6327aaa124bd"
    )
    #expect(
        UUIDV5.seriesChunk(
            parentUUID: "f2000000-0000-4000-8000-000000000001",
            kind: "series.ecgVoltage",
            chunkIndex: 0
        ) == "73e310e7-f22f-5a9f-98b2-bd8b189ceeda"
    )
}

@Test func structuredFamiliesValidateAndConvergeIncludingOrphanSeries() throws {
    let schema = try WireContractFixture.schema()
    let mind = StateOfMindRecord(
        key: RecordKey(uuid: "f4000000-0000-4000-8000-000000000001"),
        start: "2026-09-08T12:00:00Z",
        end: "2026-09-08T12:00:00Z",
        timeZoneOffsetMinutes: 0,
        timeZoneSource: .unknown,
        kindOfEntry: "momentaryEmotion",
        valence: 0.4,
        valenceClassification: "pleasant",
        labels: ["happy", "excited"],
        associations: ["community", "family"],
        observedAt: "2026-09-08T12:01:00Z"
    )
    let ecg = ECGRecord(
        key: RecordKey(uuid: "f5000000-0000-4000-8000-000000000001"),
        start: "2026-09-08T12:02:00Z",
        end: "2026-09-08T12:02:30Z",
        timeZoneOffsetMinutes: 0,
        timeZoneSource: .unknown,
        classification: "sinusRhythm",
        averageHeartRate: 64,
        samplingHz: 512,
        voltageCount: 3,
        symptomsStatus: "none",
        observedAt: "2026-09-08T12:03:00Z"
    )
    let voltages = SeriesRecord(
        parentUUID: ecg.key.uuid,
        parentStart: ecg.start,
        chunkIndex: 0,
        chunkCount: 1,
        startIndex: 0,
        payload: .ecgVoltage(voltages: [12, -8, 4], samplingHz: 512)
    )
    let orphanRoute = SeriesRecord(
        parentUUID: "f6000000-0000-4000-8000-000000000099",
        parentStart: "2026-09-08T07:00:00Z",
        chunkIndex: 0,
        startIndex: 0,
        payload: .workoutRoute(
            points: [
                WorkoutRoutePoint(
                    timestamp: "2026-09-08T07:00:00Z",
                    latitude: 51.50735123,
                    longitude: -0.12775845
                ),
            ]
        )
    )
    let audiogram = AudiogramRecord(
        key: RecordKey(uuid: "f7000000-0000-4000-8000-000000000001"),
        start: "2026-09-08T12:04:00Z",
        end: "2026-09-08T12:04:00Z",
        timeZoneOffsetMinutes: 0,
        timeZoneSource: .unknown,
        sensitivityPoints: [
            AudiogramSensitivityPoint(frequencyHz: 2000, rightEarDbHL: 15),
            AudiogramSensitivityPoint(frequencyHz: 500, leftEarDbHL: 10, rightEarDbHL: 12),
        ],
        observedAt: "2026-09-08T12:05:00Z"
    )
    let dose = MedicationDoseRecord(
        key: RecordKey(uuid: "f8000000-0000-4000-8000-000000000001"),
        start: "2026-09-08T12:06:00Z",
        end: "2026-09-08T12:06:00Z",
        timeZoneOffsetMinutes: 0,
        timeZoneSource: .unknown,
        medicationName: "Synthetic lisinopril",
        doseQuantity: 10,
        doseUnit: "mg",
        status: "taken",
        observedAt: "2026-09-08T12:07:00Z"
    )
    let heartbeat = SeriesRecord(
        parentUUID: "f2000000-0000-4000-8000-000000000001",
        parentStart: "2026-09-08T07:00:00Z",
        chunkIndex: 0,
        startIndex: 0,
        payload: .heartbeat(intervalsMs: [812, 790], precededByGap: [false, true])
    )
    let workoutMetric = SeriesRecord(
        parentUUID: "f2000000-0000-4000-8000-000000000001",
        parentStart: "2026-09-08T07:00:00Z",
        chunkIndex: 0,
        startIndex: 0,
        payload: .workoutMetric(
            metricId: "heart_rate",
            unit: "bpm",
            points: [SeriesMetricPoint(timestamp: "2026-09-08T07:01:00Z", value: 148)]
        )
    )
    for line in [
        try NativeWire.encode(mind, envelope: testEnvelope()),
        try NativeWire.encode(ecg, envelope: testEnvelope()),
        try NativeWire.encode(voltages, envelope: testEnvelope()),
        try NativeWire.encode(orphanRoute, envelope: testEnvelope()),
        try NativeWire.encode(audiogram, envelope: testEnvelope()),
        try NativeWire.encode(dose, envelope: testEnvelope()),
        try NativeWire.encode(heartbeat, envelope: testEnvelope()),
        try NativeWire.encode(workoutMetric, envelope: testEnvelope()),
    ] {
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        )
        try WireJSONSchema.validate(instance: object, schema: schema)
    }
    let mindObject = try #require(
        JSONSerialization.jsonObject(
            with: Data(try NativeWire.encode(mind, envelope: testEnvelope()).utf8)
        ) as? [String: Any]
    )
    #expect(mindObject["labels"] as? [String] == ["excited", "happy"])
    let routeLine = try NativeWire.encode(orphanRoute, envelope: testEnvelope())
    #expect(routeLine.contains("\"lat\":51.5073512"))
    #expect(routeLine.contains("\"lon\":-0.1277585"))
    #expect(voltages.uuid == UUIDV5.seriesChunk(
        parentUUID: ecg.key.uuid,
        kind: "series.ecgVoltage",
        chunkIndex: 0
    ))

    let batch = try NativeWire.encode(
        samples: [],
        minds: [mind],
        electrocardiograms: [ecg],
        audiograms: [audiogram],
        medicationDoses: [dose],
        series: [voltages, orphanRoute],
        tombstones: [],
        metric: MetricID(rawValue: "structural"),
        batchID: BatchID(rawValue: "f9000000-0000-4000-8000-000000000001"),
        envelope: testEnvelope()
    )
    var receiver = ReferenceReceiver()
    try receiver.ingest(ndjson: String(decoding: batch, as: UTF8.self))
    #expect(receiver.structuralRecords[mind.key.uuid] == "sample.stateOfMind")
    #expect(receiver.structuralRecords[ecg.key.uuid] == "sample.ecg")
    #expect(receiver.structuralRecords[voltages.uuid] == "series.ecgVoltage")
    #expect(receiver.structuralRecords[orphanRoute.uuid] == "series.workoutRoute")
    #expect(receiver.structuralRecords[dose.key.uuid] == "medicationDose")
    let ecgLine = try NativeWire.encode(ecg, envelope: testEnvelope())
    #expect(ecgLine.contains("\"classification\":\"sinusRhythm\""))
    #expect(!ecgLine.contains("diagnos"))
}

@Test func medicationDoseTombstoneIsTerminalInTheReferenceReceiver() throws {
    let dose = MedicationDoseRecord(
        key: RecordKey(uuid: "fa000000-0000-4000-8000-000000000001"),
        start: "2026-09-08T12:06:00Z",
        end: "2026-09-08T12:06:00Z",
        timeZoneOffsetMinutes: 0,
        timeZoneSource: .unknown,
        medicationName: "Synthetic lisinopril",
        status: "taken",
        observedAt: "2026-09-08T12:07:00Z"
    )
    var receiver = ReferenceReceiver()
    try receiver.ingest(line: Data(try NativeWire.encode(dose, envelope: testEnvelope()).utf8))
    try receiver.ingest(
        ndjson: String(
            decoding: try NativeWire.encode(
                samples: [],
                tombstones: [TombstoneRecord(key: dose.key, metric: dose.metric)],
                metric: dose.metric,
                batchID: BatchID(rawValue: "fa000000-0000-4000-8000-000000000002"),
                envelope: testEnvelope()
            ),
            as: UTF8.self
        )
    )
    #expect(receiver.structuralRecords[dose.key.uuid] == nil)
    #expect(receiver.tombstones.contains(dose.key.uuid))
    try receiver.ingest(line: Data(try NativeWire.encode(dose, envelope: testEnvelope()).utf8))
    #expect(receiver.structuralRecords[dose.key.uuid] == nil)
}

@Test func nativeBatchKindsValidateAgainstCommittedJSONSchema() throws {
    let schema = try WireContractFixture.schema()
    let envelope = testEnvelope()
    let sample = heartSample("aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")
    let tombstone = TombstoneRecord(
        key: RecordKey(uuid: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"),
        metric: MetricCatalog.heartRate.id
    )
    let batch = try NativeWire.encode(
        samples: [sample],
        tombstones: [tombstone],
        aggregates: [statisticsRecord(metric: MetricCatalog.heartRate.id)],
        metric: MetricCatalog.heartRate.id,
        batchID: BatchID(rawValue: "cccccccc-cccc-4ccc-8ccc-cccccccccccc"),
        envelope: envelope
    )
    try WireJSONSchema.validateNDJSON(String(decoding: batch, as: UTF8.self), schema: schema)
    try WireJSONSchema.validateNDJSON(Data(batch), schema: schema)
    let compiled = WireJSONSchema.compile(schema)
    let first = try #require(batch.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: true).first)
    let instance = try JSONSerialization.jsonObject(with: Data(first))
    try WireJSONSchema.validate(instance: instance, compiled: compiled)

    let canary = try NativeWire.encodeCanary(
        code: "ABCD-EF01",
        batchID: BatchID(rawValue: "dddddddd-dddd-4ddd-8ddd-dddddddddddd"),
        envelope: envelope
    )
    try WireJSONSchema.validateNDJSON(String(decoding: canary, as: UTF8.self), schema: schema)

    let characteristicBatch = try NativeWire.encode(
        samples: [],
        tombstones: [],
        characteristics: [
            CharacteristicRecord(
                characteristicId: "dateOfBirth",
                value: "1998-04-17",
                observedAt: envelope.observedAt
            )
        ],
        metric: MetricCatalog.dateOfBirth.id,
        batchID: BatchID(rawValue: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee"),
        envelope: envelope
    )
    try WireJSONSchema.validateNDJSON(
        String(decoding: characteristicBatch, as: UTF8.self),
        schema: schema
    )
    var receiver = ReferenceReceiver()
    try receiver.ingest(ndjson: String(decoding: characteristicBatch, as: UTF8.self))
    #expect(receiver.structuralRecords["dateOfBirth"] == "characteristic")
}

@Test func quantityWirePreservesSourceDeviceAndUserEntry() throws {
    var sample = heartSample("eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee")
    sample.source = SampleSourceIdentity(
        name: "Apple Watch",
        bundleIdentifier: "com.apple.health",
        productType: "Watch6,18"
    )
    sample.device = SampleDevice(
        name: "Colin's Watch",
        manufacturer: "Apple Inc.",
        model: "Watch",
        hardwareVersion: "1",
        softwareVersion: "26.0"
    )
    sample.wasUserEntered = false
    let line = try NativeWire.encode(sample, envelope: testEnvelope())
    let object = try #require(
        JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
    )
    let source = try #require(object["source"] as? [String: Any])
    let device = try #require(object["device"] as? [String: Any])
    #expect(source["name"] as? String == "Apple Watch")
    #expect(source["bundleId"] as? String == "com.apple.health")
    #expect(source["productType"] as? String == "Watch6,18")
    #expect(device["name"] as? String == "Colin's Watch")
    #expect(device["softwareVersion"] as? String == "26.0")
    #expect(object["wasUserEntered"] as? Bool == false)
    try WireJSONSchema.validate(instance: object, schema: WireContractFixture.schema())
}

@Test func schemaRejectsMissingRequiredWrongTypesAndClosedEnums() throws {
    let schema = try WireContractFixture.schema()
    let valid: [String: Any] = [
        "batchSeq": 1,
        "end": "2026-01-01T00:00:00Z",
        "hkIdentifier": "future.health.type",
        "kind": "sample.quantity",
        "metricId": "future_metric",
        "observedAt": "2026-01-01T00:00:00Z",
        "semantics": "unmapped",
        "start": "2026-01-01T00:00:00Z",
        "tzOffsetMinutes": 0,
        "tzSource": "unknown",
        "unit": "count",
        "uuid": "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
        "v": 1,
        "value": 1.5,
        "futureOptional": "ignored",
    ]
    try WireJSONSchema.validate(instance: valid, schema: schema)

    var missing = valid
    missing.removeValue(forKey: "uuid")
    #expect(throws: JSONSchemaError.missingRequired("uuid")) {
        try WireJSONSchema.validate(instance: missing, schema: schema)
    }

    var wrongType = valid
    wrongType["value"] = "1.5"
    #expect(throws: JSONSchemaError.typeMismatch("value")) {
        try WireJSONSchema.validate(instance: wrongType, schema: schema)
    }

    var closedEnum = valid
    closedEnum["tzSource"] = "future"
    #expect(throws: JSONSchemaError.enumMismatch("enum")) {
        try WireJSONSchema.validate(instance: closedEnum, schema: schema)
    }
}

@Test func freezeDiffClassifiesBreakingAndAdditiveChanges() throws {
    let frozen = try WireContractFixture.schema()

    var removed = try WireContractFixture.clone(frozen)
    var removedDefs = try #require(removed["$defs"] as? [String: Any])
    var removedQuantity = try #require(removedDefs["quantity"] as? [String: Any])
    var removedProperties = try #require(removedQuantity["properties"] as? [String: Any])
    removedProperties.removeValue(forKey: "uuid")
    removedQuantity["properties"] = removedProperties
    removedDefs["quantity"] = removedQuantity
    removed["$defs"] = removedDefs
    #expect(
        WireJSONSchema.freezeDiff(frozen: frozen, current: removed)
            .contains(FreezeChange(classification: .breaking, code: "B1", detail: "quantity.uuid removed"))
    )

    var additive = try WireContractFixture.clone(frozen)
    var additiveDefs = try #require(additive["$defs"] as? [String: Any])
    var additiveQuantity = try #require(additiveDefs["quantity"] as? [String: Any])
    var additiveProperties = try #require(additiveQuantity["properties"] as? [String: Any])
    additiveProperties["futureOptional"] = ["type": "string"]
    additiveQuantity["properties"] = additiveProperties
    additiveDefs["quantity"] = additiveQuantity
    additive["$defs"] = additiveDefs
    #expect(
        WireJSONSchema.freezeGate(frozen: frozen, current: additive, markedFrozen: true)
            == "A-class change without a MINOR specVersion bump"
    )
    additive["x-ohe-specVersion"] = "1.1"
    #expect(WireJSONSchema.freezeGate(frozen: frozen, current: additive, markedFrozen: true) == nil)

    var closed = try WireContractFixture.clone(frozen)
    var closedDefs = try #require(closed["$defs"] as? [String: Any])
    var header = try #require(closedDefs["header"] as? [String: Any])
    var headerProperties = try #require(header["properties"] as? [String: Any])
    var mode = try #require(headerProperties["mode"] as? [String: Any])
    mode["enum"] = ["samples", "future"]
    headerProperties["mode"] = mode
    header["properties"] = headerProperties
    closedDefs["header"] = header
    closed["$defs"] = closedDefs
    #expect(
        WireJSONSchema.freezeGate(frozen: frozen, current: closed, markedFrozen: true)?
            .contains("B8 header.mode gained closed enum member") == true
    )

    var tightened = try WireContractFixture.clone(frozen)
    var tightenedDefs = try #require(tightened["$defs"] as? [String: Any])
    var tightenedQuantity = try #require(tightenedDefs["quantity"] as? [String: Any])
    tightenedQuantity["additionalProperties"] = false
    tightenedDefs["quantity"] = tightenedQuantity
    tightened["$defs"] = tightenedDefs
    #expect(
        WireJSONSchema.freezeGate(frozen: frozen, current: tightened, markedFrozen: true)?
            .contains("B13 quantity rejects additive fields") == true
    )

    // #305: a nested field is checked like a top-level one.
    var nested = try WireContractFixture.clone(frozen)
    var nestedDefs = try #require(nested["$defs"] as? [String: Any])
    var nestedHeader = try #require(nestedDefs["header"] as? [String: Any])
    var nestedHeaderProperties = try #require(nestedHeader["properties"] as? [String: Any])
    var producer = try #require(nestedHeaderProperties["producer"] as? [String: Any])
    var producerProperties = try #require(producer["properties"] as? [String: Any])
    producerProperties["version"] = ["type": "integer"]
    producer["properties"] = producerProperties
    nestedHeaderProperties["producer"] = producer
    nestedHeader["properties"] = nestedHeaderProperties
    nestedDefs["header"] = nestedHeader
    nested["$defs"] = nestedDefs
    #expect(
        WireJSONSchema.freezeGate(frozen: frozen, current: nested, markedFrozen: true)?
            .contains("B3 header.producer.version type changed") == true
    )
    nestedHeaderProperties["producer"] = try #require(
        (frozen["$defs"] as? [String: Any]).flatMap { $0["header"] as? [String: Any] }
            .flatMap { $0["properties"] as? [String: Any] }?["producer"]
    )
    var types = try #require(nestedHeaderProperties["types"] as? [String: Any])
    types["items"] = ["type": "integer"]
    nestedHeaderProperties["types"] = types
    nestedHeader["properties"] = nestedHeaderProperties
    nestedDefs["header"] = nestedHeader
    nested["$defs"] = nestedDefs
    #expect(
        WireJSONSchema.freezeGate(frozen: frozen, current: nested, markedFrozen: true)?
            .contains("B3 header.types.[] type changed") == true
    )
    var dropped = try WireContractFixture.clone(frozen)
    let roots = try #require(dropped["oneOf"] as? [[String: Any]])
    dropped["oneOf"] = roots.filter { $0["$ref"] as? String != "#/$defs/canary" }
    #expect(
        WireJSONSchema.freezeGate(frozen: frozen, current: dropped, markedFrozen: true)?
            .contains("B1 root no longer accepts #/$defs/canary") == true
    )

    var itemless = try WireContractFixture.clone(frozen)
    var itemlessDefs = try #require(itemless["$defs"] as? [String: Any])
    var correlation = try #require(itemlessDefs["correlation"] as? [String: Any])
    var correlationProperties = try #require(correlation["properties"] as? [String: Any])
    var components = try #require(correlationProperties["components"] as? [String: Any])
    #expect(components["items"] == nil)
    components["items"] = ["type": "string"]
    correlationProperties["components"] = components
    correlation["properties"] = correlationProperties
    itemlessDefs["correlation"] = correlation
    itemless["$defs"] = itemlessDefs
    #expect(
        WireJSONSchema.freezeGate(frozen: frozen, current: itemless, markedFrozen: true)?
            .contains("B13 correlation.components items validation tightened") == true
    )
    func editing(_ kind: String, _ field: String, _ edit: (inout [String: Any]) -> Void) throws -> [String: Any] {
        var schema = try WireContractFixture.clone(frozen)
        var defs = try #require(schema["$defs"] as? [String: Any])
        var def = try #require(defs[kind] as? [String: Any])
        var properties = try #require(def["properties"] as? [String: Any])
        var property = try #require(properties[field] as? [String: Any])
        edit(&property)
        properties[field] = property
        def["properties"] = properties
        defs[kind] = def
        schema["$defs"] = defs
        return schema
    }
    let shaped = try editing("footer", "counts") { $0["additionalProperties"] = false }
    #expect(WireJSONSchema.freezeGate(frozen: frozen, current: shaped, markedFrozen: true)?
        .contains("B13 footer.counts object validation tightened") == true)
    let itemEnum = try editing("header", "types") { $0["items"] = ["type": "string", "enum": ["heart_rate"]] }
    #expect(WireJSONSchema.freezeGate(frozen: frozen, current: itemEnum, markedFrozen: true)?
        .contains("B13 header.types.[] gained an enum") == true)
    let unitemed = try editing("header", "types") { $0.removeValue(forKey: "items") }
    #expect(WireJSONSchema.freezeGate(frozen: frozen, current: unitemed, markedFrozen: true)
        == "A-class change without a MINOR specVersion bump")
    let emptyEnum = try editing("header", "exporterId") { $0["enum"] = [] as [Any] }
    #expect(WireJSONSchema.freezeGate(frozen: frozen, current: emptyEnum, markedFrozen: true)?
        .contains("B13 header.exporterId gained an enum") == true)
    let falseItems = try editing("header", "types") { $0["items"] = false }
    #expect(WireJSONSchema.freezeGate(frozen: frozen, current: falseItems, markedFrozen: true)?
        .contains("B13 header.types items validation tightened") == true)
    let unknownKeyword = try editing("header", "types") { $0["uniqueItems"] = true }
    #expect(WireJSONSchema.freezeGate(frozen: frozen, current: unknownKeyword, markedFrozen: true)?
        .contains("B13 header.types uniqueItems changed") == true)
    var inline = try WireContractFixture.clone(frozen)
    inline["oneOf"] = (try #require(inline["oneOf"] as? [Any])) + [["type": "object"]]
    // An inline alternative can overlap an existing one, which oneOf rejects, so it isn't additive.
    #expect(WireJSONSchema.freezeGate(frozen: frozen, current: inline, markedFrozen: true)?
        .contains("B13 schema changed outside the additive rules") == true)
    var rootNot = try WireContractFixture.clone(frozen)
    rootNot["not"] = [String: Any]()
    #expect(WireJSONSchema.freezeGate(frozen: frozen, current: rootNot, markedFrozen: true)?
        .contains("B13 schema changed outside the additive rules") == true)
    let flipped = try editing("header", "mode") { $0["x-ohe-open"] = true }
    #expect(WireJSONSchema.freezeGate(frozen: frozen, current: flipped, markedFrozen: true)?
        .contains("B13 schema changed outside the additive rules") == true)
    var newKind = try WireContractFixture.clone(frozen)
    var newKindDefs = try #require(newKind["$defs"] as? [String: Any])
    newKindDefs["future"] = ["type": "object", "properties": ["kind": ["const": "future"]]]
    newKind["$defs"] = newKindDefs
    newKind["oneOf"] = (try #require(newKind["oneOf"] as? [Any])) + [["$ref": "#/$defs/future"]]
    newKind["x-ohe-specVersion"] = "1.1"
    #expect(WireJSONSchema.freezeGate(frozen: frozen, current: newKind, markedFrozen: true) == nil)
    var overlapping = try WireContractFixture.clone(frozen)
    var overlappingDefs = try #require(overlapping["$defs"] as? [String: Any])
    overlappingDefs["future"] = ["type": "object"]
    overlapping["$defs"] = overlappingDefs
    overlapping["oneOf"] = (try #require(overlapping["oneOf"] as? [Any])) + [["$ref": "#/$defs/future"]]
    overlapping["x-ohe-specVersion"] = "1.1"
    #expect(WireJSONSchema.freezeGate(frozen: frozen, current: overlapping, markedFrozen: true)?
        .contains("B13 schema changed outside the additive rules") == true)
    var deprecated = try editing("header", "mode") { $0["deprecated"] = true }
    #expect(WireJSONSchema.freezeGate(frozen: frozen, current: deprecated, markedFrozen: true)
        == "A-class change without a MINOR specVersion bump")
    deprecated["x-ohe-specVersion"] = "1.1"
    #expect(WireJSONSchema.freezeGate(frozen: frozen, current: deprecated, markedFrozen: true) == nil)
    // Loosening passes with a MINOR bump: reopen a closed record, lower a minimum.
    func setting(_ schema: [String: Any], _ kind: String, _ edit: (inout [String: Any]) -> Void) throws -> [String: Any] {
        var copy = try WireContractFixture.clone(schema)
        var defs = try #require(copy["$defs"] as? [String: Any])
        var def = try #require(defs[kind] as? [String: Any])
        edit(&def)
        defs[kind] = def
        copy["$defs"] = defs
        return copy
    }
    let strict = try setting(frozen, "quantity") { def in
        def["additionalProperties"] = false
        var properties = def["properties"] as? [String: Any] ?? [:]
        var value = properties["value"] as? [String: Any] ?? [:]
        value["minimum"] = 0
        properties["value"] = value
        def["properties"] = properties
    }
    var loose = try setting(strict, "quantity") { def in
        def["additionalProperties"] = true
        var properties = def["properties"] as? [String: Any] ?? [:]
        var value = properties["value"] as? [String: Any] ?? [:]
        value["minimum"] = -10
        properties["value"] = value
        def["properties"] = properties
    }
    loose["x-ohe-specVersion"] = "1.0"
    #expect(WireJSONSchema.freezeGate(frozen: strict, current: loose, markedFrozen: true)
        == "A-class change without a MINOR specVersion bump")
    loose["x-ohe-specVersion"] = "2.0"
    #expect(WireJSONSchema.freezeGate(frozen: strict, current: loose, markedFrozen: true)
        == "A-class change without a MINOR specVersion bump")
    loose["x-ohe-specVersion"] = "1.1"
    #expect(WireJSONSchema.freezeGate(frozen: strict, current: loose, markedFrozen: true) == nil)
    // A dropped bound is loosening; a bound that is no longer a number is not.
    func bounding(_ minimum: Any?) throws -> [String: Any] {
        var schema = try setting(strict, "quantity") { def in
            var properties = def["properties"] as? [String: Any] ?? [:]
            var value = properties["value"] as? [String: Any] ?? [:]
            value["minimum"] = minimum
            properties["value"] = value
            def["properties"] = properties
        }
        schema["x-ohe-specVersion"] = "1.1"
        return schema
    }
    #expect(WireJSONSchema.freezeGate(frozen: strict, current: try bounding(nil), markedFrozen: true) == nil)
    #expect(WireJSONSchema.freezeGate(frozen: strict, current: try bounding("0"), markedFrozen: true)?
        .contains("B13 schema changed outside the additive rules") == true)
    let boolBound = try WireJSONSchema.load(Data(#"{"minimum": false}"#.utf8))["minimum"]
    #expect(WireJSONSchema.freezeGate(frozen: strict, current: try bounding(boolBound), markedFrozen: true)?
        .contains("B13 schema changed outside the additive rules") == true)
    var twins = try WireContractFixture.clone(frozen)
    var twinDefs = try #require(twins["$defs"] as? [String: Any])
    let twin: [String: Any] = ["type": "object", "properties": ["kind": ["const": "future"]]]
    twinDefs["futureA"] = twin
    twinDefs["futureB"] = twin
    twins["$defs"] = twinDefs
    twins["oneOf"] = (try #require(twins["oneOf"] as? [Any])) + [["$ref": "#/$defs/futureA"], ["$ref": "#/$defs/futureB"]]
    twins["x-ohe-specVersion"] = "1.1"
    #expect(WireJSONSchema.freezeGate(frozen: frozen, current: twins, markedFrozen: true)?
        .contains("B13 schema changed outside the additive rules") == true)
    // A new kind referenced twice at the root matches both alternatives and fails.
    var doubled = try WireContractFixture.clone(frozen)
    var doubledDefs = try #require(doubled["$defs"] as? [String: Any])
    doubledDefs["futureA"] = twin
    doubled["$defs"] = doubledDefs
    doubled["oneOf"] = (try #require(doubled["oneOf"] as? [Any])) + [["$ref": "#/$defs/futureA"], ["$ref": "#/$defs/futureA"]]
    doubled["x-ohe-specVersion"] = "1.1"
    #expect(WireJSONSchema.freezeGate(frozen: frozen, current: doubled, markedFrozen: true)?
        .contains("B13 schema changed outside the additive rules") == true)
    doubled["oneOf"] = (try #require(frozen["oneOf"] as? [Any])) + [["$ref": "#/$defs/futureA"]]
    #expect(WireJSONSchema.freezeGate(frozen: frozen, current: doubled, markedFrozen: true) == nil)
    #expect(WireJSONSchema.freezeDiff(frozen: frozen, current: frozen).isEmpty)
    // The version is checked on its own, and only exact MAJOR.MINOR strings count.
    for (version, ok) in [("1.1", true), ("1.0", true), ("0.9", false), ("2.0", false), ("1.foo.1", false),
                          ("1..1", false), ("1.1.9", false), ("1.", false), ("+1.1", false),
                          ("1.99999999999999999999", false)] {
        var bumped = try WireContractFixture.clone(frozen)
        bumped["x-ohe-specVersion"] = version
        #expect((WireJSONSchema.freezeGate(frozen: frozen, current: bumped, markedFrozen: true) == nil) == ok, "\(version)")
    }
    // Batch headers carry the schema's version.
    #expect(WireEnvelope.wireSpecVersion == WireJSONSchema.specVersion(of: frozen))
    // The published bytes are frozen too: a reformat with no schema change fails.
    let bytes = try WireContractFixture.data("spec/v1.0.0/schema/ohe.wire.1.frozen.json")
    #expect(try WireJSONSchema.freezeGate(frozenData: bytes, currentData: bytes) == nil)
    let reformatted = try JSONSerialization.data(withJSONObject: frozen, options: [.sortedKeys])
    #expect(try WireJSONSchema.freezeGate(frozenData: bytes, currentData: reformatted)
        == "B13 published schema bytes changed with no schema change")
}

@Test func referenceReceiverConvergesAndIgnoresAdditiveRecordsAndFields() throws {
    let sequence = String(
        decoding: try WireContractFixture.data("spec/v1.0.0/fixtures/receiver-sequence.ndjson"),
        as: UTF8.self
    )
    var receiver = ReferenceReceiver()
    try receiver.ingest(ndjson: sequence)

    let expected = try JSONSerialization.jsonObject(
        with: WireContractFixture.data("spec/v1.0.0/fixtures/receiver-expected-state.json")
    )
    let actualData = try JSONSerialization.data(
        withJSONObject: receiver.expectedState(),
        options: [.sortedKeys]
    )
    let expectedData = try JSONSerialization.data(withJSONObject: expected, options: [.sortedKeys])
    #expect(actualData == expectedData)

    try receiver.ingest(ndjson: sequence)
    #expect(receiver.quantities.count == 1)
    #expect(receiver.tombstones.count == 1)
}

@Test func g1FrozenEncoderMatchesCommittedTriple() throws {
    let input = try WireContractFixture.data("spec/v1.0.0/fixtures/g1/logical-input.json")
    let artifacts = try FrozenEncoder.artifacts(fromLogicalInput: input)
    let expectedNDJSON = try WireContractFixture.data("spec/v1.0.0/fixtures/g1/expected.ndjson")
    let expectedJSON = try WireContractFixture.data("spec/v1.0.0/fixtures/g1/expected.json")
    let expectedPretty = try WireContractFixture.data("spec/v1.0.0/fixtures/g1/expected.pretty.json")
    let expectedCSV = try WireContractFixture.data(
        "spec/v1.0.0/fixtures/g1/expected.csv/\(artifacts.csvFileName)"
    )
    let expectedMeta = try WireContractFixture.data("spec/v1.0.0/fixtures/g1/expected.csv/_meta.json")
    #expect(artifacts.ndjson == expectedNDJSON)
    #expect(artifacts.json == expectedJSON)
    #expect(artifacts.prettyJSON == expectedPretty)
    #expect(artifacts.csvQuantity == expectedCSV)
    #expect(artifacts.csvMeta == expectedMeta)
    let again = try FrozenEncoder.artifacts(fromLogicalInput: input)
    #expect(again.ndjson == artifacts.ndjson)
    #expect(again.json == artifacts.json)
    #expect(again.csvQuantity == artifacts.csvQuantity)
}

@Test func referenceReceiverPrometheusOmitsTombstonedQuantities() throws {
    let ndjson = try String(
        decoding: WireContractFixture.data("spec/v1.0.0/fixtures/receiver-sequence.ndjson"),
        as: UTF8.self
    )
    var receiver = ReferenceReceiver()
    try receiver.ingest(ndjson: ndjson)
    let text = receiver.prometheusExposition()
    #expect(text.contains("ohe_receiver_ingested_lines 5"))
    #expect(text.contains("ohe_receiver_live_quantities 1"))
    #expect(text.contains("ohe_receiver_tombstones 1"))
    #expect(text.contains("metric_id=\"heart_rate\""))
    #expect(text.contains("ohe_receiver_live_quantity_last{metric_id=\"heart_rate\"} 72"))
    #expect(!text.contains("step_count"))
    #expect(!text.contains("aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"))
}
