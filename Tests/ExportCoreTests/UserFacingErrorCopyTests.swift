// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CompanionWire
import CoreDomain
import CorrectnessEngine
import DestinationTrust
import EnginePorts
import Foundation
import NetEgress
import Testing

@Test func configurationAndEgressErrorsOmitHostsAndSecrets() throws {
    let host = "clinic.example"
    let allowlist = try #require(EgressError.notAllowlisted(host).errorDescription)
    #expect(!allowlist.contains(host))
    #expect(!allowlist.contains("password"))

    let field = try #require(
        DestinationConfigurationPortabilityError.unsupportedField("password").errorDescription
    )
    #expect(!field.contains("password"))
    #expect(
        DestinationConfigurationPortabilityError.confirmationMismatch.errorDescription?
            .contains("confirmation phrase") == true
    )

    let pin = try #require(PinError.mismatch.errorDescription)
    #expect(pin.contains("stopped before sending data"))
    #expect(!pin.contains(host))

    #expect(PairingError.payloadShape.errorDescription == "This pairing code is not valid.")
    #expect(
        DestinationSendError.deviceLocked.errorDescription
            == ErrorClassManifest.record(for: .deviceLocked).userFacingCopy
    )
    #expect(
        DestinationSendError.internalFault("clinic.example/secret").errorDescription?
            .contains("clinic.example") == false
    )
    #expect(ErrorClassManifest.userFacingReason(forRaw: "none", destinationID: nil) == nil)
    #expect(ErrorClassManifest.userFacingReason(forRaw: "mystery", destinationID: nil) == "mystery")
    #expect(
        ErrorClassManifest.userFacingReason(forRaw: ErrorClass.destinationUnreachable.rawValue, destinationID: nil)
            == ErrorClassManifest.record(for: .destinationUnreachable).userFacingCopy
    )
    #expect(
        DestinationSendError.healthDataRestricted.errorDescription
            == ErrorClassManifest.record(for: .healthDataRestricted).userFacingCopy
    )
}

