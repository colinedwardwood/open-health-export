// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation
import Testing

/// #207: nothing in the 1.0 iPhone bundle (app, widget, shared code) fetches the advisory feed, so no automatic request goes
/// to a project-operated host. This guards the source: the feed's modules stay linked
/// for 1.0.1, and the no-request behaviour itself is checked on a device by manual step
/// M10 (`qa/test-overrides.md`). Delete this test when the feed returns in 1.0.1 (#67).
@Test func theIPhoneAppNeverReachesTheAdvisoryFeed() throws {
    let app = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Apps")
    let files = try #require(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
    var offenders: [String] = []
    for case let file as URL in files where file.pathExtension == "swift" {
        let source = try String(contentsOf: file, encoding: .utf8)
        for symbol in ["AdvisoryService", "AdvisoryClient", "AdvisoryPinnedKeys"] where source.contains(symbol) {
            offenders.append("\(file.lastPathComponent): \(symbol)")
        }
    }
    #expect(offenders.isEmpty, "\(offenders)")
}
