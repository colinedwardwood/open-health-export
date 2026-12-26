// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import Foundation
import MetricCatalog

public enum HADiscoveryError: Error, Equatable {
    case badExporterId
    case unknownMetric
}

/// Home Assistant MQTT device discovery. Retained config and availability only — never samples.
public enum HADiscovery {
    public static let supportURL = "https://github.com/colinedwardwood/open-health-export"

    private static let sampleKeys: Set<String> = ["qty", "uuid", "samples", "observedAt"]

    public static func sanitizeExporterId(_ raw: String) throws -> String {
        let allowed = raw.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        }
        let cleaned = String(String.UnicodeScalarView(allowed))
        guard !cleaned.isEmpty, cleaned.count <= 64 else { throw HADiscoveryError.badExporterId }
        return cleaned
    }

    public static func deviceConfigTopic(exporterId: String) throws -> String {
        try MQTTStyleTopic.homeAssistantDeviceConfig(exporterId: sanitizeExporterId(exporterId))
    }

    public static func statusTopic(exporterId: String) throws -> String {
        let id = try sanitizeExporterId(exporterId)
        return "ohe/\(id)/v1/status"
    }

    public static func statusPayload() -> Data { Data("online".utf8) }

    /// An empty retained payload clears a retained topic; on the device config topic it is
    /// Home Assistant's documented way to remove the device and its entities.
    public static func removalPayload() -> Data { Data() }

    /// `productName` is the app's display name, passed in because this target cannot read the
    /// bundle. It names the device, manufacturer and origin; entity names come from the catalogue.
    /// `unique_id` and the component keys derive only from the exporter id and wire id, so a
    /// rename never changes an existing entity's identity.
    public static func encodeDeviceConfig(
        exporterId: String,
        productName: String,
        metrics: [MetricID],
        softwareVersion: String = "0.1.0"
    ) throws -> Data {
        let id = try sanitizeExporterId(exporterId)
        let short = String(id.replacingOccurrences(of: "-", with: "").prefix(8))
        var components: [String: CanonicalJSON] = [:]
        for metric in metrics {
            guard let declaration = MetricCatalog.declaration(for: metric) else {
                throw HADiscoveryError.unknownMetric
            }
            guard declaration.hasDailyTotal else { continue }
            let (key, object) = try component(declaration: declaration, exporterId: id, shortId: short)
            components[key] = object
        }
        // Device discovery removes a component only when the config names it with just its
        // platform, so every catalogue sensor this device is not declaring gets that stub:
        // turning a type off removes its entity without remembering what was sent before.
        for declaration in MetricCatalog.all where declaration.hasDailyTotal {
            let key = componentKey(declaration)
            if components[key] == nil {
                components[key] = .object(["p": .string("sensor")])
            }
        }
        let root: CanonicalJSON = .object([
            "dev": .object([
                "identifiers": .array([.string("ohe_\(short)")]),
                "name": .string(productName),
                "manufacturer": .string(productName),
                "model": .string("iPhone"),
                "sw_version": .string(softwareVersion),
            ]),
            "o": .object([
                "name": .string(productName),
                "sw_version": .string(softwareVersion),
                "support_url": .string(supportURL),
            ]),
            "cmps": .object(components),
        ])
        return Data(try root.serialized().utf8)
    }

    /// T-35: retain is only for discovery/config and the availability status byte string,
    /// plus the empty payload that clears either of them on removal.
    public static func retainAllowed(topic: String, payload: Data) -> Bool {
        let config = MQTTStyleTopic.isHomeAssistantDeviceConfig(topic)
        let status = MQTTStyleTopic.isAvailabilityStatus(topic)
        // An empty retained payload clears one of our topics and carries no data.
        if payload.isEmpty { return config || status }
        if config { return !containsSampleKeys(payload) }
        return status && payload == statusPayload()
    }

    /// `sensor.ohe_<wireId>_daily_<statistic>`, such as `sensor.ohe_step_count_daily_sum`.
    /// One iPhone per Home Assistant: a second exporter's copies get `_2` in whatever
    /// order Home Assistant creates them, so the suffix doesn't identify a device.
    public static func defaultEntityId(_ declaration: MetricDeclaration) -> String {
        "sensor.ohe_\(declaration.wireId)_daily_\(declaration.dailyStatistic.rawValue)"
    }

    private static func component(
        declaration: MetricDeclaration,
        exporterId: String,
        shortId: String
    ) throws -> (String, CanonicalJSON) {
        let statistic = declaration.dailyStatistic.rawValue
        let granularity = MetricDeclaration.dailyGranularity
        let key = componentKey(declaration)
        let stateTopic = try HAState.topic(
            exporterId: exporterId,
            wireId: declaration.wireId,
            statistic: statistic,
            granularity: granularity
        )
        var fields: [String: CanonicalJSON] = [
            "p": .string("sensor"),
            "name": .string(declaration.homeAssistantName),
            "unique_id": .string("ohe_\(shortId)_\(declaration.wireId)_\(statistic)_\(granularity)"),
            // Home Assistant 2025.10+; see the wire-format spec's `default_entity_id` row.
            "default_entity_id": .string(defaultEntityId(declaration)),
            "state_topic": .string(stateTopic),
            "value_template": .string("{{ value_json.value }}"),
            "availability_topic": .string(try statusTopic(exporterId: exporterId)),
        ]
        if let unit = declaration.haUnit {
            fields["unit_of_measurement"] = .string(unit)
        }
        if let deviceClass = declaration.haDeviceClass {
            fields["device_class"] = .string(deviceClass)
        }
        if let stateClass = declaration.haStateClass {
            fields["state_class"] = .string(stateClass)
        }
        return (key, .object(fields))
    }

    private static func componentKey(_ declaration: MetricDeclaration) -> String {
        "\(declaration.wireId)_\(declaration.dailyStatistic.rawValue)_\(MetricDeclaration.dailyGranularity.lowercased())"
    }

    private static func containsSampleKeys(_ payload: Data) -> Bool {
        guard
            let object = try? JSONSerialization.jsonObject(with: payload),
            let root = object as? [String: Any]
        else {
            return true
        }
        return walk(root)
    }

    private static func walk(_ value: Any) -> Bool {
        if let object = value as? [String: Any] {
            if !sampleKeys.isDisjoint(with: Set(object.keys)) { return true }
            return object.values.contains { walk($0) }
        }
        if let array = value as? [Any] {
            return array.contains { walk($0) }
        }
        return false
    }
}

enum MQTTStyleTopic {
    static func homeAssistantDeviceConfig(exporterId: String) -> String {
        "homeassistant/device/\(exporterId)/config"
    }

    static func isHomeAssistantDeviceConfig(_ topic: String) -> Bool {
        let parts = topic.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return parts.count == 4 && parts[0] == "homeassistant" && parts[1] == "device" && parts[3] == "config"
            && !parts[2].isEmpty && !parts[2].contains("+") && !parts[2].contains("#")
    }

    static func isAvailabilityStatus(_ topic: String) -> Bool {
        let parts = topic.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        return parts.count == 4 && parts[0] == "ohe" && parts[2] == "v1" && parts[3] == "status"
            && !parts[1].isEmpty
    }
}
