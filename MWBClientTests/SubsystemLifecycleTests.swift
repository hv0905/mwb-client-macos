import XCTest
@testable import MWBClient

@MainActor
final class SubsystemLifecycleTests: XCTestCase {
    func testRestartWaitsForSuspendedStopAndPreservesTransitionOrder() async {
        let lifecycle = SubsystemLifecycle()
        let gate = RecoveryGate()
        let stopping = expectation(description: "stop began")
        let started = expectation(description: "restart completed")
        var events: [String] = []
        lifecycle.enqueue {
            events.append("stop began")
            stopping.fulfill()
            await gate.wait()
            events.append("stop finished")
        }
        lifecycle.enqueue {
            events.append("start")
            started.fulfill()
        }
        await fulfillment(of: [stopping], timeout: 2)
        XCTAssertEqual(events, ["stop began"])
        await gate.open()
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(events, ["stop began", "stop finished", "start"])
    }
}
