import AppKit
import XCTest
@testable import MWBClient

private actor ClipboardRecorder {
    private(set) var packets: [MWBPacket] = []
    func append(_ packet: MWBPacket) { packets.append(packet) }
}

private actor BlockFirstPacket {
    private var blocked = false
    let gate = RecoveryGate()
    func blockOnce(_ entered: XCTestExpectation) async {
        guard !blocked else { return }
        blocked = true
        entered.fulfill()
        await gate.wait()
    }
}

final class ClipboardManagerRecoveryTests: XCTestCase {
    private func makeManager() -> (ClipboardManager, NSPasteboard) {
        let pasteboard = NSPasteboard.withUniqueName()
        let manager = ClipboardManager(
            machineID: MachineID(rawValue: 1002), machineName: "ClientMac",
            pasteboardName: pasteboard.name, pollInterval: 0.01)
        let name = pasteboard.name
        addTeardownBlock {
            await manager.stop()
            NSPasteboard(name: name).releaseGlobally()
        }
        return (manager, pasteboard)
    }

    func testRestartSharesNewTextAndDoesNotReplayExistingClipboard() async throws {
        let (manager, pasteboard) = makeManager()
        let recorder = ClipboardRecorder()
        let first = expectation(description: "first copy shared")
        let second = expectation(description: "post-reconnect copy shared")
        let ends = SendableBox<Int>()
        ends.set(0)
        await manager.setSendPacketCallback { packet in
            await recorder.append(packet)
            if packet.packageType == .clipboardDataEnd {
                let count = (ends.get() ?? 0) + 1
                ends.set(count)
                if count == 1 { first.fulfill() }
                else if count == 2 { second.fulfill() }
                else { XCTFail("unexpected clipboard replay") }
            }
        }
        await manager.start()
        pasteboard.clearContents()
        pasteboard.setString("before disconnect", forType: .string)
        await fulfillment(of: [first], timeout: 3)
        await manager.stop()
        await manager.start()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(ends.get(), 1)
        pasteboard.clearContents()
        pasteboard.setString("after reconnect", forType: .string)
        await fulfillment(of: [second], timeout: 3)
        let packets = await recorder.packets
        let split = try XCTUnwrap(packets.firstIndex { $0.packageType == .clipboardDataEnd })
        XCTAssertEqual(ClipboardCodec.decodeText(from: Array(packets[(split + 1)...]))?.plain, "after reconnect")
    }

    func testOldSuspendedPollCannotSendRemainingPacketsOrOverwriteNewCount() async throws {
        let (manager, pasteboard) = makeManager()
        let blocker = BlockFirstPacket()
        let recorder = ClipboardRecorder()
        let entered = expectation(description: "old send suspended")
        let delivered = expectation(description: "new copy shared")
        await manager.setSendPacketCallback { packet in
            await blocker.blockOnce(entered)
            await recorder.append(packet)
            if packet.packageType == .clipboardDataEnd { delivered.fulfill() }
        }
        addTeardownBlock { await blocker.gate.open() }
        await manager.start()
        pasteboard.clearContents()
        pasteboard.setString(String(repeating: "old clipboard ", count: 80), forType: .string)
        await fulfillment(of: [entered], timeout: 3)
        await manager.stop()
        await manager.start()
        pasteboard.clearContents()
        pasteboard.setString("latest copy after reconnect", forType: .string)
        let latestCount = pasteboard.changeCount
        await fulfillment(of: [delivered], timeout: 3)
        let currentPackets = await recorder.packets
        XCTAssertEqual(ClipboardCodec.decodeText(from: currentPackets)?.plain, "latest copy after reconnect")
        await blocker.gate.open()
        try await Task.sleep(for: .milliseconds(80))
        let sentCount = await manager.lastSentChangeCount
        let packets = await recorder.packets
        XCTAssertEqual(sentCount, latestCount)
        XCTAssertEqual(packets.filter { $0.packageType == .clipboardDataEnd }.count, 1)
    }

    func testReconnectDiscardsPartialInboundStreamAndPreservesNoEcho() async throws {
        let (manager, pasteboard) = makeManager()
        let recorder = ClipboardRecorder()
        await manager.setSendPacketCallback { packet in await recorder.append(packet) }
        await manager.start()
        let partial = ClipboardCodec.encodeText("interrupted remote copy")
        await manager.handleIncomingPacket(partial[0])
        await manager.stop()
        await manager.start()
        // A late end marker must not commit the pre-disconnect partial stream.
        await manager.handleIncomingPacket(try XCTUnwrap(partial.last))
        XCTAssertNil(pasteboard.string(forType: .string))
        for packet in ClipboardCodec.encodeText("new remote text") {
            await manager.handleIncomingPacket(packet)
        }
        XCTAssertEqual(pasteboard.string(forType: .string), "new remote text")
        try await Task.sleep(for: .milliseconds(80))
        let packets = await recorder.packets
        XCTAssertTrue(packets.isEmpty, "remote writes must not echo back")
        await manager.stop()
        for packet in ClipboardCodec.encodeText("stale remote text") {
            await manager.handleIncomingPacket(packet)
        }
        XCTAssertEqual(pasteboard.string(forType: .string), "new remote text")
    }
}
