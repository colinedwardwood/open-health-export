// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import AppServices
import CoreDomain
import EnginePorts
import Foundation
import Testing
import Watchdog

private func keys(_ copy: LocalizedCopy) -> String {
    flatten(copy).map(\.key).joined(separator: " ")
}

private func historyText(_ errorClass: ErrorClass, destinationID: String) -> String {
    keys(HistoryPresentation.row(historyEvent(
        .failed, errorClass: errorClass.rawValue, trigger: .manual, records: 0, destinationID: destinationID
    )).result)
}

private func statusTexts(_ errorClass: ErrorClass, destinationID: String) -> [String] {
    let snapshot = DestinationStatusSnapshot(
        destinationID: destinationID, enabled: true, state: .failing,
        errorClass: errorClass.rawValue, writtenAtEpoch: 2_000
    )
    let row = StatusDashboard.rows([snapshot], nowEpoch: 2_000) { _ in "now" }
    let line = DestinationStatusLine.render(snapshot, nowEpoch: 2_000) { _ in "now" }
    return row.map { keys($0.detail) } + [line]
}

/// #256: a broker, a server or Home Assistant that can't be reached never tells the
/// person to look for a Mac; the companion keeps its own copy.
@Test(arguments: ["mqtt", "https", "home-assistant", "local-file"])
func aDestinationThatIsNotTheCompanionNeverMentionsAMac(destinationID: String) {
    for errorClass in [ErrorClass.destinationUnreachable, .localNetworkDenied] {
        let texts = [historyText(errorClass, destinationID: destinationID)]
            + statusTexts(errorClass, destinationID: destinationID)
        for text in texts {
            #expect(!text.contains("Mac"), "\(destinationID) \(errorClass): \(text)")
            #expect(!text.contains("companion"), "\(destinationID) \(errorClass): \(text)")
        }
    }
}

@Test func eachNetworkDestinationNamesWhatCouldNotBeReached() {
    let expected = [
        "mqtt": "Couldn't reach the MQTT broker.",
        "https": "Couldn't reach the server.",
        "home-assistant": "Couldn't reach Home Assistant.",
        "companion": "Couldn't find your Mac on this network.",
    ]
    for (destinationID, opening) in expected {
        let copy = ErrorClassManifest.userFacingCopy(for: .destinationUnreachable, destinationID: destinationID)
        #expect(copy.hasPrefix(opening), "\(destinationID): \(copy)")
        #expect(historyText(.destinationUnreachable, destinationID: destinationID).contains(opening))
        #expect(statusTexts(.destinationUnreachable, destinationID: destinationID).allSatisfy { $0.contains(opening) })
    }
    #expect(
        ErrorClassManifest.userFacingCopy(for: .localNetworkDenied, destinationID: "companion")
            .contains("cannot find your Mac")
    )
}

/// The manifest matches destination ids as strings; a renamed id would fall back to
/// the generic copy without a compile error. Every network destination has its own.
@Test func everyNetworkDestinationIDHasItsOwnUnreachableCopy() {
    let generic = ErrorClassManifest.record(for: .destinationUnreachable).userFacingCopy
    for destinationID in DestinationRepository.healthDestinationIDs where destinationID != "local-file" {
        #expect(
            ErrorClassManifest.userFacingCopy(for: .destinationUnreachable, destinationID: destinationID) != generic,
            "\(destinationID) falls back to the generic copy"
        )
    }
}

@Test func withNoDestinationTheCopyIsTheGenericRecord() {
    for errorClass in ErrorClass.allCases {
        #expect(
            ErrorClassManifest.userFacingCopy(for: errorClass, destinationID: nil)
                == ErrorClassManifest.record(for: errorClass).userFacingCopy
        )
    }
    #expect(!ErrorClassManifest.record(for: .destinationUnreachable).userFacingCopy.contains("Mac"))
    #expect(!ErrorClassManifest.record(for: .localNetworkDenied).userFacingCopy.contains("Mac"))
}
