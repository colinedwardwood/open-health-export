// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import CoreDomain
import EnginePorts
import FileWriteKit
import Foundation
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
            try NativeSidecars.write(fromNDJSONAt: destination, beside: destination)
        } catch let failure as NativeSidecars.WriteFailure {
            sidecarsWritten = false
            csvWritten = failure.csvWritten
        } catch {
            sidecarsWritten = false
            csvWritten = false
        }
        return DeliveryReceipt(
            batchID: idempotencyKey,
            accepted: try NativeWire.countRecords(at: destination),
            statusOnly: false,
            sidecarsWritten: sidecarsWritten,
            csvWritten: csvWritten
        )
    }
}
