// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation
import Testing

/// #206: every macOS CI job builds with the Xcode .xcode-version pins. A job that runs on
/// a macOS image without selecting it gets the image default, which is how CI, the soak
/// build and the archive drifted onto three different SDKs.
@Test func everyMacOSWorkflowJobSelectsThePinnedXcode() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let folder = root.appendingPathComponent(".github/workflows")
    let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        .filter { $0.hasSuffix(".yml") }
    #expect(!files.isEmpty)
    var macJobs = 0
    for file in files {
        let text = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
        #expect(!text.contains("runs-on: macos-"), "\(file) runs on a macOS image without the Xcode pin; use xcode-27")
        for job in jobs(in: text) where job.body.contains("xcode-27") {
            macJobs += 1
            #expect(
                job.body.contains("uses: ./.github/actions/select-xcode"),
                "\(file) job \(job.name) runs on xcode-27 without ./.github/actions/select-xcode"
            )
        }
    }
    #expect(macJobs >= 10, "found only \(macJobs) macOS jobs; did the runner label change?")
}

/// Each job under `jobs:`, by its two-space-indented key.
private func jobs(in workflow: String) -> [(name: String, body: String)] {
    guard let start = workflow.range(of: "\njobs:\n") else { return [] }
    var result: [(name: String, body: String)] = []
    for line in workflow[start.upperBound...].split(separator: "\n", omittingEmptySubsequences: false) {
        if line.hasPrefix("  "), !line.hasPrefix("   "), line.hasSuffix(":"), !line.contains("#") {
            result.append((String(line.dropFirst(2).dropLast()), ""))
        } else if !result.isEmpty {
            result[result.count - 1].body += line + "\n"
        }
    }
    return result
}
