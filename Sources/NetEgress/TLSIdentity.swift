// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum AddressClass: String, Sendable, Equatable {
    case loopback
    case privateRFC1918
    case linkLocal
    case publicUnicast
    case unknown

    /// The classes a local-only connection may reach. The one place that rule lives.
    public var isLocal: Bool {
        switch self {
        case .loopback, .privateRFC1918, .linkLocal: true
        case .publicUnicast, .unknown: false
        }
    }
}

public struct TLSIdentity: Sendable, Equatable {
    /// "publicCA" when the chain passed the system trust evaluation; "untrusted" for a
    /// self-signed or private-CA certificate, which may only carry data once its
    /// fingerprint is confirmed and pinned (#66).
    public static let systemTrustedAnchor = "publicCA"
    public static let untrustedAnchor = "untrusted"

    public var isSystemTrusted: Bool { trustAnchorKind == Self.systemTrustedAnchor }

    public var leafSPKISha256: String
    public var issuerSPKISha256: String
    public var tlsVersion: String
    public var cipherSuite: String
    public var leafSubject: String
    public var leafIssuer: String
    public var notBefore: String
    public var notAfter: String
    public var resolvedAddress: String
    public var addressClass: AddressClass
    public var trustAnchorKind: String

    public init(
        leafSPKISha256: String,
        issuerSPKISha256: String,
        tlsVersion: String,
        cipherSuite: String,
        leafSubject: String,
        leafIssuer: String,
        notBefore: String,
        notAfter: String,
        resolvedAddress: String,
        addressClass: AddressClass,
        trustAnchorKind: String
    ) {
        self.leafSPKISha256 = leafSPKISha256
        self.issuerSPKISha256 = issuerSPKISha256
        self.tlsVersion = tlsVersion
        self.cipherSuite = cipherSuite
        self.leafSubject = leafSubject
        self.leafIssuer = leafIssuer
        self.notBefore = notBefore
        self.notAfter = notAfter
        self.resolvedAddress = resolvedAddress
        self.addressClass = addressClass
        self.trustAnchorKind = trustAnchorKind
    }

    public var groupedLeafFingerprint: String { Self.grouped(leafSPKISha256) }

    /// Grouped hex for VoiceOver / visual compare (R-31 part 2). One implementation, so a
    /// displayed pin and a displayed identity can never group differently.
    public static func grouped(_ spkiSha256: String) -> String {
        let compact = spkiSha256.replacingOccurrences(of: " ", with: "")
        var groups: [String] = []
        var i = compact.startIndex
        while i < compact.endIndex {
            let j = compact.index(i, offsetBy: 4, limitedBy: compact.endIndex) ?? compact.endIndex
            groups.append(String(compact[i..<j]))
            i = j
        }
        return groups.joined(separator: " ")
    }
}

public enum AddressClassifying {
    /// mDNS Home Assistant hosts are valid destinations; classification uses the resolved IP.
    public static func hostnameLooksLikeMDNS(_ host: String) -> Bool {
        host.lowercased().hasSuffix(".local") || host.lowercased().hasSuffix(".local.")
    }

    /// SEC-14 (#116), decided per range:
    /// - `0.0.0.0/8` and `::` are "this host" placeholders, not destinations: `.unknown`,
    ///   so a local-only connection refuses them.
    /// - `100.64.0.0/10` (carrier-grade NAT, and Tailscale's tailnet) stays public. It
    ///   is shared address space that can span networks; treating it as local would
    ///   let plaintext cross them. Opting a tailnet in is separate work.
    /// - `::ffff:a.b.c.d` is the IPv4 address written as IPv6, so it takes that class.
    /// - `64:ff9b::/96` (NAT64 well-known prefix) stays public: RFC 6052 forbids it for
    ///   non-global IPv4, and the translator that carries it is off-device.
    public static func classify(_ address: String) -> AddressClass {
        let fields = address.split(separator: ".", omittingEmptySubsequences: false)
        if fields.count == 4, fields.allSatisfy({ UInt8($0) != nil }) {
            return classifyIPv4(fields.map { UInt8($0)! })
        }

        var ipv6 = in6_addr()
        let parsed = address.withCString { inet_pton(AF_INET6, $0, &ipv6) }
        guard parsed == 1 else { return .unknown }
        let octets = withUnsafeBytes(of: ipv6) { Array($0) }
        if octets.allSatisfy({ $0 == 0 }) { return .unknown }
        if octets.dropLast().allSatisfy({ $0 == 0 }), octets[15] == 1 {
            return .loopback
        }
        if octets[0..<10].allSatisfy({ $0 == 0 }), octets[10] == 0xFF, octets[11] == 0xFF {
            return classifyIPv4(Array(octets[12...]))
        }
        if octets[0] & 0xFE == 0xFC { return .privateRFC1918 }
        if octets[0] == 0xFE, octets[1] & 0xC0 == 0x80 { return .linkLocal }
        return .publicUnicast
    }

    private static func classifyIPv4(_ parts: [UInt8]) -> AddressClass {
        if parts[0] == 0 { return .unknown }
        if parts[0] == 127 { return .loopback }
        if parts[0] == 10 { return .privateRFC1918 }
        if parts[0] == 192, parts[1] == 168 { return .privateRFC1918 }
        if parts[0] == 172, parts[1] >= 16, parts[1] <= 31 { return .privateRFC1918 }
        if parts[0] == 169, parts[1] == 254 { return .linkLocal }
        return .publicUnicast
    }
}
