// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

#if canImport(HealthKit)
@preconcurrency import HealthKit
import CoreDomain
import Foundation
@testable import HealthKitSource
import CoreTemporal
import MetricCatalog
import RunJournal
import Testing

private final class FakeObserverStore: ObserverHealthStore, @unchecked Sendable {
    private let lock = NSLock()
    private let failing: Set<String>
    private(set) var executed: [HKSampleType] = []
    private(set) var stopped = 0
    private(set) var backgroundDelivery: [String] = []

    init(failing: Set<String> = []) {
        self.failing = failing
    }

    func execute(_ query: HKQuery) {
        lock.withLock {
            if let type = query.objectType as? HKSampleType { executed.append(type) }
        }
    }

    func stop(_ query: HKQuery) {
        lock.withLock { stopped += 1 }
    }

    func enableBackgroundDelivery(
        for type: HKObjectType,
        frequency: HKUpdateFrequency,
        withCompletion completion: @escaping @Sendable (Bool, (any Error)?) -> Void
    ) {
        let fails = lock.withLock {
            backgroundDelivery.append(type.identifier)
            return failing.contains(type.identifier)
        }
        completion(!fails, fails ? CocoaError(.featureUnsupported) : nil)
    }
}

private func coordinator(_ store: FakeObserverStore) -> HealthKitObserverCoordinator {
    HealthKitObserverCoordinator(
        store: store,
        wakeLedger: WakeLedger(
            path: FileManager.default.temporaryDirectory
                .appendingPathComponent("ohe-wake-\(UUID().uuidString).ndjson").path
        ),
        isAvailable: { true }
    )
}

/// #28: every metric a person can select, other than characteristics, resolves to a
/// sample type an observer can watch.
@Test func everySelectableSampleMetricHasAnObservableType() {
    let unresolved = MetricCatalog.selectable
        .map(\.id)
        .filter { !MetricCatalog.isCharacteristic($0) }
        .filter { HealthKitObserverCoordinator.sampleType(for: $0) == nil }
    #expect(unresolved.isEmpty, "\(unresolved)")
}

/// #28: sleep, workouts and category types used to throw and take every observer down
/// with them. Each type now gets its own observer and background delivery.
@Test func quantityCategoryAndWorkoutTypesEachRegister() async throws {
    let store = FakeObserverStore()
    let metrics = [
        MetricCatalog.stepCount.id,
        MetricCatalog.sleepAnalysis.id,
        MetricCatalog.workout.id,
        MetricCatalog.mindfulSession.id,
    ]
    let registration = try await coordinator(store).start(metrics: metrics) { _ in }
    #expect(registration.registered == metrics)
    #expect(registration.failures.isEmpty)
    #expect(store.executed.count == metrics.count)
    #expect(store.backgroundDelivery.count == metrics.count)
}

@Test func oneFailedRegistrationLeavesTheOthersObserved() async throws {
    let store = FakeObserverStore(failing: [HKCategoryTypeIdentifier.sleepAnalysis.rawValue])
    let metrics = [
        MetricCatalog.stepCount.id,
        MetricCatalog.sleepAnalysis.id,
        MetricCatalog.workout.id,
    ]
    let registration = try await coordinator(store).start(metrics: metrics) { _ in }
    #expect(registration.registered == [MetricCatalog.stepCount.id, MetricCatalog.workout.id])
    #expect(registration.failures.keys.sorted { $0.rawValue < $1.rawValue } == [MetricCatalog.sleepAnalysis.id])
    #expect(store.stopped == 1)
}
private final class Acks: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func add() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

/// #208: a delivery whose export outlasts the budget is still acknowledged, once,
/// and both the wake and the overrun are recorded.
@Test func aSlowObserverExportIsAcknowledgedWithinTheBudget() async throws {
    let directory = FileManager.default.temporaryDirectory
    let wakes = WakeLedger(path: directory.appendingPathComponent("ohe-wake-\(UUID().uuidString).ndjson").path)
    let overruns = WakeLedger(path: directory.appendingPathComponent("ohe-overrun-\(UUID().uuidString).ndjson").path)
    let acks = Acks()
    HealthKitObserverCoordinator.handleWake(
        metric: MetricCatalog.stepCount.id,
        error: nil,
        completion: { acks.add() },
        wakeLedger: wakes,
        clock: SystemClock(),
        wakeBudget: .milliseconds(50),
        overrunLedger: overruns,
        onWake: { _ in try? await Task.sleep(for: .seconds(2)) }
    )
    // The loop ends as soon as the work is done; the long limit is for loaded CI runners.
    let deadline = ContinuousClock.now + .seconds(60)
    while try acks.count == 0 || overruns.records().isEmpty, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(acks.count == 1)
    #expect(try wakes.records().count == 1)
    #expect(try overruns.records().count == 1)
}

/// A failed delivery is acknowledged at once and never starts an export.
@Test func aFailedObserverDeliveryIsAcknowledgedWithoutExporting() throws {
    let wakes = WakeLedger(
        path: FileManager.default.temporaryDirectory.appendingPathComponent("ohe-wake-\(UUID().uuidString).ndjson").path
    )
    let acks = Acks()
    let exports = Acks()
    HealthKitObserverCoordinator.handleWake(
        metric: MetricCatalog.stepCount.id,
        error: CocoaError(.featureUnsupported),
        completion: { acks.add() },
        wakeLedger: wakes,
        clock: SystemClock(),
        wakeBudget: .seconds(15),
        overrunLedger: nil,
        onWake: { _ in exports.add() }
    )
    #expect(acks.count == 1)
    #expect(exports.count == 0)
    #expect(try wakes.records().count == 1)
}
#endif

private final class Holds: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    func add(_ event: String) { lock.withLock { events.append(event) } }
    var log: [String] { lock.withLock { events } }
}

/// #208: background time is held before HealthKit is acknowledged, and kept until the
/// export has run, so an acknowledged wake can't be suspended before it exports.
@Test func aWakeHoldsBackgroundTimeUntilItsExportHasRun() async throws {
    let directory = FileManager.default.temporaryDirectory
    let wakes = WakeLedger(path: directory.appendingPathComponent("ohe-wake-\(UUID().uuidString).ndjson").path)
    let events = Holds()
    HealthKitObserverCoordinator.handleWake(
        metric: MetricCatalog.stepCount.id,
        error: nil,
        completion: { events.add("ack") },
        wakeLedger: wakes,
        clock: SystemClock(),
        wakeBudget: .milliseconds(50),
        overrunLedger: nil,
        holdForWork: {
            events.add("hold")
            return { events.add("release") }
        },
        onWake: { _ in
            try? await Task.sleep(for: .milliseconds(300))
            events.add("export")
        }
    )
    #expect(events.log.first == "hold")
    // The loop ends as soon as the work is done; the long limit is for loaded CI runners.
    let deadline = ContinuousClock.now + .seconds(60)
    while !events.log.contains("release"), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(events.log == ["hold", "ack", "export", "release"])
}
