// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import CoreTemporal
import EnginePorts
import Foundation
import MetricCatalog

enum AggregateResolver {
    static func plans(
        metric: MetricID,
        days: Set<String>,
        samples: [SampleRecord],
        statistics: (any StatisticsSource)?,
        store: any StateStore,
        context: TemporalContext,
        computedAt: String,
        observedAt: String,
        now: Date,
        emptyDays: Set<String> = []
    ) async throws -> [AggregateDayPlan] {
        guard let declaration = MetricCatalog.declaration(for: metric),
              declaration.hasDailyTotal else {
            return []
        }
        var plans: [AggregateDayPlan] = []
        let usesStatistics = declaration.usesHealthKitStatistics
        for day in days.sorted() {
            if usesStatistics {
                guard let statistics,
                      let canonical = try await statistics.dailyBucket(metric: metric, day: day)
                else {
                    // No statistics yet: a day being opened is sent as an empty bucket, which
                    // has the same bucket key, so the first real total revises it.
                    if statistics != nil, emptyDays.contains(day),
                       let empty = try await emptyPlan(metric: metric, day: day, store: store, context: context,
                                                       computedAt: computedAt, observedAt: observedAt, now: now) {
                        plans.append(empty)
                    }
                    continue
                }
                let plan = try await store.transact { tx -> AggregateDayPlan? in
                    let prior = try tx.loadAggregateEmitSeq(bucketKey: canonical.bucketKey)
                    return AggregateDrain.planStatisticsDay(
                        metric: metric,
                        day: day,
                        canonical: canonical,
                        context: context,
                        emitSeq: (prior ?? 0) + 1,
                        computedAt: computedAt,
                        observedAt: observedAt,
                        now: now,
                        priorEmitSeq: prior
                    )
                }
                if let plan { plans.append(plan) }
                continue
            }

            let plan = try await store.transact { tx -> AggregateDayPlan? in
                guard let probe = AggregateDrain.planDay(
                    metric: metric,
                    day: day,
                    samples: samples,
                    context: context,
                    emitSeq: 1,
                    computedAt: computedAt,
                    observedAt: observedAt,
                    now: now
                ) else { return nil }
                let prior = try tx.loadAggregateEmitSeq(bucketKey: probe.record.bucketKey)
                return AggregateDrain.planDay(
                    metric: metric,
                    day: day,
                    samples: samples,
                    context: context,
                    emitSeq: (prior ?? 0) + 1,
                    computedAt: computedAt,
                    observedAt: observedAt,
                    now: now,
                    priorEmitSeq: prior
                )
            }
            if let plan { plans.append(plan) }
        }
        return plans
    }

    private static func emptyPlan(
        metric: MetricID,
        day: String,
        store: any StateStore,
        context: TemporalContext,
        computedAt: String,
        observedAt: String,
        now: Date
    ) async throws -> AggregateDayPlan? {
        try await store.transact { tx -> AggregateDayPlan? in
            guard let probe = AggregateDrain.planDay(
                metric: metric, day: day, samples: [], context: context, emitSeq: 1,
                computedAt: computedAt, observedAt: observedAt, now: now
            ), try tx.loadAggregateEmitSeq(bucketKey: probe.record.bucketKey) == nil
            else { return nil }
            return probe
        }
    }
}
