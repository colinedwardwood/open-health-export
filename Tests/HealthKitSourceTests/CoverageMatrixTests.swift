// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

#if canImport(HealthKit)
@preconcurrency import HealthKit
import Foundation
import MetricCatalog
import Testing

private func repoRoot() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

// Reads the macOS SDK headers from the host; there is no host SDK on iOS.
#if os(macOS)
/// The pin is the header of the Xcode that .xcode-version names (#206), which CI and the
/// archive select. Another Xcode's SDK can add identifiers, so only the pinned one is checked.
@Test(.enabled(if: (try? selectXcode("--check")) != nil, "the selected Xcode is not the one .xcode-version pins"))
func hk03LiveSDKHeaderIsCoveredByTheCommittedIdentifierPin() throws {
    let sdkRoot = try sdkPath()
    let header = sdkRoot
        .appendingPathComponent("System/Library/Frameworks/HealthKit.framework/Headers/HKTypeIdentifiers.h")
    let live = Set(HealthKitCoverage.identifiers(fromHeader: try String(contentsOf: header, encoding: .utf8)))
    let data = try Data(
        contentsOf: repoRoot().appendingPathComponent("qa/healthkit-sdk-identifiers.json")
    )
    let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    let pinned = Set(object?["identifiers"] as? [String] ?? [])
    let unknown = live.subtracting(pinned)
    #expect(
        unknown.isEmpty,
        "SDK added identifiers not covered by the pin: \(unknown.sorted()); refresh the pin and exclusions"
    )
}

/// Checked under any Xcode, so bumping .xcode-version without regenerating the pin fails
/// locally, not only on CI.
@Test func hk03IdentifierPinNamesThePinnedXcode() throws {
    let data = try Data(contentsOf: repoRoot().appendingPathComponent("qa/healthkit-sdk-identifiers.json"))
    let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    let generator = object?["generatedWithXcode"] as? String ?? ""
    let pinned = try selectXcode("--pinned").trimmingCharacters(in: .whitespacesAndNewlines)
    #expect(generator.hasPrefix("Xcode \(pinned)"), "the pin names \(generator), .xcode-version pins \(pinned)")
}

/// scripts/select-xcode.sh is the only reader of .xcode-version.
private func selectXcode(_ option: String) throws -> String {
    try run("/bin/bash", [repoRoot().appendingPathComponent("scripts/select-xcode.sh").path, option])
}
#endif

@Test func hk03CatalogueQuantityTypesHaveLegalAggregationStyles() throws {
    for declaration in MetricCatalog.selectable
        where declaration.hkIdentifier.hasPrefix("HKQuantityTypeIdentifier")
    {
        let identifier = HKQuantityTypeIdentifier(rawValue: declaration.hkIdentifier)
        guard let type = HKQuantityType.quantityType(forIdentifier: identifier) else {
            Issue.record("SDK rejected catalogue identifier \(declaration.hkIdentifier)")
            continue
        }
        if declaration.cumulative {
            #expect(
                type.aggregationStyle == .cumulative,
                "\(declaration.hkIdentifier) is cumulative in the catalogue"
            )
        } else {
            #expect(
                type.aggregationStyle != .cumulative,
                "\(declaration.hkIdentifier) is discrete in the catalogue"
            )
        }
    }
}

#if os(macOS)
private func sdkPath() throws -> URL {
    let path = try run("/usr/bin/xcrun", ["--sdk", "macosx", "--show-sdk-path"])
    return URL(fileURLWithPath: path.trimmingCharacters(in: .whitespacesAndNewlines))
}

/// Standard output of a tool that has to succeed.
private func run(_ tool: String, _ arguments: [String]) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = Pipe()
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw CocoaError(.fileReadUnknown)
    }
    return String(decoding: data, as: UTF8.self)
}
#endif
#endif
