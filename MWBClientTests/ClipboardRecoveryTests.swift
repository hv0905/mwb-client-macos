import Foundation
import Network
import XCTest
@testable import MWBClient

actor RecoveryGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private actor PeerConnections {
    private var connections: [NWConnection] = []
    func add(_ connection: NWConnection) -> Int {
        connections.append(connection)
        return connections.count
    }
    func close() { for connection in connections { connection.cancel() } }
}

final class ClipboardRecoveryTests: XCTestCase {
    private let key = "loopback-test-key-0123456789"

    private func peer(
        _ handler: @escaping @Sendable (NWConnection, Int) async throws -> Void
    ) async throws -> (NWListener, UInt16) {
        let listener = try NWListener(using: .tcp, on: .any)
        let ready = expectation(description: "peer listening")
        let connections = PeerConnections()
        listener.stateUpdateHandler = { state in if case .ready = state { ready.fulfill() } }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global(qos: .userInitiated))
            Task {
                let index = await connections.add(connection)
                defer { connection.cancel() }
                do { try await handler(connection, index) }
                catch { /* Cancellation/EOF are expected for interrupted peers. */ }
            }
        }
        addTeardownBlock {
            listener.cancel()
            await connections.close()
        }
        listener.start(queue: .global(qos: .userInitiated))
        await fulfillment(of: [ready], timeout: 3)
        return (listener, try XCTUnwrap(listener.port?.rawValue))
    }

    private func client(port: UInt16, timeout: TimeInterval = 0.3) async -> ClipboardChannel {
        let channel = ClipboardChannel(
            securityKey: key, machineID: MachineID(rawValue: 1002), machineName: "ClientMac",
            port: port, ioTimeout: timeout, retryDelays: [0.02, 0.04])
        await channel.updateRemote(host: "127.0.0.1", name: "ServerMac")
        addTeardownBlock { await channel.stop() }
        return channel
    }

    private static func read(_ connection: NWConnection, count: Int) async throws -> Data {
        var result = Data()
        while result.count < count {
            guard let data = try await connection.receive(
                minimumIncompleteLength: 1, maximumLength: count - result.count), !data.isEmpty else {
                throw ClipboardChannel.ChannelError.shortRead(received: Int64(result.count), expected: Int64(count))
            }
            result.append(data)
        }
        return result
    }

    // Mirrors Clipboard.ShakeHand: salt+IV, random block, type-79 header.
    private static func handshake(_ connection: NWConnection, key: String) async throws -> MWBCrypto {
        let crypto = MWBCrypto(securityKey: key)
        crypto.processInboundHeader(try await read(connection, count: 32))
        _ = crypto.decrypt(try await read(connection, count: 16))
        let request = MWBPacket(rawData: crypto.decrypt(try await read(connection, count: 64)))
        XCTAssertEqual(request.type, PackageType.clipboard.rawValue)
        try await connection.send(content: crypto.makeOutboundHeader())
        try await connection.send(content: crypto.encrypt(Data(count: 16)))
        var response = MWBPacket()
        response.type = PackageType.clipboardPush.rawValue
        response.src = MachineID(rawValue: 1001)
        response.machineName = "ServerMac"
        try await connection.send(content: crypto.encrypt(response.transmittedData))
        return crypto
    }

    private static func sendImage(_ connection: NWConnection, key: String, data: Data) async throws {
        let crypto = try await handshake(connection, key: key)
        try await connection.send(content: crypto.encrypt(ClipboardChannel.encodeHeader(size: Int64(data.count), name: "image")))
        var body = data
        body.append(Data(count: (32 - body.count % 32) % 32))
        try await connection.send(content: crypto.encrypt(body))
        _ = try await connection.receive(minimumIncompleteLength: 1, maximumLength: 1)
    }

    func testStopClosesOutboundHandshakeAndNextPullSucceeds() async throws {
        let stalled = expectation(description: "peer withholding handshake")
        let key = self.key
        let payload = Data(repeating: 0x41, count: 1_048_579)
        let (_, port) = try await peer { connection, index in
            if index == 1 {
                _ = try await Self.read(connection, count: 112)
                stalled.fulfill()
                _ = try await connection.receive(minimumIncompleteLength: 1, maximumLength: 1)
            } else {
                try await Self.sendImage(connection, key: key, data: payload)
            }
        }
        let channel = await client(port: port, timeout: 3)
        let finished = expectation(description: "stopped pull returned")
        let pull = Task { await channel.pull(postAction: .other); finished.fulfill() }
        addTeardownBlock { pull.cancel() }
        await fulfillment(of: [stalled], timeout: 3)
        await channel.stop()
        await fulfillment(of: [finished], timeout: 1)
        let active = await channel.activeConnectionCount
        XCTAssertEqual(active, 0)
        // start() re-enables outbound transfers even if this localhost peer
        // currently owns the shared clipboard port.
        await channel.start()
        let received = expectation(description: "next image delivered")
        await channel.setCallbacks(onReceivedText: nil, onReceivedImage: { data in
            XCTAssertEqual(data, payload)
            received.fulfill()
        }, onReceivedFile: nil, onConnectionAccepted: nil)
        let next = Task { await channel.pull(postAction: .other) }
        addTeardownBlock { next.cancel() }
        await fulfillment(of: [received], timeout: 3)
    }

    func testCallerCancellationEndsHandshakeWait() async throws {
        let stalled = expectation(description: "peer withholding handshake")
        let (_, port) = try await peer { connection, _ in
            _ = try await Self.read(connection, count: 112)
            stalled.fulfill()
            _ = try await connection.receive(minimumIncompleteLength: 1, maximumLength: 1)
        }
        let channel = await client(port: port, timeout: 10)
        let finished = expectation(description: "cancelled pull returned")
        let pull = Task { await channel.pull(postAction: .other); finished.fulfill() }
        addTeardownBlock { pull.cancel() }
        await fulfillment(of: [stalled], timeout: 3)
        pull.cancel()
        await fulfillment(of: [finished], timeout: 1)
        let active = await channel.activeConnectionCount
        XCTAssertEqual(active, 0)
    }

    func testHandshakeTimeoutReleasesConnection() async throws {
        let (_, port) = try await peer { connection, _ in
            _ = try await Self.read(connection, count: 112)
            _ = try await connection.receive(minimumIncompleteLength: 1, maximumLength: 1)
        }
        let channel = await client(port: port)
        let finished = expectation(description: "timed out pull returned")
        let pull = Task { await channel.pull(postAction: .other); finished.fulfill() }
        addTeardownBlock { pull.cancel() }
        await fulfillment(of: [finished], timeout: 3)
        let active = await channel.activeConnectionCount
        XCTAssertEqual(active, 0)
    }

    func testBodyTimeoutReleasesReceiveGateAndNextPullSucceeds() async throws {
        let key = self.key
        let payload = Data(repeating: 0x72, count: 97)
        let (_, port) = try await peer { connection, index in
            if index == 1 {
                let crypto = try await Self.handshake(connection, key: key)
                try await connection.send(content: crypto.encrypt(ClipboardChannel.encodeHeader(size: 500, name: "image")))
                try await connection.send(content: crypto.encrypt(Data(count: 32)))
                _ = try await connection.receive(minimumIncompleteLength: 1, maximumLength: 1)
            } else {
                try await Self.sendImage(connection, key: key, data: payload)
            }
        }
        let channel = await client(port: port)
        let received = expectation(description: "only complete image delivered")
        await channel.setCallbacks(onReceivedText: nil, onReceivedImage: { data in
            XCTAssertEqual(data, payload)
            received.fulfill()
        }, onReceivedFile: nil, onConnectionAccepted: nil)
        let finished = expectation(description: "stalled body returned")
        let first = Task { await channel.pull(postAction: .other); finished.fulfill() }
        addTeardownBlock { first.cancel() }
        await fulfillment(of: [finished], timeout: 3)
        let second = Task { await channel.pull(postAction: .other) }
        addTeardownBlock { second.cancel() }
        await fulfillment(of: [received], timeout: 3)
    }

    func testContinuousProgressCanExceedIdleTimeout() async throws {
        let key = self.key
        let payload = Data(repeating: 0x39, count: 320)
        let (_, port) = try await peer { connection, _ in
            let crypto = try await Self.handshake(connection, key: key)
            try await connection.send(content: crypto.encrypt(ClipboardChannel.encodeHeader(size: 320, name: "image")))
            for offset in stride(from: 0, to: 320, by: 32) {
                try await connection.send(content: crypto.encrypt(payload.subdata(in: offset..<(offset + 32))))
                try await Task.sleep(for: .milliseconds(60))
            }
            _ = try await connection.receive(minimumIncompleteLength: 1, maximumLength: 1)
        }
        let channel = await client(port: port, timeout: 0.25)
        let received = expectation(description: "slow progressing transfer delivered")
        await channel.setCallbacks(onReceivedText: nil, onReceivedImage: { data in
            XCTAssertEqual(data, payload)
            received.fulfill()
        }, onReceivedFile: nil, onConnectionAccepted: nil)
        let pull = Task { await channel.pull(postAction: .other) }
        addTeardownBlock { pull.cancel() }
        await fulfillment(of: [received], timeout: 3)
    }

    func testStopClosesAcceptedHandshakeConnection() async throws {
        let channel = ClipboardChannel(securityKey: key, machineID: MachineID(rawValue: 1001), machineName: "ServerMac", port: 0)
        await channel.start()
        addTeardownBlock { await channel.stop() }
        let bound = await channel.listeningPort
        let port = try XCTUnwrap(bound)
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let transport = ClipboardTransport(connection, generation: 0, timeout: 2)
        addTeardownBlock { transport.cancel() }
        try await transport.start()
        // The server writes 112 handshake bytes, then waits for ours.
        var remaining = 112
        while remaining > 0 {
            let chunk = try await transport.receive(minimumIncompleteLength: 1, maximumLength: remaining)
            let data = try XCTUnwrap(chunk)
            remaining -= data.count
        }
        await channel.stop()
        let data = try await transport.receive(minimumIncompleteLength: 1, maximumLength: 1)
        XCTAssertNil(data)
        let active = await channel.activeConnectionCount
        XCTAssertEqual(active, 0)
    }

    func testPortConflictRecoversAndOldListenerCallbacksAreIgnored() async throws {
        let (blocker, port) = try await peer { _, _ in }
        let channel = ClipboardChannel(securityKey: key, machineID: MachineID(rawValue: 1001), machineName: "ServerMac", port: port, retryDelays: [0.02, 0.04])
        addTeardownBlock { await channel.stop() }
        await channel.start()
        let initiallyListening = await channel.isListening
        XCTAssertFalse(initiallyListening)
        blocker.cancel()
        try await waitUntil { await channel.isListening }
        let previousID = await channel.listenerID
        let oldID = try XCTUnwrap(previousID)
        await channel.handleListenerState(.failed(.posix(.ENETDOWN)), listenerID: oldID)
        try await waitUntil { await channel.isListening }
        let newID = await channel.listenerID
        XCTAssertNotEqual(oldID, newID)
        await channel.handleListenerState(.cancelled, listenerID: oldID)
        await channel.handleListenerState(.ready, listenerID: oldID)
        let listening = await channel.isListening
        XCTAssertTrue(listening)
        let currentID = await channel.listenerID
        XCTAssertEqual(currentID, newID)
    }

    func testStopCancelsListenerRetry() async throws {
        let (blocker, port) = try await peer { _, _ in }
        let channel = ClipboardChannel(securityKey: key, machineID: MachineID(rawValue: 1001), machineName: "ServerMac", port: port, retryDelays: [0.02])
        await channel.start()
        await channel.stop()
        blocker.cancel()
        try await Task.sleep(for: .milliseconds(150))
        let listening = await channel.isListening
        let id = await channel.listenerID
        let bound = await channel.listeningPort
        XCTAssertFalse(listening)
        XCTAssertNil(id)
        XCTAssertNil(bound)
    }

    func testInterruptedFileKeepsDestinationAndRemovesStagingFile() async throws {
        let key = self.key
        let name = "recovery.bin"
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mwb-recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent(name)
        let original = Data("existing destination".utf8)
        try original.write(to: destination)
        let (_, port) = try await peer { connection, _ in
            let crypto = try await Self.handshake(connection, key: key)
            try await connection.send(content: crypto.encrypt(ClipboardChannel.encodeHeader(size: 1000, name: "C:\\Downloads\\recovery.bin")))
            try await connection.send(content: crypto.encrypt(Data(count: 32)))
            _ = try await connection.receive(minimumIncompleteLength: 1, maximumLength: 1)
        }
        let channel = ClipboardChannel(securityKey: key, machineID: MachineID(rawValue: 1002), machineName: "ClientMac", port: port, ioTimeout: 0.3, receivedDirectory: folder)
        await channel.updateRemote(host: "127.0.0.1", name: "ServerMac")
        await channel.setCallbacks(onReceivedText: nil, onReceivedImage: nil, onReceivedFile: { _, _ in
            XCTFail("incomplete file was committed")
        }, onConnectionAccepted: nil)
        addTeardownBlock { await channel.stop() }
        let finished = expectation(description: "interrupted file returned")
        let pull = Task { await channel.pull(postAction: .other); finished.fulfill() }
        addTeardownBlock { pull.cancel() }
        await fulfillment(of: [finished], timeout: 3)
        XCTAssertEqual(try Data(contentsOf: destination), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [name])
    }

    func testOldReceiveCompletionCannotUnlockANewerReceive() async throws {
        let key = self.key
        let oldBody = Data(repeating: 0x11, count: 96)
        let newBody = Data(repeating: 0x22, count: 96)
        let oldCallback = RecoveryGate()
        let newBodyGate = RecoveryGate()
        let oldEntered = expectation(description: "old receive callback suspended")
        let newStalled = expectation(description: "new receive owns gate")
        let oldFinished = expectation(description: "old receive unwound")
        let thirdFinished = expectation(description: "concurrent receive rejected")
        let newReceived = expectation(description: "new receive completed")
        addTeardownBlock { await oldCallback.open(); await newBodyGate.open() }
        let (_, port) = try await peer { connection, index in
            if index == 2 {
                let crypto = try await Self.handshake(connection, key: key)
                try await connection.send(content: crypto.encrypt(ClipboardChannel.encodeHeader(size: 96, name: "image")))
                try await connection.send(content: crypto.encrypt(newBody.prefix(32)))
                newStalled.fulfill()
                await newBodyGate.wait()
                try await connection.send(content: crypto.encrypt(newBody.suffix(64)))
                _ = try await connection.receive(minimumIncompleteLength: 1, maximumLength: 1)
            } else {
                try await Self.sendImage(connection, key: key, data: index == 1 ? oldBody : Data(repeating: 0x33, count: 96))
            }
        }
        let channel = await client(port: port, timeout: 3)
        await channel.setCallbacks(onReceivedText: nil, onReceivedImage: { data in
            if data == oldBody {
                oldEntered.fulfill()
                await oldCallback.wait()
            } else if data == newBody {
                newReceived.fulfill()
            } else {
                XCTFail("old cleanup unlocked the new receive")
            }
        }, onReceivedFile: nil, onConnectionAccepted: nil)
        let first = Task { await channel.pull(postAction: .other); oldFinished.fulfill() }
        addTeardownBlock { first.cancel() }
        await fulfillment(of: [oldEntered], timeout: 3)
        await channel.stop()
        await channel.start()
        let second = Task { await channel.pull(postAction: .other) }
        addTeardownBlock { second.cancel() }
        await fulfillment(of: [newStalled], timeout: 3)
        try await Task.sleep(for: .milliseconds(30))
        await oldCallback.open()
        await fulfillment(of: [oldFinished], timeout: 1)
        let third = Task { await channel.pull(postAction: .other); thirdFinished.fulfill() }
        addTeardownBlock { third.cancel() }
        await fulfillment(of: [thirdFinished], timeout: 2)
        await newBodyGate.open()
        await fulfillment(of: [newReceived], timeout: 3)
    }

    private func waitUntil(_ predicate: @escaping @Sendable () async -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else { XCTFail("recovery timed out"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
