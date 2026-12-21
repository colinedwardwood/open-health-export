// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation
import Testing

/// keepmymetrics.com (#88, #214): the pages App Store Connect links to must exist,
/// every internal link must resolve, and the only unfilled values must be the owner
/// placeholders that `scripts/deploy-site.sh` refuses to publish.
private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
private let site = repoRoot.appendingPathComponent("landing")

private func pages() throws -> [URL] {
    try FileManager.default.subpathsOfDirectory(atPath: site.path)
        .filter { $0.hasSuffix(".html") }
        .map { site.appendingPathComponent($0) }
}

private func servedFile(for path: String) -> URL {
    let trimmed = path.split(separator: "#").first.map(String.init) ?? path
    let relative = trimmed.hasSuffix("/") ? trimmed + "index.html" : trimmed
    return site.appendingPathComponent(String(relative.dropFirst()))
}

@Test func everyStoreURLIsAPageOnTheSite() throws {
    let urls = try String(contentsOf: repoRoot.appendingPathComponent("store/en/urls.txt"), encoding: .utf8)
        .split(separator: "\n")
        .filter { !$0.hasPrefix("#") }
        .compactMap { $0.split(separator: " ").last.map(String.init) }
    #expect(urls.count == 4)
    for url in urls {
        let path = try #require(URL(string: url)).path
        #expect(FileManager.default.fileExists(atPath: servedFile(for: path.hasSuffix("/") ? path : path + "/").path), "\(url)")
    }
}

@Test func everyInternalLinkOnTheSiteResolves() throws {
    let href = try Regex(#"(?:href|src)="(/[^"]*)""#)
    var checked = 0
    for page in try pages() {
        let html = try String(contentsOf: page, encoding: .utf8)
        for match in html.matches(of: href) {
            let path = String(match.output[1].substring ?? "")
            #expect(FileManager.default.fileExists(atPath: servedFile(for: path).path), "\(page.lastPathComponent): \(path)")
            checked += 1
        }
        #expect(!html.contains("<script"), "\(page.path): the site runs no scripts")
    }
    #expect(checked > 10)
}

@Test func theOnlyUnfilledValuesAreTheOwnerPlaceholders() throws {
    let known: Set<String> = [
        "{{PUBLISHER_NAME}}", "{{SUPPORT_EMAIL}}", "{{EFFECTIVE_DATE}}", "{{POSTAL_ADDRESS_OR_REMOVE}}",
    ]
    let placeholder = try Regex(#"\{\{[^}]*\}\}"#)
    let deploy = try String(contentsOf: repoRoot.appendingPathComponent("scripts/deploy-site.sh"), encoding: .utf8)
    #expect(deploy.contains(#"\{\{[A-Z_]+\}\}|idAPP_ID"#))
    for page in try pages() {
        let html = try String(contentsOf: page, encoding: .utf8)
        for match in html.matches(of: placeholder) {
            let value = String(match.output[0].substring ?? "")
            #expect(known.contains(value), "\(page.path): \(value)")
        }
    }
}
