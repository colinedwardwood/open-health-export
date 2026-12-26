// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import EnginePorts
import FileWriteKit
import Foundation
import Synchronization
import WireFormat

public enum LocalFileSinkError: Error, Equatable {
    case idempotencyConflict
}

public struct LocalFileSink: DestinationSink, Sendable {
    public var directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func send(fileHandle: String, idempotencyKey: BatchID) async throws -> DeliveryReceipt {
        let source = URL(fileURLWithPath: fileHandle)
        let destination = directory.appendingPathComponent(
            NativeWire.outputFileName(
                batchID: idempotencyKey,
                demo: try NativeWire.payloadIsDemo(at: source)
            )
        )
        if FileManager.default.fileExists(atPath: destination.path) {
            guard try FileWriteKit.contentsEqual(destination, source) else {
                throw LocalFileSinkError.idempotencyConflict
            }
        } else {
            try FileWriteKit.copyAtomically(from: source, to: destination)
        }
        var sidecarsWritten = true
        var csvWritten = true
        do {
            // #303: 1.0 has no screen that asks for the HAE loss acknowledgement.
            try NativeSidecars.write(fromNDJSONAt: destination, beside: destination, haeLoss: nil)
        } catch let failure as NativeSidecars.WriteFailure {
            sidecarsWritten = false
            csvWritten = failure.csvWritten
        } catch {
            sidecarsWritten = false
            csvWritten = false
        }
        _ = try? LegacyHAESweep.remove(
            batchNamed: destination.deletingPathExtension().lastPathComponent,
            in: directory
        )
        Self.removeLegacyHAESidecarsOnce(in: directory)
        return DeliveryReceipt(
            batchID: idempotencyKey,
            accepted: try NativeWire.countRecords(at: destination),
            statusOnly: false,
            sidecarsWritten: sidecarsWritten,
            csvWritten: csvWritten
        )
    }

    /// Folders already swept for earlier builds' HAE files in this process.
    private static let sweptFolders = Mutex<Set<String>>([])

    /// #303: settled batches are never sent again, so the per-send cleanup above never
    /// reaches their HAE files. Sweep each folder once per launch, on its first
    /// send. A failed sweep is retried on the next send.
    ///
    /// Trade-off: an old HAE file that appears after a successful sweep (a provider
    /// downloading it late, or the folder replaced at the same path) waits for the next
    /// launch's sweep. Re-sweeping on every send would read the whole folder each time.
    private static func removeLegacyHAESidecarsOnce(in directory: URL) {
        let key = directory.standardizedFileURL.path
        guard sweptFolders.withLock({ $0.insert(key).inserted }) else { return }
        do {
            try LegacyHAESweep.run(in: directory)
        } catch {
            _ = sweptFolders.withLock { $0.remove(key) }
        }
    }
}
