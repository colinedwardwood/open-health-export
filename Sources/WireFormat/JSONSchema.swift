// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation
import CoreFoundation

public enum JSONSchemaError: Error, Equatable {
    case notObject
    case missingRequired(String)
    case typeMismatch(String)
    case constMismatch(String)
    case enumMismatch(String)
    case noOneOfMatch
    case missingKind
}

public enum FreezeClass: String, Sendable, Equatable {
    case breaking
    case additive
}

public struct FreezeChange: Sendable, Equatable {
    public var classification: FreezeClass
    public var code: String
    public var detail: String

    public init(classification: FreezeClass, code: String, detail: String) {
        self.classification = classification
        self.code = code
        self.detail = detail
    }
}

/// Subset JSON Schema validator for ohe.wire/1 (R-12 G2/G4). No third-party library.
public enum WireJSONSchema {
    public struct Compiled {
        fileprivate let root: [String: Any]
        fileprivate let byKind: [String: [String: Any]]
    }

    public static func load(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw JSONSchemaError.notObject
        }
        return object
    }

    public static func compile(_ schema: [String: Any]) -> Compiled {
        var byKind: [String: [String: Any]] = [:]
        if let oneOf = schema["oneOf"] as? [Any] {
            for entry in oneOf {
                let candidate = resolve(entry, root: schema)
                let properties = candidate["properties"] as? [String: Any]
                let kindSchema = properties?["kind"] as? [String: Any]
                if let kind = kindSchema?["const"] as? String {
                    byKind[kind] = candidate
                }
            }
        }
        return Compiled(root: schema, byKind: byKind)
    }

    public static func specVersion(of schema: [String: Any]) -> String {
        schema["x-ohe-specVersion"] as? String ?? "0.0"
    }

    public static func validate(instance: Any, schema: [String: Any]) throws {
        try validate(instance: instance, compiled: compile(schema))
    }

    public static func validate(instance: Any, compiled: Compiled) throws {
        if let object = instance as? [String: Any],
           let kind = object["kind"] as? String,
           let match = compiled.byKind[kind] {
            try validate(instance: instance, schema: match, root: compiled.root)
            return
        }
        let schema = compiled.root
        if let oneOf = schema["oneOf"] as? [Any] {
            for entry in oneOf {
                do {
                    try validate(
                        instance: instance,
                        schema: resolve(entry, root: schema),
                        root: schema
                    )
                    return
                } catch {}
            }
            throw JSONSchemaError.noOneOfMatch
        }
        try validate(instance: instance, schema: schema, root: schema)
    }

    public static func validateNDJSON(_ text: String, schema: [String: Any]) throws {
        try validateNDJSON(Data(text.utf8), schema: schema)
    }

    public static func validateNDJSON(_ data: Data, schema: [String: Any]) throws {
        let compiled = compile(schema)
        var start = data.startIndex
        while start < data.endIndex {
            var end = start
            while end < data.endIndex, data[end] != 0x0A {
                end = data.index(after: end)
            }
            var line = data[start..<end]
            if line.last == 0x0D {
                line = line.dropLast()
            }
            if !line.isEmpty {
                let instance = try JSONSerialization.jsonObject(with: Data(line))
                try validate(instance: instance, compiled: compiled)
            }
            start = end < data.endIndex ? data.index(after: end) : end
        }
    }

    /// Structural diff of `$defs` record kinds against the freeze baseline (R-12 G2).
    public static func freezeDiff(frozen: [String: Any], current: [String: Any]) -> [FreezeChange] {
        var changes: [FreezeChange] = []
        let frozenDefs = frozen["$defs"] as? [String: Any] ?? [:]
        let currentDefs = current["$defs"] as? [String: Any] ?? [:]
        for (name, frozenDef) in frozenDefs {
            guard let frozenObject = frozenDef as? [String: Any] else { continue }
            guard let currentObject = currentDefs[name] as? [String: Any] else {
                changes.append(FreezeChange(classification: .breaking, code: "B1", detail: "removed record kind \(name)"))
                continue
            }
            changes.append(contentsOf: diffObject(name: name, frozen: frozenObject, current: currentObject))
            changes.append(contentsOf: unclassified(name: name, frozen: frozenObject, current: currentObject))
        }
        for name in currentDefs.keys where frozenDefs[name] == nil {
            changes.append(FreezeChange(classification: .additive, code: "A3", detail: "added record kind \(name)"))
        }
        // The root oneOf is what a record is validated against; a kind can be dropped from it
        // while its definition stays.
        let frozenRoots = rootRefs(frozen)
        let currentRoots = rootRefs(current)
        for ref in frozenRoots.subtracting(currentRoots).sorted() {
            changes.append(FreezeChange(classification: .breaking, code: "B1", detail: "root no longer accepts \(ref)"))
        }
        for ref in currentRoots.subtracting(frozenRoots).sorted() {
            changes.append(FreezeChange(classification: .additive, code: "A3", detail: "root now accepts \(ref)"))
        }
        return changes
    }

    /// The gate on the published files. Bytes that differ with no schema change behind them
    /// (whitespace, key order) are a reformat of a frozen file, which VERSIONING.md forbids.
    public static func freezeGate(frozenData: Data, currentData: Data) throws -> String? {
        let frozen = try load(frozenData)
        let current = try load(currentData)
        if let failure = freezeGate(frozen: frozen, current: current, markedFrozen: true) { return failure }
        if frozenData != currentData, canonical(frozen) == canonical(current) {
            return "B13 published schema bytes changed with no schema change"
        }
        return nil
    }

    public static func freezeGate(
        frozen: [String: Any],
        current: [String: Any],
        markedFrozen: Bool
    ) -> String? {
        var changes = freezeDiff(frozen: frozen, current: current)
        // The rules above name the changes; this decides. Undo every change the rules allow
        // and what's left must be the frozen schema exactly, so anything they don't cover
        // (a root keyword, an overlapping alternative, a flipped marker) fails.
        if canonical(additiveResidual(frozen: frozen, current: current)) != canonical(frozen) {
            changes.append(FreezeChange(classification: .breaking, code: "B13", detail: "schema changed outside the additive rules"))
        }
        let breaking = changes.filter { $0.classification == .breaking }
        if !breaking.isEmpty {
            return breaking.map { "\($0.code) \($0.detail)" }.joined(separator: "\n")
        }
        // Anything that survived the residual check is additive, named by a rule or not
        // (a lowered minimum is normalised away without one), so any change needs the bump.
        // A changed version must be a valid MINOR bump even when nothing else changed.
        guard markedFrozen else { return nil }
        let before = specVersion(of: frozen), after = specVersion(of: current)
        var unversioned = current
        unversioned["x-ohe-specVersion"] = frozen["x-ohe-specVersion"]
        if canonical(unversioned) != canonical(frozen), !isMinorBump(from: before, to: after) {
            return "A-class change without a MINOR specVersion bump"
        }
        if after != before, !isMinorBump(from: before, to: after) {
            return "specVersion \(after) is not a MINOR bump of \(before)"
        }
        return nil
    }

    private static func diffObject(
        name: String,
        frozen: [String: Any],
        current: [String: Any]
    ) -> [FreezeChange] {
        var changes: [FreezeChange] = []
        let frozenProps = frozen["properties"] as? [String: Any] ?? [:]
        let currentProps = current["properties"] as? [String: Any] ?? [:]
        let frozenRequired = Set(frozen["required"] as? [String] ?? [])
        let currentRequired = Set(current["required"] as? [String] ?? [])
        for key in frozenProps.keys where currentProps[key] == nil {
            changes.append(FreezeChange(classification: .breaking, code: "B1", detail: "\(name).\(key) removed"))
        }
        for key in currentRequired.subtracting(frozenRequired) {
            changes.append(FreezeChange(classification: .breaking, code: "B6", detail: "\(name).\(key) became required"))
        }
        for key in frozenRequired.subtracting(currentRequired) {
            changes.append(FreezeChange(classification: .additive, code: "A6", detail: "\(name).\(key) validation loosened"))
        }
        for (key, frozenProp) in frozenProps {
            guard let frozenSchema = frozenProp as? [String: Any],
                  let currentSchema = currentProps[key] as? [String: Any]
            else { continue }
            if jsonType(frozenSchema) != jsonType(currentSchema) {
                changes.append(FreezeChange(classification: .breaking, code: "B3", detail: "\(name).\(key) type changed"))
            }
            if let frozenConst = frozenSchema["const"],
               stringify(frozenConst) != stringify(currentSchema["const"] as Any) {
                changes.append(FreezeChange(classification: .breaking, code: "B5", detail: "\(name).\(key) const changed"))
            }
            if frozenSchema["deprecated"] == nil, currentSchema["deprecated"] as? Bool == true {
                changes.append(FreezeChange(classification: .additive, code: "A7", detail: "\(name).\(key) deprecated"))
            }
            if frozenSchema["const"] == nil, currentSchema["const"] != nil {
                changes.append(FreezeChange(classification: .breaking, code: "B13", detail: "\(name).\(key) gained a const"))
            }
            let frozenEnum = Set((frozenSchema["enum"] as? [Any] ?? []).map(canonical))
            let currentEnum = Set((currentSchema["enum"] as? [Any] ?? []).map(canonical))
            if frozenSchema["enum"] == nil, currentSchema["enum"] != nil {
                changes.append(FreezeChange(classification: .breaking, code: "B13", detail: "\(name).\(key) gained an enum"))
            }
            if frozenSchema["enum"] != nil {
                if !frozenEnum.isSubset(of: currentEnum) {
                    changes.append(FreezeChange(classification: .breaking, code: "B7", detail: "\(name).\(key) lost enum member"))
                }
                let added = currentEnum.subtracting(frozenEnum)
                if !added.isEmpty {
                    let open = frozenSchema["x-ohe-open"] as? Bool ?? false
                    if open {
                        changes.append(FreezeChange(classification: .additive, code: "A2", detail: "\(name).\(key) gained open enum member"))
                    } else {
                        changes.append(FreezeChange(classification: .breaking, code: "B8", detail: "\(name).\(key) gained closed enum member"))
                    }
                }
            }
            if validationTightened(frozen: frozenSchema, current: currentSchema) {
                changes.append(FreezeChange(classification: .breaking, code: "B13", detail: "\(name).\(key) validation tightened"))
            }
            changes.append(contentsOf: diffNested(name: "\(name).\(key)", frozen: frozenSchema, current: currentSchema))
            changes.append(contentsOf: unclassified(name: "\(name).\(key)", frozen: frozenSchema, current: currentSchema))
        }
        if frozen["additionalProperties"] as? Bool != false,
           current["additionalProperties"] as? Bool == false {
            changes.append(FreezeChange(classification: .breaking, code: "B13", detail: "\(name) rejects additive fields"))
        }
        for key in currentProps.keys where frozenProps[key] == nil {
            if currentRequired.contains(key) {
                changes.append(FreezeChange(classification: .breaking, code: "B6", detail: "\(name).\(key) added as required"))
            } else {
                changes.append(FreezeChange(classification: .additive, code: "A1", detail: "\(name).\(key) added optional"))
            }
        }
        return changes
    }

    /// Every root alternative is a bare `$ref`; anything else (an inline alternative, a
    /// constraint beside a ref) is kept whole, so it shows up as an added or removed entry.
    /// `current` with every allowed additive change taken back out: new record kinds and
    /// their bare root refs, new optional fields, new members of open enums, loosened
    /// `required` and removed or widened `items`, and the specVersion bump.
    static func additiveResidual(frozen: [String: Any], current: [String: Any]) -> [String: Any] {
        var residual = current
        residual["x-ohe-specVersion"] = frozen["x-ohe-specVersion"]
        let frozenDefs = frozen["$defs"] as? [String: Any] ?? [:]
        var defs = current["$defs"] as? [String: Any] ?? [:]
        // A new record kind is additive only if its `kind` const is one no existing kind
        // uses. Otherwise records would match two oneOf alternatives, and oneOf rejects that.
        let frozenKinds = Set(frozenDefs.values.compactMap(kindConst))
        let newKinds = defs.filter { frozenDefs[$0.key] == nil }.compactMap { kindConst($0.value) }
        let additive = defs.filter { name, def in
            guard frozenDefs[name] == nil, let kind = kindConst(def) else { return false }
            return !frozenKinds.contains(kind) && newKinds.filter { $0 == kind }.count == 1
        }
        let addedRefs = Set(additive.keys.map { "#/$defs/\($0)" })
        for name in additive.keys { defs.removeValue(forKey: name) }
        for (name, frozenDef) in frozenDefs {
            if let frozenNode = frozenDef as? [String: Any], let node = defs[name] as? [String: Any] {
                defs[name] = withoutAdditions(frozen: frozenNode, current: node)
            }
        }
        if current["$defs"] != nil { residual["$defs"] = defs }
        if let entries = current["oneOf"] as? [Any] {
            // Each new kind may add one root reference; a repeat stays in and fails.
            var unclaimed = addedRefs
            residual["oneOf"] = entries.filter { entry in
                guard let object = entry as? [String: Any], object.count == 1,
                      let ref = object["$ref"] as? String else { return true }
                return unclaimed.remove(ref) == nil
            }
        }
        return residual
    }

    private static func kindConst(_ def: Any) -> String? {
        ((def as? [String: Any])?["properties"] as? [String: Any])
            .flatMap { $0["kind"] as? [String: Any] }?["const"] as? String
    }

    private static func withoutAdditions(frozen: [String: Any], current: [String: Any]) -> [String: Any] {
        var node = current
        // Loosened bounds, a dropped pattern or reopened properties validate a superset (A6).
        // A bound that is present but not a number is left in place, so the residual differs and fails.
        func restoreIfLoosened(_ key: String, _ looser: (Double, Double) -> Bool) {
            guard let before = numeric(frozen[key]) else { return }
            if current[key] == nil || numeric(current[key]).map({ looser($0, before) }) == true {
                node[key] = frozen[key]
            }
        }
        for key in ["minimum", "exclusiveMinimum", "minLength", "minItems"] { restoreIfLoosened(key, <=) }
        for key in ["maximum", "exclusiveMaximum", "maxLength", "maxItems"] { restoreIfLoosened(key, >=) }
        if frozen["pattern"] != nil, current["pattern"] == nil { node["pattern"] = frozen["pattern"] }
        if frozen["additionalProperties"] as? Bool == false,
           current["additionalProperties"] == nil || current["additionalProperties"] as? Bool == true {
            node["additionalProperties"] = frozen["additionalProperties"]
        }
        // Deprecating a field is additive (A7): it still validates the same values.
        if frozen["deprecated"] == nil, current["deprecated"] as? Bool == true {
            node.removeValue(forKey: "deprecated")
        }
        let frozenRequired = frozen["required"] as? [String]
        if let required = current["required"] as? [String], let frozenRequired,
           Set(required).isSubset(of: frozenRequired) {
            node["required"] = frozenRequired
        } else if current["required"] == nil, frozenRequired != nil {
            node["required"] = frozenRequired
        }
        if let frozenProps = frozen["properties"] as? [String: Any],
           var props = current["properties"] as? [String: Any] {
            let required = Set(current["required"] as? [String] ?? [])
            for key in props.keys where frozenProps[key] == nil && !required.contains(key) {
                props.removeValue(forKey: key)
            }
            for (key, frozenProp) in frozenProps {
                if let frozenChild = frozenProp as? [String: Any], let child = props[key] as? [String: Any] {
                    props[key] = withoutAdditions(frozen: frozenChild, current: child)
                }
            }
            node["properties"] = props
        }
        if frozen["x-ohe-open"] as? Bool == true,
           let frozenEnum = frozen["enum"] as? [Any], let values = current["enum"] as? [Any] {
            let kept = Set(frozenEnum.map(canonical))
            if kept.isSubset(of: values.map(canonical)) {
                node["enum"] = values.filter { kept.contains(canonical($0)) }
            }
        }
        if let frozenItems = frozen["items"] {
            if current["items"] == nil || current["items"] as? Bool == true {
                node["items"] = frozenItems
            } else if let frozenChild = frozenItems as? [String: Any], let child = current["items"] as? [String: Any] {
                node["items"] = withoutAdditions(frozen: frozenChild, current: child)
            }
        }
        return node
    }

    private static func rootRefs(_ schema: [String: Any]) -> Set<String> {
        let entries = schema["oneOf"] as? [Any] ?? []
        return Set(entries.map { entry in
            if let object = entry as? [String: Any], object.count == 1, let ref = object["$ref"] as? String {
                return ref
            }
            return canonical(entry)
        })
    }

    /// Keywords the rules above classify, plus annotations that never change what validates.
    private static let classifiedKeywords: Set<String> = [
        "type", "properties", "required", "enum", "const", "items", "additionalProperties",
        "x-ohe-open", "minimum", "exclusiveMinimum", "minLength", "minItems", "maximum",
        "exclusiveMaximum", "maxLength", "maxItems", "pattern", "title", "description", "$comment",
        "deprecated",
    ]

    /// Any other keyword that changes is treated as breaking: the gate fails closed on what
    /// it doesn't understand rather than letting it through.
    private static func unclassified(name: String, frozen: [String: Any], current: [String: Any]) -> [FreezeChange] {
        let keywords = Set(frozen.keys).union(current.keys).subtracting(classifiedKeywords)
        return keywords.sorted().compactMap { keyword in
            let before = frozen[keyword].map(canonical)
            let after = current[keyword].map(canonical)
            guard before != after else { return nil }
            return FreezeChange(classification: .breaking, code: "B13", detail: "\(name) \(keyword) changed")
        }
    }

    private static func canonical(_ value: Any) -> String {
        if let data = try? JSONSerialization.data(
            withJSONObject: [value], options: [.sortedKeys, .fragmentsAllowed]
        ) {
            return String(decoding: data, as: UTF8.self)
        }
        return stringify(value)
    }

    /// Nested objects (`header.producer`) and array items are part of the contract too, so
    /// the same rules apply at every depth.
    private static func diffNested(
        name: String,
        frozen: [String: Any],
        current: [String: Any]
    ) -> [FreezeChange] {
        var changes: [FreezeChange] = []
        if frozen["properties"] != nil {
            changes.append(contentsOf: diffObject(name: name, frozen: frozen, current: current))
        } else if current["properties"] != nil || current["required"] != nil
            || current["additionalProperties"] as? Bool == false
        {
            // A free-form object (`footer.counts`) gaining a shape rejects values it accepted.
            changes.append(FreezeChange(classification: .breaking, code: "B13", detail: "\(name) object validation tightened"))
        }
        if let flag = current["items"] as? Bool, frozen["items"] != nil {
            // `items: false` rejects every non-empty array; `items: true` accepts anything.
            return changes + [flag
                ? FreezeChange(classification: .additive, code: "A6", detail: "\(name) items validation loosened")
                : FreezeChange(classification: .breaking, code: "B13", detail: "\(name) items validation tightened")]
        }
        if frozen["items"] == nil, current["items"] != nil {
            changes.append(FreezeChange(classification: .breaking, code: "B13", detail: "\(name) items validation tightened"))
        }
        if let frozenItems = frozen["items"] as? [String: Any] {
            guard let currentItems = current["items"] as? [String: Any] else {
                return changes + [FreezeChange(classification: .additive, code: "A6", detail: "\(name) items validation loosened")]
            }
            // An item schema is compared as a one-property object, so every per-field rule
            // (type, const, enum, tightening, nesting) applies to it unchanged.
            changes.append(contentsOf: diffObject(
                name: name,
                frozen: ["properties": ["[]": frozenItems]],
                current: ["properties": ["[]": currentItems]]
            ))
        }
        return changes
    }

    private static func validationTightened(
        frozen: [String: Any],
        current: [String: Any]
    ) -> Bool {
        for key in ["minimum", "exclusiveMinimum", "minLength", "minItems"] {
            let before = numeric(frozen[key])
            let after = numeric(current[key])
            if before == nil, after != nil { return true }
            if let before, let after, after > before { return true }
        }
        for key in ["maximum", "exclusiveMaximum", "maxLength", "maxItems"] {
            let before = numeric(frozen[key])
            let after = numeric(current[key])
            if before != nil, after != nil, after! < before! { return true }
            if before == nil, after != nil { return true }
        }
        if frozen["pattern"] == nil, current["pattern"] != nil { return true }
        if let before = frozen["pattern"] as? String,
           let after = current["pattern"] as? String,
           before != after {
            return true
        }
        return false
    }

    private static func numeric(_ value: Any?) -> Double? {
        // JSON booleans bridge to NSNumber; a bound of `false` is not the number 0.
        if let value, type(of: value) == Bool.self { return nil }
        if let number = value as? NSNumber, String(cString: number.objCType) == "c" { return nil }
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        return nil
    }

    private static func jsonType(_ schema: [String: Any]) -> String {
        if let type = schema["type"] as? String { return type }
        if schema["const"] != nil { return "const" }
        if schema["enum"] != nil { return "enum" }
        return "unknown"
    }

    /// Same major, higher minor: `ohe.wire/1` moves 1.0 → 1.1, never to 2.x.
    private static func isMinorBump(from frozen: String, to current: String) -> Bool {
        // Exactly MAJOR.MINOR, both plain non-negative integers.
        func parts(_ version: String) -> [Int]? {
            let fields = version.split(separator: ".", omittingEmptySubsequences: false)
            guard fields.count == 2, fields.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) })
            else { return nil }
            let numbers = fields.compactMap { Int($0) }
            return numbers.count == 2 ? numbers : nil
        }
        guard let before = parts(frozen), let after = parts(current) else { return false }
        return after[0] == before[0] && after[1] > before[1]
    }


    private static func resolve(_ entry: Any, root: [String: Any]) -> [String: Any] {
        guard let object = entry as? [String: Any] else { return [:] }
        if let ref = object["$ref"] as? String, ref.hasPrefix("#/$defs/") {
            let name = String(ref.dropFirst("#/$defs/".count))
            return (root["$defs"] as? [String: Any])?[name] as? [String: Any] ?? object
        }
        return object
    }

    private static func validate(instance: Any, schema: [String: Any], root: [String: Any]) throws {
        let schema = resolve(schema, root: root)
        if let expected = schema["type"] as? String {
            try checkType(instance, expected: expected, field: schema["const"] as? String ?? "value")
        }
        if let constant = schema["const"] {
            if stringify(instance) != stringify(constant) {
                throw JSONSchemaError.constMismatch(stringify(constant))
            }
        }
        if let values = schema["enum"] as? [Any] {
            let ok = values.contains { stringify($0) == stringify(instance) }
            if !ok { throw JSONSchemaError.enumMismatch("enum") }
        }
        guard schema["type"] as? String == "object" || schema["properties"] != nil else { return }
        guard let object = instance as? [String: Any] else {
            throw JSONSchemaError.notObject
        }
        for key in schema["required"] as? [String] ?? [] {
            if object[key] == nil { throw JSONSchemaError.missingRequired(key) }
        }
        let properties = schema["properties"] as? [String: Any] ?? [:]
        for (key, value) in object {
            if let child = properties[key] as? [String: Any] {
                try validate(instance: value, schema: child, root: root)
            }
        }
    }

    private static func checkType(_ instance: Any, expected: String, field: String) throws {
        switch expected {
        case "object":
            guard instance is [String: Any] else { throw JSONSchemaError.typeMismatch(field) }
        case "array":
            guard instance is [Any] else { throw JSONSchemaError.typeMismatch(field) }
        case "string":
            guard instance is String else { throw JSONSchemaError.typeMismatch(field) }
        case "boolean":
            guard instance is Bool else { throw JSONSchemaError.typeMismatch(field) }
        case "integer":
            guard isInteger(instance) else { throw JSONSchemaError.typeMismatch(field) }
        case "number":
            guard isNumber(instance) else { throw JSONSchemaError.typeMismatch(field) }
        default:
            break
        }
    }

    private static func isInteger(_ instance: Any) -> Bool {
        if isBoolean(instance) { return false }
        if instance is Int || instance is Int64 { return true }
        if let number = instance as? NSNumber {
            return number.doubleValue == floor(number.doubleValue)
        }
        return false
    }

    private static func isNumber(_ instance: Any) -> Bool {
        if isBoolean(instance) { return false }
        return instance is Int || instance is Int64 || instance is Double || instance is NSNumber
    }

    private static func isBoolean(_ instance: Any) -> Bool {
        guard let number = instance as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func stringify(_ value: Any) -> String {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        if let flag = value as? Bool { return flag ? "true" : "false" }
        return "\(value)"
    }
}
