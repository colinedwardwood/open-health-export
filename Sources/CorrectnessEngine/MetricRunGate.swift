// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain

/// #31: at most one `ExportRun` per metric in a process at a time.
///
/// Foreground catch-up, observer wakes, background tasks, Shortcuts and the Control
/// Centre control all start exports independently. A run loads its cursor at the
/// start and commits it much later, so two overlapping runs of one metric read the
/// same page, enqueue it twice, and the slower one can move the cursor back. A second
/// run now waits for the first and then starts from the cursor it left.
///
/// #216: backfill, reconcile and pending-delivery drains send the same metric's
/// batches, so they take the gate too. A sweep a live run starts for itself already
/// holds it, which is why `holding` is reentrant within one task tree.
actor MetricRunGate {
    static let shared = MetricRunGate()

    /// The metrics the current task already holds the gate for.
    @TaskLocal private static var held: Set<MetricID> = []

    /// Runs `body` with `metric`'s gate held, waiting for any other holder first.
    nonisolated func holding<T: Sendable>(
        _ metric: MetricID,
        _ body: () async throws -> T
    ) async throws -> T {
        if Self.held.contains(metric) { return try await body() }
        await acquire(metric)
        do {
            let value = try await Self.$held.withValue(Self.held.union([metric])) {
                try await body()
            }
            await release(metric)
            return value
        } catch {
            await release(metric)
            throw error
        }
    }

    /// #241: every metric's gate at once, for a change no run of any metric may
    /// straddle. Taken in one fixed order, so two such callers cannot each hold part of
    /// what the other waits for; single-metric holders never take a second gate.
    nonisolated func holdingAll<T: Sendable>(
        _ metrics: Set<MetricID>,
        _ body: () async throws -> T
    ) async throws -> T {
        try await holdingInOrder(metrics.sorted { $0.rawValue < $1.rawValue }[...], body)
    }

    private nonisolated func holdingInOrder<T: Sendable>(
        _ metrics: ArraySlice<MetricID>,
        _ body: () async throws -> T
    ) async throws -> T {
        guard let first = metrics.first else { return try await body() }
        return try await holding(first) { try await holdingInOrder(metrics.dropFirst(), body) }
    }

    private var busy: Set<MetricID> = []
    private var waiters: [MetricID: [CheckedContinuation<Void, Never>]] = [:]

    private func acquire(_ metric: MetricID) async {
        guard busy.contains(metric) else {
            busy.insert(metric)
            return
        }
        await withCheckedContinuation { waiters[metric, default: []].append($0) }
    }

    /// Hands the metric straight to the next waiter, in arrival order, so a run that
    /// was queued cannot be overtaken by one that arrives later.
    private func release(_ metric: MetricID) {
        guard var queue = waiters[metric], !queue.isEmpty else {
            busy.remove(metric)
            return
        }
        let next = queue.removeFirst()
        waiters[metric] = queue.isEmpty ? nil : queue
        next.resume()
    }
}
