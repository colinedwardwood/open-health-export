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
    /// A fresh `<container>/OpenHealthExporter` folder; remove its parent when done.
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ohe-container-\(UUID().uuidString)")
            .appendingPathComponent("OpenHealthExporter", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func remove(_ folders: URL...) {
        for folder in folders { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
    }

    private func store(in folder: URL) throws -> SQLiteStateStore {
        try SQLiteStateStore(path: folder.appendingPathComponent("state.sqlite").path)
    }

    private func payload(in folder: URL) -> String {
        folder.appendingPathComponent("scratch/batch.ndjson").path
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
        let old = try folder()
        let moved = try folder()
        defer { remove(old, moved) }
        try await store(in: old).transact { try $0.enqueuePending(batch(payload(in: old))) }
        try FileManager.default.removeItem(at: moved)
        try FileManager.default.moveItem(at: old, to: moved)

        let found = try await store(in: moved).transact { try $0.pendingBatches() }
        #expect(found.map(\.payloadURL) == [payload(in: moved)])
    }

    @Test func aRunsSavedPayloadIsFoundAfterTheContainerMoves() async throws {
        let old = try folder()
        let moved = try folder()
        defer { remove(old, moved) }
        let saved = old.appendingPathComponent("scratch/history-payloads/run.ndjson").path
        try await store(in: old).transact {
            try $0.appendJournal(RunEvent(
                runID: RunID(rawValue: "r1"), outcomeKind: "success", detail: "",
                facts: RunHistoryFacts(payloadPath: saved)
            ))
        }
        try FileManager.default.removeItem(at: moved)
        try FileManager.default.moveItem(at: old, to: moved)

        let events = try await store(in: moved).transact { try $0.unprojectedJournal(limit: 10) }
        #expect(events.map(\.facts.payloadPath) == [moved.appendingPathComponent("scratch/history-payloads/run.ndjson").path])
    }

    private func touch(_ path: String) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: url)
    }

    @Test func aPathWrittenAbsoluteBeforeTheMoveIsReRooted() async throws {
        let current = try folder()
        defer { remove(current) }
        // What an earlier build stored: the old container's absolute path, now gone.
        let earlier = "/var/mobile/Containers/Data/Application/OLD/Library/Application Support/OpenHealthExporter/scratch/batch.ndjson"
        try touch(payload(in: current))
        let store = try store(in: current)
        try await store.transact { try $0.enqueuePending(batch(earlier)) }
        let found = try await store.transact { try $0.pendingBatches() }
        #expect(found.map(\.payloadURL) == [payload(in: current)])
    }

    @Test func aPayloadOutsideTheStoreFolderKeepsItsPath() async throws {
        let current = try folder()
        defer { remove(current) }
        let elsewhere = "/tmp/elsewhere/batch.ndjson"
        let store = try store(in: current)
        try await store.transact { try $0.enqueuePending(batch(elsewhere)) }
        let found = try await store.transact { try $0.pendingBatches() }
        #expect(found.map(\.payloadURL) == [elsewhere])
    }

    @Test func anOutsidePayloadSharingTheFolderNameIsNotRedirected() async throws {
        let current = try folder()
        let other = try folder()
        defer { remove(current, other) }
        let outside = payload(in: other)
        try touch(outside)
        try touch(payload(in: current))
        let store = try store(in: current)
        try await store.transact { try $0.enqueuePending(batch(outside)) }
        let found = try await store.transact { try $0.pendingBatches() }
        #expect(found.map(\.payloadURL) == [outside])
    }

    @Test func aRelativePathACallerStoredIsKept() async throws {
        let current = try folder()
        defer { remove(current) }
        let store = try store(in: current)
        try await store.transact { try $0.enqueuePending(batch("one.ndjson")) }
        let found = try await store.transact { try $0.pendingBatches() }
        #expect(found.map(\.payloadURL) == ["one.ndjson"])
    }
}
