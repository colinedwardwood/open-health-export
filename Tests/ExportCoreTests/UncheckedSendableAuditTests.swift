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
    /// Stored vars readable from outside the type: their accessors can't take the lock.
    let exposedVars: [String]
    let holdsLock: Bool
}

private let lockTypes = ["NSLock", "NSRecursiveLock", "Mutex<", "OSAllocatedUnfairLock", "DispatchQueue"]

/// Words a justification uses: it names the lock or queue, or says the state is
/// immutable or the wrapped type is thread-safe. Naming the annotation is not a reason.
private let safetyWords = ["lock", "queue", "immutable", "thread-safe"]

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

/// Lowercased words, with camelCase identifiers split (`transactionLock` gives "lock"),
/// so "clock" or "blocked" don't count as "lock".
private func words(_ text: String) -> [String] {
    var split = ""
    var previous: Character?
    for character in text {
        if character.isUppercase, previous?.isLowercase == true { split.append(" ") }
        split.append(character)
        previous = character
    }
    return split.lowercased()
        .split { !($0.isLetter || $0 == "-") }
        .map(String.init)
}

/// Code lines that adopt `@unchecked Sendable` but that the scan below can't read,
/// because the declaration doesn't fit on one line with its opening brace.
private func unreadableDeclarations() throws -> [String] {
    let rootPath = repoRoot().path + "/"
    var found: [String] = []
    for file in swiftFiles(under: "Sources") + swiftFiles(under: "Apps") {
        let lines = try String(contentsOf: file, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() where line.contains("@unchecked Sendable") {
            let code = line.trimmingCharacters(in: .whitespaces)
            if code.hasPrefix("//") { continue }
            if code.contains("{"), code.contains("class ") || code.contains("struct ") { continue }
            found.append("\(file.path.replacingOccurrences(of: rootPath, with: "")):\(index + 1)")
        }
    }
    return found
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
            // The comment block right above must say why it is safe, not merely exist.
            var comment = ""
            while above >= 0, lines[above].trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                comment = lines[above] + " " + comment
                above -= 1
            }
            let justified = !Set(words(comment)).isDisjoint(with: safetyWords)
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
                // A computed property opens a brace with no initial value before it.
                if let brace = member.firstIndex(of: "{"), !member[..<brace].contains("=") { return nil }
                return String(member[range.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "_" })
            }
            // `private(set)` still leaves the getter outside the lock. A private type's
            // vars are only reached from its own file, which may lock around them.
            let typeIsPrivate = line.contains("private ")
            let exposedVars = typeIsPrivate ? [] : members.compactMap { member -> String? in
                guard let range = member.range(of: "var ") else { return nil }
                let name = String(member[range.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "_" })
                let modifiers = member[..<range.lowerBound].split(separator: " ")
                let hidden = modifiers.contains { $0 == "private" || $0 == "fileprivate" }
                    && !modifiers.contains { $0.hasPrefix("public") || $0.hasPrefix("internal") }
                return storedVars.contains(name) && !hidden ? name : nil
            }
            let holdsLock = body.contains { line in lockTypes.contains { line.contains($0) } }
            let relative = file.path.replacingOccurrences(of: rootPath, with: "")
            found.append(UncheckedDeclaration(
                location: "\(relative):\(index + 1)",
                justified: justified,
                storedVars: storedVars,
                exposedVars: exposedVars,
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
    let unreadable = try unreadableDeclarations()
    #expect(unreadable.isEmpty, "put each on one line with its opening brace so this audit reads it: \(unreadable)")
    #expect(declarations.count > 10, "the scan found too few declarations to be working")
    #expect(declarations.contains { !$0.storedVars.isEmpty }, "the scan found no stored vars to check")
    let unexplained = declarations.filter { !$0.justified }.map(\.location)
    #expect(unexplained.isEmpty, "add a comment above each saying why it is safe (\"Unchecked Sendable: ...\"): \(unexplained)")
    let unguarded = declarations
        .filter { !$0.storedVars.isEmpty && !$0.holdsLock }
        .map { "\($0.location) \($0.storedVars)" }
    #expect(unguarded.isEmpty, "mutable state with no lock: \(unguarded)")
    let exposed = declarations
        .filter { !$0.exposedVars.isEmpty }
        .map { "\($0.location) \($0.exposedVars)" }
    #expect(exposed.isEmpty, "make these private and read them under the lock: \(exposed)")
}
#endif
