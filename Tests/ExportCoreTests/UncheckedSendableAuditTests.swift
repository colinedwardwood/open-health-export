// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation
import Testing

/// #118: `@unchecked Sendable` turns off the compiler's data-race check, so each use has
/// to say why it is safe, and a type that keeps mutable state must keep a lock for it.

private struct UncheckedDeclaration {
    let location: String
    let justified: Bool
    let storedVars: [String]
    let holdsLock: Bool
}

private let lockTypes = ["NSLock", "NSRecursiveLock", "Mutex<", "OSAllocatedUnfairLock", "DispatchQueue"]

private func repoRoot() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

private func swiftFiles(under folder: String) -> [URL] {
    let root = repoRoot().appendingPathComponent(folder)
    let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
    return (walker?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "swift" }
}

private func indentation(_ line: Substring) -> Int {
    line.prefix { $0 == " " }.count
}

/// Every declaration that adopts `@unchecked Sendable`, with what its body holds.
private func uncheckedDeclarations() throws -> [UncheckedDeclaration] {
    let rootPath = repoRoot().path + "/"
    var found: [UncheckedDeclaration] = []
    for file in swiftFiles(under: "Sources") + swiftFiles(under: "Apps") {
        let lines = try String(contentsOf: file, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated()
        where line.contains("@unchecked Sendable") && line.contains("{")
            && (line.contains("class ") || line.contains("struct ")) {
            var above = index - 1
            while above >= 0, lines[above].trimmingCharacters(in: .whitespaces).hasPrefix("@") {
                above -= 1
            }
            let justified = above >= 0
                && lines[above].trimmingCharacters(in: .whitespaces).hasPrefix("//")
            // The body ends at the first closing brace back at the declaration's indent.
            let indent = indentation(line)
            var end = index + 1
            while end < lines.count,
                  !(indentation(lines[end]) == indent && lines[end].dropFirst(indent).hasPrefix("}")) {
                end += 1
            }
            let body = lines[(index + 1)..<end]
            let members = body.filter { indentation($0) == indent + 4 }.map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            let storedVars = members.compactMap { member -> String? in
                guard !member.contains("static "), let range = member.range(of: "var ") else { return nil }
                let modifiers = member[..<range.lowerBound].split(separator: " ")
                guard modifiers.allSatisfy({ $0.hasPrefix("private") || $0.hasPrefix("public")
                    || $0.hasPrefix("internal") || $0.hasPrefix("fileprivate") || $0 == "weak" })
                else { return nil }
                // A computed property opens a brace and has no initial value.
                if member.hasSuffix("{"), !member.contains("=") { return nil }
                return String(member[range.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "_" })
            }
            let holdsLock = body.contains { line in lockTypes.contains { line.contains($0) } }
            let relative = file.path.replacingOccurrences(of: rootPath, with: "")
            found.append(UncheckedDeclaration(
                location: "\(relative):\(index + 1)",
                justified: justified,
                storedVars: storedVars,
                holdsLock: holdsLock
            ))
        }
    }
    return found
}

// The scan reads the repository's sources, which an iOS simulator test bundle can't
// see; the macOS and Linux runs cover it.
#if os(macOS) || os(Linux)
@Test func everyUncheckedSendableSaysWhyAndLocksItsMutableState() throws {
    let declarations = try uncheckedDeclarations()
    #expect(declarations.count > 10, "the scan found too few declarations to be working")
    #expect(declarations.contains { !$0.storedVars.isEmpty }, "the scan found no stored vars to check")
    let unexplained = declarations.filter { !$0.justified }.map(\.location)
    #expect(unexplained.isEmpty, "add a comment above each saying why it is safe: \(unexplained)")
    let unguarded = declarations
        .filter { !$0.storedVars.isEmpty && !$0.holdsLock }
        .map { "\($0.location) \($0.storedVars)" }
    #expect(unguarded.isEmpty, "mutable state with no lock: \(unguarded)")
}
#endif
