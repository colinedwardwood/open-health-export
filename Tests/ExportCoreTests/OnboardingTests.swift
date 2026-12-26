// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import AppServices
import CoreDomain
import CoreTemporal
import Foundation
import MetricCatalog
import Testing

@Test func firstRunWalksEveryScreenWithTheDisclosureBeforeHealth() {
    var step: OnboardingStep? = OnboardingPlan.launchStep(disclosureAcknowledged: false)
    var seen: [OnboardingStep] = []
    while let current = step {
        seen.append(current)
        step = OnboardingPlan.next(after: current, resuming: false, destinationReady: true)
    }
    #expect(seen == OnboardingStep.allCases)
    #expect(seen.firstIndex(of: .howItWorks)! < seen.firstIndex(of: .healthAccess)!)
}

@Test func skippingTheDestinationNeverReachesAnExport() {
    #expect(OnboardingPlan.next(after: .healthAccess, resuming: false, destinationReady: false) == nil)
    #expect(OnboardingPlan.next(after: .destination, resuming: false, destinationReady: false) == .howItWorks)
}

@Test func finishSetupResumesWithoutTheWelcomeOrTheDisclosure() {
    let steps = OnboardingPlan.steps(resuming: true)
    #expect(!steps.contains(.welcome))
    #expect(!steps.contains(.howItWorks))
    #expect(OnboardingPlan.next(after: .destination, resuming: true, destinationReady: true) == .healthAccess)
}

@Test func onboardingOnlyStartsBeforeTheDisclosure() {
    #expect(OnboardingPlan.launchStep(disclosureAcknowledged: false) == .welcome)
    #expect(OnboardingPlan.launchStep(disclosureAcknowledged: true) == nil)
}

@Test func firstExportCoversTheLastSevenDays() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
    let now = Date(timeIntervalSince1970: 1_790_000_000) // 2026-09-21T12:53:20Z
    let start = OnboardingPlan.defaultScopeStart(now: now, calendar: calendar)
    #expect(start == Date(timeIntervalSince1970: 1_789_344_000)) // 2026-09-14T00:00:00Z
}

@Test func coreDailyNamesReadAsWords() {
    let names = MetricCatalog.coreDaily.map(\.displayName)
    #expect(names.contains("Step count"))
    #expect(names.contains("Heart rate"))
    #expect(names.contains("Sleep"))
    for name in names {
        #expect(!name.contains("_"), "\(name)")
        #expect(name.first?.isUppercase == true, "\(name)")
    }
    #expect(MetricCatalog.vo2Max.displayName == "VO₂ max")
}

/// #45: the first export failed on Mindful minutes because the export asked the
/// quantity-only day reader for a category type.
@Test func dayReaderCoversQuantityAndCategoryTypesAndTotalsOnlyWhereDeclared() {
    #expect(MetricCatalog.stepCount.readsByDay)
    #expect(MetricCatalog.mindfulSession.readsByDay)
    #expect(MetricCatalog.sleepAnalysis.readsByDay)
    #expect(!MetricCatalog.workout.readsByDay)
    #expect(MetricCatalog.stepCount.hasDailyTotal)
    #expect(MetricCatalog.mindfulSession.hasDailyTotal)
    #expect(!MetricCatalog.sleepAnalysis.hasDailyTotal)
    #expect(!MetricCatalog.workout.hasDailyTotal)
}

/// #300: "Send all earlier history" widens the first export's seven-day grant to
/// everything, keeps its types and end, and so owes the folder a backfill from that start.
@Test func sendingAllEarlierHistoryWidensTheSevenDayGrant() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
    let now = Date(timeIntervalSince1970: 1_790_000_000)
    let types: Set<MetricID> = [MetricCatalog.stepCount.id, MetricCatalog.heartRate.id]
    let first = try DestinationExportScope(
        destinationID: "local-file",
        metrics: types,
        startInclusive: OnboardingPlan.defaultScopeStart(now: now, calendar: calendar)
    )
    let all = try OnboardingPlan.allHistoryScope(widening: first)
    #expect(all.destinationID == "local-file")
    #expect(all.metrics == types)
    #expect(all.startInclusive == OnboardingPlan.allHistoryScopeStart)
    #expect(all.endExclusive == nil)
    #expect(OnboardingPlan.allHistoryScopeStart == ISO8601DateFormatter().date(from: "1900-01-01T00:00:00Z"))

    let owed = try #require(ScopeWidening.between(old: first, new: all))
    #expect(Set(owed.metrics) == types)
    #expect(owed.since == OnboardingPlan.allHistoryScopeStart)

    // A grant already reaching further back is never narrowed.
    let older = try DestinationExportScope(
        destinationID: "local-file",
        metrics: types,
        startInclusive: Date(timeIntervalSince1970: -3_000_000_000)
    )
    #expect(try OnboardingPlan.allHistoryScope(widening: older).startInclusive == older.startInclusive)
}
