// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation
import Testing

private func iPhoneInfoPlist() throws -> [String: Any] {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let data = try Data(contentsOf: root.appendingPathComponent("Apps/Exporter-iOS/Info.plist"))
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

@Test func theIPhoneAppLinksNoCameraFrameworks() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let project = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
    #expect(!project.contains("VisionKit.framework"))
    #expect(!project.contains("AVFoundation.framework"))
}
