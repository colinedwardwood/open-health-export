// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import AppServices
import CoreDomain
import EnginePorts
import Foundation
import TestSupport
import Testing

private func event(
    _ id: String,
    _ kind: RunOutcome.Kind,
    at epoch: TimeInterval,
    destination: String = "local-file",
    trigger: RunTrigger = .manual,
    records: Int = 0,
    errorClass: String? = nil
) -> RunEvent {
    var facts = RunHistoryFacts.empty
    facts.destinationID = destination
    facts.metric = "heartRate"
    return RunEvent(
        runID: RunID(rawValue: id),
        outcomeKind: kind.rawValue,
        detail: "",
        trigger: trigger,
        samplesCommitted: records,
        wallTimeEpoch: epoch,
        errorClass: errorClass,
        facts: facts
    )
}

@Test func problemsFilterShowsOnlyRunsThatDidNotDeliver() {
    let events = [
        event("a", .success, at: 10, records: 1_204),
        event("b", .failed, at: 20, destination: "mqtt", errorClass: ErrorClass.destinationUnreachable.rawValue),
        event("c", .successNothingDue, at: 30),
    ]
    let problems = HistoryPresentation.rows(events, filter: .problems)
    #expect(problems.map(\.event.runID.rawValue) == ["b"])
    #expect(HistoryPresentation.rows(events, filter: .all).map(\.event.runID.rawValue) == ["c", "b", "a"])
    #expect(HistoryPresentation.rows(events, filter: .all, destinationID: "mqtt").count == 1)
}

@Test func aMissingCSVIsAProblemThatSaysTheJSONLinesFileWasSaved() {
    var notice = event("a", .success, at: 10, records: 3)
    notice.outcomeKind = RunEvent.sidecarsNotWrittenOutcomeKind
    let row = HistoryPresentation.row(notice)
    #expect(row.result == "The JSON Lines file was saved, but the CSV beside it wasn't.")
    #expect(row.isProblem)
    #expect(row.state == .partial)
    #expect(row.destination == "Archive folder")
    let delivered = HistoryPresentation.row(event("a", .success, at: 10, records: 3))
    #expect(row.id != delivered.id)
    var csvKept = notice
    csvKept.detail = RunEvent.sidecarsCSVWrittenDetail
    let otherCopies = HistoryPresentation.row(csvKept)
    #expect(otherCopies.result == "The JSON Lines file and its CSV were saved, but the other copies beside them weren't.")
    #expect(otherCopies.isProblem)
    notice.outcomeKind = RunEvent.traceparentAutoDisabledOutcomeKind
    let retried = HistoryPresentation.row(notice)
    #expect(retried.result == "Sent again without the trace header, which the destination refused.")
    #expect(!retried.isProblem)
    // A note is not a delivered run, and a trace-header retry is not a problem.
    #expect(
        HistoryPresentation.emptyCopy([notice, delivered.event], filter: .problems).english
            == "No problems in the last 90 days. 1 run delivered."
    )
    let ranked = RunHistory.problemsFirst([delivered.event, notice])
    #expect(ranked.map(\.outcomeKind) == [RunEvent.traceparentAutoDisabledOutcomeKind, "success"])
}

@Test func rowsSayWhatHappenedInWords() {
    let row = HistoryPresentation.row(event("a", .success, at: 10, trigger: .bgAppRefresh, records: 1_204))
    #expect(row.result.english == "Delivered 1,204 records.")
    #expect(row.trigger == "Background")
    #expect(row.destination == "Archive folder")
    #expect(row.typeName == "Heart rate")
    let failed = HistoryPresentation.row(event("b", .failed, at: 10, errorClass: "somethingNew"))
    #expect(failed.result == "Not delivered.")
    for trigger in RunTrigger.allCases {
        let words = HistoryPresentation.trigger(trigger).english
        #expect(words != trigger.rawValue, "\(trigger)")
        #expect(words.range(of: "[a-z][A-Z]", options: .regularExpression) == nil, "\(trigger): \(words)")
    }
}

@Test func anEmptyProblemsListSaysHowManyRunsDelivered() {
    let events = [event("a", .success, at: 1), event("b", .success, at: 2)]
    #expect(HistoryPresentation.emptyCopy(events, filter: .problems).english == "No problems in the last 90 days. 2 runs delivered.")
    #expect(HistoryPresentation.emptyCopy([], filter: .problems).english == RunHistoryDetail.emptyStateCopy)
}

@Test func everyExportOfOneTypeToOneDestinationIsItsOwnHistoryRow() throws {
    // #319: every run of a type shares `run-<metric>`, so a second export used to
    // reuse the first row's ID. The journal's own row key tells them apart.
    let store = MemoryTransaction()
    for epoch: TimeInterval in [10, 20, 20] {
        try store.appendJournal(event("run-heartRate", .success, at: epoch, records: 3))
    }
    let ids = HistoryPresentation.rows(store.journal, filter: .all).map(\.id)
    #expect(Set(ids).count == 3)
}
