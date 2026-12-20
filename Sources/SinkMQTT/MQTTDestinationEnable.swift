// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import DestinationTrust
import Foundation
import NetEgress
import WireFormat

public struct MQTTDestinationProbe: Sendable {
    public let destination: MQTTDestination
    public let report: DestinationTestReport
    public let identity: TLSIdentity?
    public let preview: Data
    public let pin: PinRecord?
    public let pendingEvents: [TrustEvent]
}

/// Completes R-25 before an MQTT destination can carry health payloads.
public enum MQTTDestinationEnable {
    public static func probe(
        destination: MQTTDestination,
        pipe: any MQTTBytePipe,
        exporterID: String,
        emittedAt: String,
        identity: TLSIdentity? = nil,
        pinPolicy: PinPolicy = .leaf,
        canaryCode: String = "OHE1-MQTT",
        meteredPolicy: MeteredNetworkPolicy = .refuseMetered,
        pathConditions: NetworkPathConditions = .clear,
        confirmedLeafSPKISha256: String? = nil,
        onProgress: DestinationTestProgress? = nil
    ) async throws -> MQTTDestinationProbe {
        let prepared = try await prepare(
            destination: destination,
            pipe: pipe,
            exporterID: exporterID,
            emittedAt: emittedAt,
            identity: identity,
            pinPolicy: pinPolicy,
            canaryCode: canaryCode,
            meteredPolicy: meteredPolicy,
            pathConditions: pathConditions,
            confirmedLeafSPKISha256: confirmedLeafSPKISha256,
            onProgress: onProgress
        )
        guard prepared.report.allowsEnablement else {
            throw SetupError.refusingEnablement(prepared.report)
        }
        var setup = prepared.setup
        return MQTTDestinationProbe(
            destination: destination,
            report: prepared.report,
            identity: prepared.identity,
            preview: prepared.preview,
            pin: setup.pin,
            pendingEvents: setup.drainEvents()
        )
    }

    public static func commit(
        probe: MQTTDestinationProbe,
        pipe: any MQTTBytePipe
    ) throws -> (destination: VerifiedDestination, events: [TrustEvent]) {
        var setup = DestinationSetup()
        try setup.resumeAfterPassedTest(
            preview: probe.preview,
            pin: probe.pin,
            identity: probe.identity,
            testReport: probe.report
        )
        let verified = try setup.enable(
            sink: MQTTSink(destination: probe.destination, pipe: pipe)
        )
        return (verified, probe.pendingEvents + setup.drainEvents())
    }

    public static func complete(
        destination: MQTTDestination,
        pipe: any MQTTBytePipe,
        exporterID: String,
        emittedAt: String,
        identity: TLSIdentity? = nil,
        pinPolicy: PinPolicy = .leaf,
        canaryCode: String = "OHE1-MQTT",
        meteredPolicy: MeteredNetworkPolicy = .refuseMetered,
        pathConditions: NetworkPathConditions = .clear,
        confirmedLeafSPKISha256: String? = nil
    ) async throws -> (
        destination: VerifiedDestination,
        events: [TrustEvent],
        report: DestinationTestReport,
        identity: TLSIdentity?,
        preview: Data
    ) {
        let probe = try await probe(
            destination: destination,
            pipe: pipe,
            exporterID: exporterID,
            emittedAt: emittedAt,
            identity: identity,
            pinPolicy: pinPolicy,
            canaryCode: canaryCode,
            meteredPolicy: meteredPolicy,
            pathConditions: pathConditions,
            confirmedLeafSPKISha256: confirmedLeafSPKISha256
        )
        let committed = try commit(probe: probe, pipe: pipe)
        return (
            committed.destination,
            committed.events,
            probe.report,
            probe.identity,
            probe.preview
        )
    }

    public static func resume(
        destination: MQTTDestination,
        pipe: any MQTTBytePipe,
        testReport: DestinationTestReport
    ) throws -> VerifiedDestination {
        var setup = DestinationSetup()
        try setup.resumeEnabled(testReport: testReport)
        return try setup.enable(sink: MQTTSink(destination: destination, pipe: pipe))
    }

    private static func prepare(
        destination: MQTTDestination,
        pipe: any MQTTBytePipe,
        exporterID: String,
        emittedAt: String,
        identity: TLSIdentity?,
        pinPolicy: PinPolicy,
        canaryCode: String,
        meteredPolicy: MeteredNetworkPolicy,
        pathConditions: NetworkPathConditions,
        confirmedLeafSPKISha256: String?,
        onProgress: DestinationTestProgress?
    ) async throws -> (
        setup: DestinationSetup,
        identity: TLSIdentity?,
        preview: Data,
        report: DestinationTestReport
    ) {
        try MeteredNetworkGate.require(path: pathConditions, policy: meteredPolicy)
        let canary = try NativeWire.encodeCanary(
            code: canaryCode,
            batchID: BatchID(rawValue: "00000000-0000-4000-8000-000000000090"),
            envelope: WireEnvelope(
                exporterId: exporterID,
                seq: 1,
                emittedAt: emittedAt,
                observedAt: emittedAt
            )
        )
        var setup = DestinationSetup()
        try setup.recordPreview(canary)
        try setup.markCanarySent(code: canaryCode)
        try setup.confirmCanary(canaryCode)
        let observed: TLSIdentity?
        if let identity {
            observed = identity
        } else {
            observed = await pipe.identity()
        }
        do {
            try pin(
                &setup,
                observed: observed,
                destination: destination,
                emittedAt: emittedAt,
                pinPolicy: pinPolicy,
                confirmedLeafSPKISha256: confirmedLeafSPKISha256
            )
        } catch {
            // Asking for the identity opened the connection; don't leave it open while the
            // person decides whether to trust the certificate (#257).
            await pipe.close()
            throw error
        }
        let report = await MQTTDestinationTest.run(
            destination: destination,
            pipe: pipe,
            canary: canary,
            pin: setup.pin,
            observedAt: emittedAt,
            onProgress: onProgress
        )
        try setup.recordTest(report)
        return (setup, observed, canary, report)
    }
    private static func pin(
        _ setup: inout DestinationSetup,
        observed: TLSIdentity?,
        destination: MQTTDestination,
        emittedAt: String,
        pinPolicy: PinPolicy,
        confirmedLeafSPKISha256: String?
    ) throws {
        guard destination.url.scheme?.lowercased() == "mqtts" else {
            try setup.pinWithoutTLS()
            return
        }
        guard let observed else {
            throw EgressError.transport("mqtts destination returned no TLS identity")
        }
        // #66: the test sends CONNECT with the broker credentials. Stop first unless
        // the system trusts this certificate or the person confirmed this exact one.
        guard TrustConfirmation.permits(observed, confirmedLeafSPKISha256: confirmedLeafSPKISha256) else {
            throw TrustConfirmation.required(observed)
        }
        try setup.recordPin(from: observed, at: emittedAt, policy: pinPolicy)
    }
}
