// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation
import MQTTCodec
import SinkMQTT

public actor LoopbackMQTTBroker: MQTTBytePipe {
    private var outbox = Data()
    private var waiters: [CheckedContinuation<Data, Error>] = []
    public var lastPublishTopic: String? { published.last?.topic }
    /// Every PUBLISH in arrival order, so a test can read what a session sent.
    public private(set) var published: [LoopbackPublish] = []
    public private(set) var lastConnectFlags: UInt8?

    public init() {}

    public func send(_ data: Data) async throws {
        var rest = data
        while !rest.isEmpty {
            let packet = try MQTTCodec.decode(rest)
            rest = Data(rest.dropFirst(packet.consumed))
            switch packet.kind {
            case .connect:
                lastConnectFlags = try MQTTCodec.decodeConnectFlags(packet.body)
                enqueue(Data([0x20, 0x02, 0x00, 0x00]))
            case .publish:
                let topic = try MQTTCodec.decodePublishTopic(body: packet.body)
                let id = try MQTTCodec.decodePublishPacketID(flags: packet.flags, body: packet.body)
                let payloadStart = 2 + topic.utf8.count + (id == nil ? 0 : 2)
                published.append(LoopbackPublish(
                    topic: topic,
                    payload: Data(packet.body.dropFirst(payloadStart)),
                    retain: packet.flags & 0b0000_0001 != 0,
                    qos: (packet.flags >> 1) & 0b11
                ))
                if let id {
                    enqueue(Data([0x40, 0x02, UInt8(id >> 8), UInt8(id & 0xFF)]))
                }
            case .pingreq:
                enqueue(Data([0xD0, 0x00]))
            case .disconnect:
                break
            default:
                break
            }
        }
    }

    public func receive(max: Int) async throws -> Data {
        if !outbox.isEmpty {
            let n = min(max, outbox.count)
            let chunk = outbox.prefix(n)
            outbox.removeFirst(n)
            return Data(chunk)
        }
        return try await withCheckedThrowingContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func enqueue(_ data: Data) {
        if waiters.isEmpty {
            outbox.append(data)
        } else {
            let waiter = waiters.removeFirst()
            waiter.resume(returning: data)
        }
    }
}

public struct LoopbackPublish: Sendable, Equatable {
    public var topic: String
    public var payload: Data
    public var retain: Bool
    public var qos: UInt8
}
