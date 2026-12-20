// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Dispatch

/// Runs blocking work (DNS lookups, socket calls) on a Dispatch thread, never on a Swift
/// concurrency thread: the cooperative pool has about one thread per core, so a lookup that
/// blocks one stalls unrelated async work for as long as it takes (#262).
enum OffPool {
    static func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
