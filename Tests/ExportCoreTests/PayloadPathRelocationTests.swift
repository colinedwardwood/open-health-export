// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import EnginePorts
import Foundation
import StorageSQLite
import Testing

/// #211: iOS moves the app container on reinstall and on some updates. A pending batch
/// must still find its payload in the new container, or every run fails on it.
@Suite struct PayloadPathRelocationTests {
    private func container() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ohe-container-\(UUID().uuidString)")
            .appendingPathComponent("OpenHealthExporter", isDirectory: true)
    }

    private func batch(_ path: String) -> PendingBatch {
        PendingBatch(
            id: BatchID(rawValue: "00000000-0000-4000-8000-000000000001"),
            payloadURL: path,
            expectedRecords: 1,
            byteCount: 10
        )
    }

    @Test func aPendingPayloadIsFoundAfterTheContainerMoves() async throws {
        let old = container()
        let moved = container()
        defer {
            try? FileManager.default.removeItem(at: old.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: moved.deletingLastPathComponent())
        }
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        let payload = old.appendingPathComponent("scratch/batch.ndjson").path
        do {
            let store = try SQLiteStateStore(path: old.appendingPathComponent("state.sqlite").path)
            try await store.transact { try $0.enqueuePending(batch(payload)) }
        }
        try FileManager.default.createDirectory(
            at: moved.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try FileManager.default.moveItem(at: old, to: moved)

        let store = try SQLiteStateStore(path: moved.appendingPathComponent("state.sqlite").path)
        let found = try await store.transact { try $0.pendingBatches() }
        #expect(found.map(\.payloadURL) == [moved.appendingPathComponent("scratch/batch.ndjson").path])
    }

    @Test func aPathWrittenAbsoluteBeforeTheMoveIsReRooted() async throws {
        let current = container()
        defer { try? FileManager.default.removeItem(at: current.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
        let store = try SQLiteStateStore(path: current.appendingPathComponent("state.sqlite").path)
        // What an earlier build stored: the old container's absolute path.
        let earlier = "/var/mobile/Containers/Data/Application/OLD/Library/Application Support/OpenHealthExporter/scratch/batch.ndjson"
        try await store.transact { try $0.enqueuePending(batch(earlier)) }
        let found = try await store.transact { try $0.pendingBatches() }
        #expect(found.map(\.payloadURL) == [current.appendingPathComponent("scratch/batch.ndjson").path])
    }

    @Test func aPayloadOutsideTheStoreFolderKeepsItsPath() async throws {
        let current = container()
        defer { try? FileManager.default.removeItem(at: current.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
        let store = try SQLiteStateStore(path: current.appendingPathComponent("state.sqlite").path)
        let elsewhere = "/tmp/elsewhere/batch.ndjson"
        try await store.transact { try $0.enqueuePending(batch(elsewhere)) }
        #expect(try await store.transact { try $0.pendingBatches() }.map(\.payloadURL) == [elsewhere])
    }
}
