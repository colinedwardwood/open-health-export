// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation
import Testing

private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

private func iPhoneInfoPlist() throws -> [String: Any] {
    let data = try Data(contentsOf: repoRoot.appendingPathComponent("Apps/Exporter-iOS/Info.plist"))
    return try #require(
        try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    )
}

/// #203: iOS shows purpose strings verbatim in permission prompts, so each must describe
/// what the 1.0 iPhone app does. It has no Mac companion and never uses the camera.
@Test func shippedPurposeStringsDescribeOnlyWhatTheIPhoneAppDoes() throws {
    let plist = try iPhoneInfoPlist()
    let purposes = plist.filter { $0.key.hasSuffix("UsageDescription") }
    #expect(!purposes.isEmpty)
    for (key, value) in purposes {
        let text = try #require(value as? String, "\(key) is not a string")
        #expect(!text.localizedCaseInsensitiveContains("companion"), "\(key) mentions a companion")
        #expect(text.range(of: #"\bMac\b"#, options: .regularExpression) == nil, "\(key) mentions a Mac")
    }
    #expect(plist["NSCameraUsageDescription"] == nil)
    let localNetwork = try #require(plist["NSLocalNetworkUsageDescription"] as? String)
    #expect(localNetwork.contains("MQTT") && localNetwork.contains("Home Assistant"))
}

/// #301, HK-06: 1.0 never writes to Health and has no Mac companion, so it declares
/// neither; App Review asks about each key. Nothing adds a companion either:
/// `DestinationKind.addable` leaves it out (DestinationSetupTests).
@Test func theIPhoneAppDeclaresNothingForFeatures1Point0DoesNotShip() throws {
    let plist = try iPhoneInfoPlist()
    #expect(plist["NSHealthUpdateUsageDescription"] == nil)
    #expect(plist["NSBonjourServices"] == nil)
}

@Test func theIPhoneAppLinksNoCameraFrameworks() throws {
    let project = try String(contentsOf: repoRoot.appendingPathComponent("project.yml"), encoding: .utf8)
    #expect(!project.contains("VisionKit.framework"))
    #expect(!project.contains("AVFoundation.framework"))
}
