// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import DestinationTrust
import NetEgress
import Testing
import WireFormat

private func pin(leaf: String) -> PinRecord {
    PinRecord(leafSPKISha256: leaf, issuerSPKISha256: "", firstSeen: "2026-01-01T00:00:00Z", policy: .leaf)
}

private func evaluate(_ observed: TLSIdentity?, _ stored: PinRecord?) -> PinOutcome {
    PinGate.evaluate(observed: observed, stored: stored, policy: .leaf, observedAt: "2026-02-01T00:00:00Z")
}

/// SEC-5 (#114): an empty digest is a missing key. Two empty strings are equal, so
/// comparing them would have passed a chain that carried no key at all.
@Test func anEmptySPKIIsAMismatchNeverAMatch() {
    #expect(evaluate(sampleIdentity(leaf: ""), pin(leaf: "")) == .mismatch)
    #expect(evaluate(sampleIdentity(leaf: "aa11"), pin(leaf: "")) == .mismatch)
    #expect(evaluate(sampleIdentity(leaf: ""), pin(leaf: "aa11")) == .mismatch)
    #expect(evaluate(sampleIdentity(leaf: ""), nil) == .mismatch, "an empty key is never pinned on first use")
    #expect(throws: PinError.mismatch) {
        try PinGate.requireMatch(observed: sampleIdentity(leaf: ""), stored: pin(leaf: ""))
    }
}

/// Only the leaf key decides: a matching issuer does not rescue a different leaf.
@Test func theLeafKeyAloneDecidesTheMatch() {
    #expect(evaluate(sampleIdentity(leaf: "aa11", issuer: "cc33"), pin(leaf: "aa11")) == .matched)
    #expect(evaluate(sampleIdentity(leaf: "bb22", issuer: "cc33"), pin(leaf: "aa11")) == .mismatch)
    #expect(evaluate(nil, pin(leaf: "aa11")) == .noTLS)
    guard case .firstUse(let recorded) = evaluate(sampleIdentity(leaf: "aa11"), nil) else {
        Issue.record("a first connection should record a pin")
        return
    }
    #expect(recorded.leafSPKISha256 == "aa11")
    #expect(recorded.policy == .leaf)
}

@Test func setupRefusesToPinACertificateWithNoKey() throws {
    var setup = DestinationSetup()
    try setup.recordPreview(try NativeWire.encodeCanary(
        code: "ABCD-EF01",
        batchID: BatchID(rawValue: "0192f3c1-0000-0000-0000-000000000002"),
        envelope: testEnvelope()
    ))
    try setup.markCanarySent(code: "ABCD-EF01")
    try setup.confirmCanary("ABCD-EF01")
    #expect(throws: PinError.mismatch) {
        try setup.recordPin(from: sampleIdentity(leaf: ""), at: "2026-02-01T00:00:00Z", policy: .leaf)
    }
    #expect(setup.pin == nil)
}
