// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import CoreTemporal
import CorrectnessEngine
import Foundation
import MetricCatalog
import Testing
import WireFormat

private let utc = TemporalContext(
    timeZoneIdentifier: "UTC",
    localeIdentifier: "en_US_POSIX",
    tzDatabaseVersion: "2024a"
)

/// 2024-01-01T00:00:00Z plus `hours`.
func haInstant(day: Int = 1, hours: Double = 12) -> Date {
    Date(timeIntervalSince1970: 1_704_067_200 + Double(day - 1) * 86_400 + hours * 3_600)
}

/// One synthetic aggregate per (day, value, emitSeq), as the drain plans it and the
/// wire encodes it.
func haAggregateBatch(
    metric: MetricID = MetricCatalog.heartRate.id,
    days: [(day: String, value: Double, emitSeq: Int)],
    now: Date
) throws -> Data {
    let records = days.enumerated().map { index, entry in
        let sample = SampleRecord(
            key: RecordKey(uuid: String(format: "00000000-0000-0000-0000-%012d", index + 1)),
            metric: metric,
            start: "\(entry.day)T08:00:00Z",
            end: "\(entry.day)T08:00:00Z",
            timeZoneOffsetMinutes: 0,
            timeZoneSource: .unknown,
            value: entry.value,
            unit: MetricCatalog.declaration(for: metric)!.canonicalUnit,
            observedAt: "\(entry.day)T09:00:00Z"
        )
        return AggregateDrain.planDay(
            metric: metric,
            day: entry.day,
            samples: [sample],
            context: utc,
            emitSeq: entry.emitSeq,
            computedAt: "2024-01-01T00:00:00Z",
            observedAt: "2024-01-01T00:00:00Z",
            now: now
        )!.record
    }
    return try NativeWire.encode(
        samples: [],
        tombstones: [],
        aggregates: records,
        metric: metric,
        batchID: BatchID(rawValue: "ha-plan-batch"),
        envelope: testEnvelope()
    )
}

func haConfiguration(
    metrics: [MetricID] = [MetricCatalog.heartRate.id, MetricCatalog.stepCount.id]
) throws -> HADiscoveryConfiguration {
    try HADiscoveryConfiguration(
        exporterId: "6b1c2d3e",
        productName: "KeepMyMetrics",
        softwareVersion: "1.0.0",
        metrics: metrics
    )
}

private func stateMessages(_ messages: [HAMessage]) -> [HAMessage] {
    messages.filter { $0.topic.contains("/v1/state/") }
}

@Test func discoveryDeclaresTheSeriesTheDrainEmitsForEveryDailyTotal() throws {
    let data = try HADiscovery.encodeDeviceConfig(
        exporterId: "6b1c2d3e",
        productName: "KeepMyMetrics",
        metrics: MetricCatalog.all.map(\.id)
    )
    let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let components = try #require(root["cmps"] as? [String: Any])
    let topics = Set(components.values.compactMap { ($0 as? [String: Any])?["state_topic"] as? String })
    for declaration in MetricCatalog.all where declaration.hasDailyTotal {
        let fold = AggregateFold.foldDay(metric: declaration.id, day: "2024-01-01", samples: [])
        #expect(topics.contains(
            "ohe/6b1c2d3e/v1/state/\(declaration.wireId)/\(fold.statistic.rawValue)/P1D"
        ))
    }
}

@Test func planPublishesRetainedConfigAndStatusThenTodaysStateUnretained() throws {
    let now = haInstant(hours: 12)
    let batch = try haAggregateBatch(days: [("2024-01-01", 64, 1)], now: now)
    let messages = try HAPublishPlan.messages(afterBatch: batch, configuration: try haConfiguration(), now: now)
    #expect(messages.count == 3)
    #expect(messages[0].topic == "homeassistant/device/6b1c2d3e/config")
    #expect(messages[0].retain)
    #expect(messages[1].topic == "ohe/6b1c2d3e/v1/status")
    #expect(messages[1].payload == Data("online".utf8))
    #expect(messages[1].retain)
    let state = messages[2]
    #expect(state.topic == "ohe/6b1c2d3e/v1/state/heart_rate/mean/P1D")
    #expect(!state.retain)
    let object = try #require(JSONSerialization.jsonObject(with: state.payload) as? [String: Any])
    #expect(object["value"] as? Double == 64)
    #expect(object["bucketStart"] as? String == "2024-01-01T00:00:00.000Z")
    #expect(object["state"] as? String == "open")
    #expect(object["computation"] as? String == "localSampleFold")
    for message in messages {
        // T-35: only config and status may be retained, and no message names a sample.
        #expect(HADiscovery.retainAllowed(topic: message.topic, payload: message.payload) == message.retain)
        let text = String(decoding: message.payload, as: UTF8.self)
        #expect(!text.contains("uuid"))
        #expect(!text.contains("\"qty\""))
    }
}

@Test func aBackfillOfOlderDaysPublishesNoState() throws {
    let now = haInstant(day: 10)
    let batch = try haAggregateBatch(
        days: [("2024-01-01", 60, 1), ("2024-01-02", 61, 1), ("2024-01-03", 62, 1)],
        now: now
    )
    let messages = try HAPublishPlan.messages(afterBatch: batch, configuration: try haConfiguration(), now: now)
    #expect(messages.count == 2)
    #expect(stateMessages(messages).isEmpty)
}

@Test func onlyTheBucketContainingNowIsPublishedAndItsNewestRevisionWins() throws {
    let now = haInstant(day: 3, hours: 18)
    let batch = try haAggregateBatch(
        days: [("2024-01-03", 70, 2), ("2024-01-02", 99, 1), ("2024-01-03", 55, 1)],
        now: now
    )
    let states = stateMessages(
        try HAPublishPlan.messages(afterBatch: batch, configuration: try haConfiguration(), now: now)
    )
    #expect(states.count == 1)
    let state = try #require(states.first)
    let object = try #require(JSONSerialization.jsonObject(with: state.payload) as? [String: Any])
    #expect(object["value"] as? Double == 70)
    #expect(object["bucketStart"] as? String == "2024-01-03T00:00:00.000Z")
}

@Test func aBucketThatEndedIsNotCurrentEvenWhenItIsTheNewestInTheBatch() throws {
    let now = haInstant(day: 2, hours: 0)
    let batch = try haAggregateBatch(days: [("2024-01-01", 64, 1)], now: now)
    let messages = try HAPublishPlan.messages(afterBatch: batch, configuration: try haConfiguration(), now: now)
    #expect(stateMessages(messages).isEmpty)
}

@Test func aMetricWithoutADiscoveredSensorGetsNoState() throws {
    let now = haInstant()
    let batch = try haAggregateBatch(days: [("2024-01-01", 64, 1)], now: now)
    let messages = try HAPublishPlan.messages(
        afterBatch: batch,
        configuration: try haConfiguration(metrics: [MetricCatalog.stepCount.id]),
        now: now
    )
    #expect(stateMessages(messages).isEmpty)
}

@Test func removalClearsTheRetainedDeviceAndStatus() throws {
    let messages = try HAPublishPlan.removal(configuration: try haConfiguration())
    #expect(messages.map(\.topic) == ["homeassistant/device/6b1c2d3e/config", "ohe/6b1c2d3e/v1/status"])
    for message in messages {
        #expect(message.retain)
        #expect(message.payload.isEmpty)
        #expect(HADiscovery.retainAllowed(topic: message.topic, payload: message.payload))
    }
}

@Test func discoveryConfigurationRejectsABadExporterIdAndDropsUnknownMetrics() throws {
    #expect(throws: HADiscoveryError.badExporterId) {
        _ = try HADiscoveryConfiguration(exporterId: "///", productName: "P", softwareVersion: "1", metrics: [])
    }
    // A scope that still names a type the catalogue dropped must not stop the batch.
    let configuration = try HADiscoveryConfiguration(
        exporterId: "6b1c2d3e",
        productName: "P",
        softwareVersion: "1",
        metrics: [MetricID(rawValue: "notAMetric"), MetricCatalog.stepCount.id]
    )
    #expect(configuration.metrics == [MetricCatalog.stepCount.id])
}

/// The aggregate line of a one-day batch, as a JSON object to edit.
private func haAggregateObject(metric: MetricID, day: String, now: Date) throws -> [String: Any] {
    let batch = try haAggregateBatch(metric: metric, days: [(day, 9_000, 1)], now: now)
    let lines = String(decoding: batch, as: UTF8.self).split(separator: "\n")
    let line = try #require(lines.first { $0.contains("\"kind\":\"aggregate\"") })
    return try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
}

@Test func aCurrentDayWithNoSamplesShowsZeroForASumAndUnknownForAMean() throws {
    let now = haInstant(hours: 12)
    var steps = try haAggregateObject(metric: MetricCatalog.stepCount.id, day: "2024-01-01", now: now)
    var heart = try haAggregateObject(metric: MetricCatalog.heartRate.id, day: "2024-01-01", now: now)
    steps.removeValue(forKey: "value")
    heart.removeValue(forKey: "value")
    let batch = try [steps, heart].map { try JSONSerialization.data(withJSONObject: $0) }
        .reduce(into: Data()) { $0.append($1); $0.append(0x0A) }
    let states = stateMessages(try HAPublishPlan.messages(
        afterBatch: batch,
        configuration: try haConfiguration(),
        now: now
    ))
    #expect(states.map(\.topic) == [
        "ohe/6b1c2d3e/v1/state/heart_rate/mean/P1D",
        "ohe/6b1c2d3e/v1/state/step_count/sum/P1D",
    ])
    let values = try states.map {
        try #require(JSONSerialization.jsonObject(with: $0.payload) as? [String: Any])["value"]
    }
    #expect(values.first is NSNull)
    #expect(values.last as? Double == 0)
}

@Test func aLineWithDuplicateSeriesKeysNeverPublishesOutsideTheDeclaredTopic() throws {
    let now = haInstant(hours: 12)
    let object = try haAggregateObject(metric: MetricCatalog.stepCount.id, day: "2024-01-01", now: now)
    let canonical = String(decoding: try JSONSerialization.data(withJSONObject: object, options: .sortedKeys), as: UTF8.self)
    // The scan reads the first `metricId`; a JSON parse keeps the last one.
    let tampered = canonical.replacingOccurrences(
        of: "\"metricId\":\"step_count\"",
        with: "\"metricId\":\"step_count\",\"metricId\":\"a\\/b\""
    )
    #expect(tampered != canonical)
    let states = stateMessages(try HAPublishPlan.messages(
        afterBatch: Data((tampered + "\n").utf8),
        configuration: try haConfiguration(),
        now: now
    ))
    // Whichever duplicate the parser keeps, the state goes to the declared topic or nowhere.
    #expect(states.allSatisfy { $0.topic == "ohe/6b1c2d3e/v1/state/step_count/sum/P1D" })
}
