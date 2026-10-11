import AppKit
import Network
import XCTest
@testable import MWBClient

/// Raw PowerToys-compatible input peer. Each accepted socket exchanges the
/// stream header, noise and ten challenges before processing clipboard data.
private actor RecoveryInputPeer {
    private let key: String
    private var connections: [Int: (NWConnection, MWBCrypto)] = [:]
    private var nextConnection = 0
    private var nextPacketID: UInt32 = 5000
    private(set) var connectedCount = 0
    private(set) var texts: [String] = []

    init(key: String) { self.key = key }

    private func read(_ connection: NWConnection, count: Int) async throws -> Data {
        var data = Data()
        while data.count < count {
            guard let chunk = try await connection.receive(minimumIncompleteLength: 1, maximumLength: count - data.count), !chunk.isEmpty else {
                throw ClipboardChannel.ChannelError.cancelled
            }
            data.append(chunk)
        }
        return data
    }

    func accept(_ connection: NWConnection) async {
        nextConnection += 1
        let index = nextConnection
        let crypto = MWBCrypto(securityKey: key)
        defer {
            connection.cancel()
            connections.removeValue(forKey: index)
        }
        do {
            crypto.processInboundHeader(try await read(connection, count: 32))
            _ = crypto.decrypt(try await read(connection, count: 16))
            try await connection.send(content: crypto.makeOutboundHeader())
            try await connection.send(content: crypto.encrypt(Data(count: 16)))
            let magic = crypto.get24BitHash()
            for i in 0..<10 {
                var challenge = MWBPacket()
                challenge.type = PackageType.handshake.rawValue
                challenge.src = MachineID(rawValue: 1001)
                challenge.id = UInt32(i + 1)
                challenge.machineName = "WindowsPeer"
                challenge.setDataUInt32(0x12345678, at: 0)
                challenge.setMagic(magic)
                _ = challenge.computeChecksum()
                try await connection.send(content: crypto.encrypt(challenge.transmittedData))
                let ack = MWBPacket(rawData: crypto.decrypt(try await read(connection, count: 64)))
                XCTAssertEqual(ack.packageType, .handshakeAck)
                XCTAssertEqual(ack.dataUInt32(at: 0), ~UInt32(0x12345678))
            }
            _ = crypto.decrypt(try await read(connection, count: 64)) // Mac identity
            connections[index] = (connection, crypto)
            connectedCount += 1
            var clipboard: [MWBPacket] = []
            while true {
                let first = crypto.decrypt(try await read(connection, count: 32))
                let type = PackageType(rawValue: first[0])
                let bytes = type?.isBig == true ? first + crypto.decrypt(try await read(connection, count: 32)) : first
                let packet = MWBPacket(rawData: bytes)
                if packet.packageType == .clipboardText {
                    clipboard.append(packet)
                } else if packet.packageType == .clipboardDataEnd {
                    if let text = ClipboardCodec.decodeText(from: clipboard)?.plain { texts.append(text) }
                    clipboard.removeAll()
                }
            }
        } catch {
            // Socket closure is how tests simulate Windows suspend/resume.
        }
    }

    func sendText(_ text: String) async throws {
        let index = try XCTUnwrap(connections.keys.max())
        let (connection, crypto) = try XCTUnwrap(connections[index])
        for var packet in ClipboardCodec.encodeText(text) {
            packet.src = MachineID(rawValue: 1001)
            packet.des = MachineID(rawValue: 1002)
            packet.id = nextPacketID
            nextPacketID &+= 1
            packet.setMagic(crypto.get24BitHash())
            _ = packet.computeChecksum()
            try await connection.send(content: crypto.encrypt(packet.transmittedData))
        }
    }

    func closeLatest() { if let index = connections.keys.max() { connections[index]?.0.cancel() } }
    func closeAll() { for entry in connections.values { entry.0.cancel() } }
}

@MainActor
final class CoordinatorRecoveryTests: XCTestCase {
    private let key = "loopback-test-key-0123456789"

    private func fixture(clipboardBlocked: Bool = false) async throws -> (AppCoordinator, RecoveryInputPeer, NSPasteboard) {
        let peer = RecoveryInputPeer(key: key)
        let listener = try NWListener(using: .tcp, on: .any)
        let ready = expectation(description: "Windows input peer ready")
        listener.stateUpdateHandler = { state in if case .ready = state { ready.fulfill() } }
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global(qos: .userInitiated))
            Task { await peer.accept(connection) }
        }
        listener.start(queue: .global(qos: .userInitiated))
        await fulfillment(of: [ready], timeout: 3)
        let port = try XCTUnwrap(listener.port?.rawValue)
        let suite = "MWBRecoveryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set("127.0.0.1", forKey: "settings.windowsIP")
        defaults.set(key, forKey: "settings.securityKey")
        defaults.set("ClientMac", forKey: "settings.machineName")
        defaults.set(1002, forKey: "settings.machineID")
        defaults.set(false, forKey: "settings.sameSubnetOnly")
        defaults.set(false, forKey: "settings.validateRemoteIP")
        let pasteboard = NSPasteboard.withUniqueName()
        let name = pasteboard.name
        let coordinator = AppCoordinator(
            settings: SettingsStore(defaults: defaults), ports: (port, 0, clipboardBlocked ? port : 0),
            pasteboardName: name, capturesInput: false)
        addTeardownBlock {
            await coordinator.disconnect()
            listener.cancel()
            await peer.closeAll()
            NSPasteboard(name: name).releaseGlobally()
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        coordinator.connect()
        try await waitUntil {
            let manager = await coordinator.clipboardManager
            guard await manager?.isConnected == true else { return false }
            if clipboardBlocked { return true }
            let channel = await coordinator.clipboardChannel
            return await channel?.isListening == true
        }
        return (coordinator, peer, pasteboard)
    }

    func testWindowsReconnectRestartsBidirectionalTextAndFilePush() async throws {
        let (coordinator, peer, pasteboard) = try await fixture()
        let name = pasteboard.name
        try await peer.sendText("Windows before sleep")
        try await waitUntil { await MainActor.run { NSPasteboard(name: name).string(forType: .string) == "Windows before sleep" } }
        pasteboard.clearContents()
        pasteboard.setString("Mac before sleep", forType: .string)
        try await waitUntil { await peer.texts.contains("Mac before sleep") }
        let oldChannel = try XCTUnwrap(coordinator.clipboardChannel)
        let oldListenerID = await oldChannel.listenerID
        await peer.closeLatest()
        try await waitUntil { await coordinator.connectionState == .reconnecting }
        try await waitUntil(timeout: 10) {
            guard await peer.connectedCount >= 2 else { return false }
            let manager = await coordinator.clipboardManager
            return await manager?.isConnected == true
        }
        let newListenerID = await oldChannel.listenerID
        XCTAssertNotEqual(oldListenerID, newListenerID)
        try await peer.sendText("Windows after sleep")
        try await waitUntil { await MainActor.run { NSPasteboard(name: name).string(forType: .string) == "Windows after sleep" } }
        pasteboard.clearContents()
        pasteboard.setString("Mac after sleep", forType: .string)
        try await waitUntil { await peer.texts.contains("Mac after sleep") }

        let bound = await oldChannel.listeningPort
        let port = try XCTUnwrap(bound)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("mwb-recovery-\(UUID().uuidString).bin")
        let data = Data(repeating: 0x6B, count: 100_003)
        try data.write(to: source)
        addTeardownBlock { try? FileManager.default.removeItem(at: source) }
        let pusher = ClipboardChannel(securityKey: key, machineID: MachineID(rawValue: 1001), machineName: "WindowsPeer", port: port)
        await pusher.updateRemote(host: "127.0.0.1", name: "ClientMac")
        await pusher.setPendingData(.file(source))
        addTeardownBlock { await pusher.stop() }
        await pusher.pushPendingData(postAction: .other)
        let received = try XCTUnwrap(ClipboardManager.readFiles(from: pasteboard)?.first)
        addTeardownBlock { try? FileManager.default.removeItem(at: received) }
        XCTAssertEqual(try Data(contentsOf: received), data)
    }

    func testImmediateMacSleepWakeWaitsForCleanupAndHonorsManualDisconnect() async throws {
        let (coordinator, peer, pasteboard) = try await fixture()
        let name = pasteboard.name
        let oldManager = try XCTUnwrap(coordinator.clipboardManager)
        // Both notifications arrive before the cleanup task has started.
        coordinator.handleSleep()
        coordinator.handleWake()
        try await waitUntil {
            guard await peer.connectedCount >= 2 else { return false }
            let manager = await coordinator.clipboardManager
            return await manager?.isConnected == true
        }
        let oldConnected = await oldManager.isConnected
        XCTAssertFalse(oldConnected)
        XCTAssertFalse(oldManager === coordinator.clipboardManager)
        try await peer.sendText("text after Mac wake")
        try await waitUntil { await MainActor.run { NSPasteboard(name: name).string(forType: .string) == "text after Mac wake" } }
        await coordinator.disconnect()
        let count = await peer.connectedCount
        coordinator.handleSleep()
        coordinator.handleWake()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(coordinator.connectionState, .disconnected)
        let afterWake = await peer.connectedCount
        XCTAssertEqual(afterWake, count)
    }

    func testClipboardListenerConflictKeepsInlineTextWorking() async throws {
        let (coordinator, peer, pasteboard) = try await fixture(clipboardBlocked: true)
        let name = pasteboard.name
        let channel = try XCTUnwrap(coordinator.clipboardChannel)
        let listening = await channel.isListening
        XCTAssertFalse(listening)
        try await peer.sendText("Windows text while clipboard port is busy")
        try await waitUntil {
            await MainActor.run { NSPasteboard(name: name).string(forType: .string) == "Windows text while clipboard port is busy" }
        }
        pasteboard.clearContents()
        pasteboard.setString("Mac text while clipboard port is busy", forType: .string)
        try await waitUntil { await peer.texts.contains("Mac text while clipboard port is busy") }
    }

    private func waitUntil(
        timeout: TimeInterval = 3, _ predicate: @escaping @Sendable () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else { throw ClipboardChannel.ChannelError.timedOut }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
