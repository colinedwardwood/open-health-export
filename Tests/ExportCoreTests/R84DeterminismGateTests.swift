// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation
import Testing
import WireFormat

private enum R84DeterminismFixture {
    static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    static func data(_ relative: String) throws -> Data {
        try Data(contentsOf: root.appendingPathComponent(relative))
    }

    static func text(_ relative: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }
}

// Runs the gate script through Process, which iOS does not have (#38).
#if os(macOS) || os(Linux)
@Test func r84ScriptSelfTestAcceptsCommittedUTCDigests() throws {
    let script = R84DeterminismFixture.root.appendingPathComponent(
        "scripts/check-r84-determinism.sh"
    )
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.arguments = [script.path, "--self-test"]
    process.currentDirectoryURL = R84DeterminismFixture.root
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    try process.run()
    process.waitUntilExit()
    let err = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    let out = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    #expect(process.terminationStatus == 0, "self-test failed: \(err)\(out)")
    #expect(out.contains("r84-determinism self-test: ok"))
}
#endif

@Test func p8R84G1UtcFixtureIsByteStableAcrossOneHundredEncodes() throws {
    let input = try R84DeterminismFixture.data(
        "spec/v1.0.0/fixtures/g1/logical-input.json"
    )
    let expected = try R84DeterminismFixture.data(
        "spec/v1.0.0/fixtures/g1/expected.ndjson"
    )
    var first: Data?
    for run in 1 ... 100 {
        let artifacts = try FrozenEncoder.artifacts(fromLogicalInput: input)
        #expect(artifacts.ndjson == expected, "G1 encode \(run) drifted from committed bytes")
        if let first {
            #expect(artifacts.ndjson == first, "G1 encode \(run) drifted from run 1")
        } else {
            first = artifacts.ndjson
        }
    }
}

@Test func r84GateDoesNotClaimUnavailableDarwinX86() throws {
    let script = try R84DeterminismFixture.text("scripts/check-r84-determinism.sh")
    let workflow = try R84DeterminismFixture.text(".github/workflows/r84-determinism.yml")
    #expect(script.contains("OHE_DETERMINISM_RUNS"))
    #expect(script.contains("does not claim Darwin x86_64"))
    #expect(workflow.contains("ubuntu-24.04"))
    #expect(workflow.contains("ubuntu-24.04-arm"))
    #expect(workflow.contains("xcode-27"))
    // Pinned to a full commit SHA; Dependabot moves the pin, so the test doesn't name one.
    #expect(workflow.range(of: #"actions/checkout@[0-9a-f]{40}( |$)"#, options: .regularExpression) != nil)
    #expect(workflow.contains("./.github/actions/setup-swift"))
    #expect(workflow.contains("contents: read"))
    #expect(!workflow.contains("macos-13"))
    #expect(!workflow.contains("pull_request_target"))
    #expect(!workflow.contains("self-hosted"))
    #expect(!workflow.contains("nightly-volume"))
}

@Test func r84CommittedDigestsCoverUTCFixtures() throws {
    let spec = try JSONSerialization.jsonObject(
        with: R84DeterminismFixture.data("spec/v1.0.0/README.md")
    ) as? [String: Any]
    let fixtures = spec?["fixtures"] as? [String: Any]
    let t0 = fixtures?["tier0.ndjson"] as? [String: Any]
    let g1 = fixtures?["g1"] as? [String: Any]
    #expect(t0?["sha256"] as? String == ContentSHA256.hex(
        try R84DeterminismFixture.data("spec/v1.0.0/fixtures/tier0.ndjson")
    ))
    #expect(g1?["sha256"] as? String == ContentSHA256.hex(
        try R84DeterminismFixture.data("spec/v1.0.0/fixtures/g1/expected.ndjson")
    ))
    let input = try JSONSerialization.jsonObject(
        with: R84DeterminismFixture.data("spec/v1.0.0/fixtures/g1/logical-input.json")
    ) as? [String: Any]
    let samples = try #require(input?["samples"] as? [[String: Any]])
    for sample in samples {
        #expect((sample["tzOffsetMinutes"] as? NSNumber)?.intValue == 0)
    }
}

@Test func linuxCoreReproducesTheCommittedT0Digest() throws {
    let spec = try JSONSerialization.jsonObject(
        with: R84DeterminismFixture.data("spec/v1.0.0/README.md")
    ) as? [String: Any]
    let digest = try #require(
        ((spec?["fixtures"] as? [String: Any])?["tier0.ndjson"] as? [String: Any])?["sha256"] as? String
    )
    let workflow = try R84DeterminismFixture.text(".github/workflows/linux-core.yml")
    #expect(workflow.contains("swift run corpusgen --seed 1 --count 200"))
    #expect(workflow.contains("cmp spec/v1.0.0/fixtures/tier0.ndjson /tmp/tier0.ndjson"))
    #expect(workflow.contains("\(digest)  /tmp/tier0.ndjson"))
    #expect(digest == ContentSHA256.hex(
        try R84DeterminismFixture.data("spec/v1.0.0/fixtures/tier0.ndjson")
    ))
}
