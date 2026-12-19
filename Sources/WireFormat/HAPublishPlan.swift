// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import Foundation
import MetricCatalog

/// One MQTT message of the Home Assistant projection of a batch.
public struct HAMessage: Sendable, Equatable {
    public var topic: String
    public var payload: Data
    public var retain: Bool

    public init(topic: String, payload: Data, retain: Bool) {
        self.topic = topic
        self.payload = payload
        self.retain = retain
    }
}

/// What an MQTT destination tells Home Assistant about itself: the device, and one sensor
/// per enabled type that has a daily total. Types without one, and ids the catalogue no
/// longer knows, are dropped here, so this is the one place that decides which types get
/// sensors, and a stale scope can never stop the batch itself from being sent.
public struct HADiscoveryConfiguration: Sendable, Equatable {
    public let exporterId: String
    public let productName: String
    public let softwareVersion: String
    public let metrics: [MetricID]
    /// The retained device config, encoded once per configuration.
    public let deviceConfig: Data
    /// `MetricDeclaration.homeAssistantSeries` of every declared sensor, and whether it is a
    /// daily sum (a day with no samples is 0) rather than a daily mean (no value at all).
    let series: [String: Bool]

    public init(
        exporterId: String,
        productName: String,
        softwareVersion: String,
        metrics: [MetricID]
    ) throws {
        let id = try HADiscovery.sanitizeExporterId(exporterId)
        let declarations = metrics
            .compactMap { MetricCatalog.declaration(for: $0) }
            .filter(\.hasDailyTotal)
        self.exporterId = id
        self.productName = productName
        self.softwareVersion = softwareVersion
        self.metrics = declarations.map(\.id)
        self.series = Dictionary(
            declarations.map { ($0.homeAssistantSeries, $0.dailyStatistic == .sum) },
            uniquingKeysWith: { first, _ in first }
        )
        self.deviceConfig = try HADiscovery.encodeDeviceConfig(
            exporterId: id,
            productName: productName,
            metrics: self.metrics,
            softwareVersion: softwareVersion
        )
    }
}

/// Turns a delivered batch into the messages Home Assistant needs, without any I/O.
public enum HAPublishPlan {
    /// In publish order: the retained device config, the retained `online` status (the
    /// sink skips either one it already published unchanged in this run, #258), then one non-retained state message per
    /// declared sensor that has a current value in this batch.
    ///
    /// State selection: a state topic means "the value of the bucket that contains now".
    /// For each declared `(metricId, statistic, granularity)` the plan publishes only the
    /// aggregate whose bucket contains `now` (`bucketStart <= now < bucketEnd`), and of
    /// several revisions of that bucket in one batch, the one with the highest `emitSeq`.
    /// A batch of older days (a backfill, a widened scope, a reconcile of last week)
    /// publishes no state at all, so it can never overwrite today's value with an old
    /// day's. Closed buckets reach a receiver through the batch topic only.
    public static func messages(
        afterBatch batch: Data,
        configuration: HADiscoveryConfiguration,
        now: Date
    ) throws -> [HAMessage] {
        let topics = try RetainedTopics(configuration)
        var messages = [
            HAMessage(topic: topics.deviceConfig, payload: configuration.deviceConfig, retain: true),
            HAMessage(topic: topics.status, payload: HADiscovery.statusPayload(), retain: true),
        ]
        for aggregate in currentAggregates(in: batch, series: configuration.series, now: now) {
            messages.append(HAMessage(
                topic: try HAState.topic(
                    exporterId: configuration.exporterId,
                    wireId: aggregate.wireId,
                    statistic: aggregate.statistic,
                    granularity: aggregate.granularity
                ),
                payload: try HAState.encode(aggregate.point),
                retain: false
            ))
        }
        return messages
    }

    /// Clears the device (and with it every entity) and the retained status, so deleting
    /// everything leaves nothing of ours retained on the broker.
    public static func removal(configuration: HADiscoveryConfiguration) throws -> [HAMessage] {
        let topics = try RetainedTopics(configuration)
        return [topics.deviceConfig, topics.status].map {
            HAMessage(topic: $0, payload: HADiscovery.removalPayload(), retain: true)
        }
    }

    /// Scans only the series fields of each aggregate line, so a backfill of undeclared or
    /// past buckets costs no JSON parse; only lines that could be current are decoded.
    private static func currentAggregates(
        in batch: Data,
        series declared: [String: Bool],
        now: Date
    ) -> [CurrentAggregate] {
        var newest: [String: CurrentAggregate] = [:]
        NativeWire.enumerateLines(in: batch) { line in
            guard NDJSONFieldScan.unescapedString(named: "kind", in: line) == "aggregate",
                  let wireId = NDJSONFieldScan.unescapedString(named: "metricId", in: line),
                  let statistic = NDJSONFieldScan.unescapedString(named: "statistic", in: line),
                  let granularity = NDJSONFieldScan.unescapedString(named: "granularity", in: line)
            else { return }
            let series = MetricDeclaration.homeAssistantSeries(
                wireId: wireId,
                statistic: statistic,
                granularity: granularity
            )
            guard let cumulative = declared[series],
                  let aggregate = CurrentAggregate(line: line, series: series, cumulative: cumulative),
                  aggregate.start <= now, now < aggregate.end
            else { return }
            if let kept = newest[series], kept.emitSeq > aggregate.emitSeq { return }
            newest[series] = aggregate
        }
        return newest.values.sorted { $0.series < $1.series }
    }
}

private struct RetainedTopics {
    let deviceConfig: String
    let status: String

    init(_ configuration: HADiscoveryConfiguration) throws {
        deviceConfig = try HADiscovery.deviceConfigTopic(exporterId: configuration.exporterId)
        status = try HADiscovery.statusTopic(exporterId: configuration.exporterId)
    }
}

private struct CurrentAggregate {
    var series: String
    var wireId: String
    var statistic: String
    var granularity: String
    var start: Date
    var end: Date
    var emitSeq: Int
    var point: HAStatePoint

    /// nil for a line that is not a complete aggregate. A current day with no samples
    /// carries no `value`, and state messages are not retained, so it must still publish
    /// or yesterday's value lingers as today's: a daily sum shows 0, a daily mean shows
    /// unknown (`null`).
    ///
    /// The series is re-derived from the parsed fields and must equal the scanned one, so
    /// a line with duplicate keys can never publish to a topic other than the declared one.
    init?(line: Data, series: String, cumulative: Bool) {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let wireId = object["metricId"] as? String,
              let statistic = object["statistic"] as? String,
              let granularity = object["granularity"] as? String,
              let bucketStart = object["bucketStart"] as? String,
              let bucketEnd = object["bucketEnd"] as? String,
              let start = Self.instant(bucketStart),
              let end = Self.instant(bucketEnd),
              MetricDeclaration.homeAssistantSeries(
                  wireId: wireId,
                  statistic: statistic,
                  granularity: granularity
              ) == series,
              let tz = object["tzId"] as? String,
              let sampleCount = (object["sampleCount"] as? NSNumber)?.intValue,
              let state = object["state"] as? String,
              let computation = object["computation"] as? String
        else { return nil }
        let value = (object["value"] as? NSNumber)?.doubleValue ?? (cumulative ? 0 : nil)
        self.series = series
        self.wireId = wireId
        self.statistic = statistic
        self.granularity = granularity
        self.start = start
        self.end = end
        self.emitSeq = (object["emitSeq"] as? NSNumber)?.intValue ?? 0
        self.point = HAStatePoint(
            value: value,
            bucketStart: bucketStart,
            bucketEnd: bucketEnd,
            timeZoneIdentifier: tz,
            sampleCount: sampleCount,
            state: state,
            computation: computation
        )
    }

    /// Bucket bounds are UTC instants, with fractional seconds as the engine writes them.
    private static func instant(_ raw: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
            ?? (try? Date(raw, strategy: .iso8601))
    }
}
