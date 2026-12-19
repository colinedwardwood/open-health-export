// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation

/// Names an error by where it came from, never by what it says.
public enum ErrorCode {
    /// The NSError domain and code (a Swift error's domain is its type, its code the
    /// case: cases with a payload are numbered first, in order, then the rest), then the
    /// same for its underlying error. Messages and user info can hold paths and folder
    /// names, so neither is read. `internalFault` alone left real failures undiagnosable.
    public static func describe(_ error: Error) -> String {
        var parts: [String] = []
        var next: NSError? = error as NSError
        while let current = next, parts.count < 3 {
            parts.append("\(current.domain).\(current.code)")
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return sanitized(parts.joined(separator: "<"))
    }

    /// Keeps only characters a domain and code can contain, so a stored value is never
    /// free text when it is shown again.
    public static func sanitized(_ code: String) -> String {
        String(code.filter { $0.isASCII && ($0.isLetter || $0.isNumber || "._<-".contains($0)) }.prefix(160))
    }
}
