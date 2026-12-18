import XCTest
@testable import Joyride

/// A link that carries one command at a time, like the real one: a second command
/// offered while the first is still out is refused, not queued.
@MainActor
final class SerialHands: HandsSending {
    var isReady = true
    private(set) var packets: [[String: Any]] = []
    private(set) var overlaps = 0
    private(set) var started: [String] = []
    /// Parks the next command of this verb until `release` is called.
    var park: String?
    private var parked: CheckedContinuation<Void, Never>?

    func send(_ command: [String: Any], timeout: Duration) async -> HandsDelivery {
        let verb = command["t"] as? String ?? "?"
        guard !isBusy else { overlaps += 1; return .uncertain }
        isBusy = true
        defer { isBusy = false }
        started.append(verb)
        packets.append(command)
        if park == verb {
            park = nil
            await withCheckedContinuation { parked = $0 }
        }
        return .sent
    }

    private var isBusy = false
    var isParked: Bool { parked != nil }
    func releaseParked() { parked?.resume(); parked = nil }

    var verbs: [String] { packets.compactMap { $0["t"] as? String } }
}

/// The dropped release: a release that arrives while a move is still out must
/// follow that move, not be thrown away.
final class PointerGateTests: XCTestCase {
    private let window = 1

    @MainActor
    private func make() -> (HandsInput, SerialHands) {
        let hands = SerialHands()
        let input = HandsInput(sender: hands, frame: { (width: 540, height: 1170) },
                               window: { self.window })
        input.scene = { SceneSample(cells: [0]) }
        return (input, hands)
    }

    private func params(_ extra: [String: Any]) -> [String: Any] {
        var value: [String: Any] = ["input_window": window, "stream_id": "s"]
        for (key, item) in extra { value[key] = item }
        return value
    }

    /// Matches the live trace: `pointer_down` landed, the `pointer_move` was still
    /// in flight, and `pointer_up` arrived meanwhile.
    @MainActor
    func testAReleaseArrivingDuringAMoveWaitsForItAndLiftsTheSameToken() async throws {
        let (input, hands) = make()
        hands.park = "pointer_move"

        let down = await input.call("drag", params(["x": 100, "y": 200, "gesture_id": 7, "phase": "down"]))
        XCTAssertTrue(down)
        let hold = try XCTUnwrap(hands.packets.first?["hold"] as? UInt32)

        let moving = Task { await input.call("drag", params(["x": 300, "y": 400, "gesture_id": 7,
                                                             "phase": "move"])) }
        // Wait until the move is actually out on the link.
        for _ in 0..<100 where !hands.isParked { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(hands.isParked)

        let releasing = Task { await input.call("drag", params(["x": 300, "y": 400, "gesture_id": 7,
                                                                "phase": "up"])) }
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(hands.verbs, ["pointer_down", "pointer_move"],
                       "the release did not jump ahead of the move")

        hands.releaseParked()
        let moved = await moving.value
        let lifted = await releasing.value
        XCTAssertTrue(moved)
        XCTAssertTrue(lifted, "the release followed the move and matched the new point")
        XCTAssertEqual(hands.verbs, ["pointer_down", "pointer_move", "pointer_up"])
        XCTAssertEqual(hands.overlaps, 0, "nothing was offered while the link was busy")
        XCTAssertEqual(hands.packets.last?["hold"] as? UInt32, hold, "the same contact was lifted")
    }

    /// After the release the link is free, so an ordinary tap works again.
    @MainActor
    func testATapWorksAfterTheReleaseHasLanded() async {
        let (input, hands) = make()
        _ = await input.call("drag", params(["x": 100, "y": 200, "gesture_id": 1, "phase": "down"]))
        _ = await input.call("drag", params(["x": 300, "y": 400, "gesture_id": 1, "phase": "move"]))
        let lifted = await input.call("drag", params(["x": 300, "y": 400, "gesture_id": 1, "phase": "up"]))
        XCTAssertTrue(lifted)

        let tapped = await input.call("click", params(["x": 10, "y": 10, "mouse_button": "left"]))
        XCTAssertTrue(tapped)
        XCTAssertEqual(hands.verbs, ["pointer_down", "pointer_move", "pointer_up", "tap"])
        XCTAssertEqual(hands.overlaps, 0)
    }

    /// A release while the press itself is still out also waits for it.
    @MainActor
    func testAReleaseDuringThePressWaitsForThePress() async throws {
        let (input, hands) = make()
        hands.park = "pointer_down"

        let pressing = Task { await input.call("drag", params(["x": 100, "y": 200, "gesture_id": 3,
                                                                "phase": "down"])) }
        for _ in 0..<100 where !hands.isParked { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(hands.isParked)

        let releasing = Task { await input.call("drag", params(["x": 100, "y": 200, "gesture_id": 3,
                                                                "phase": "up"])) }
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(hands.verbs, ["pointer_down"], "the release waited for the press")

        hands.releaseParked()
        let pressed = await pressing.value
        XCTAssertTrue(pressed)
        hands.park = nil
        // The release ran once the press landed. It may have been refused as a
        // wrong point, but the contact must have been lifted either way.
        _ = await releasing.value
        let last = hands.verbs.last
        XCTAssertEqual(last, "pointer_up")
        XCTAssertEqual(hands.overlaps, 0)
    }

    /// The kernel's own cancel, arriving while a move is still out, follows that
    /// move and lifts the same token.
    @MainActor
    func testAKernelCancelDuringABlockedMoveWaitsAndLiftsTheContact() async throws {
        let (input, hands) = make()
        _ = await input.call("drag", params(["x": 100, "y": 200, "gesture_id": 5, "phase": "down"]))
        let hold = try XCTUnwrap(hands.packets.last?["hold"] as? UInt32)
        hands.park = "pointer_move"

        let moving = Task { await input.call("drag", params(["x": 300, "y": 400, "gesture_id": 5,
                                                             "phase": "move"])) }
        for _ in 0..<100 where !hands.isParked { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(hands.isParked)

        let cancelling = Task { await input.call("drag", params(["phase": "cancel"])) }
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(hands.verbs, ["pointer_down", "pointer_move"],
                       "the cancel waited for the move")

        hands.releaseParked()
        _ = await moving.value
        let cancelled = await cancelling.value
        XCTAssertTrue(cancelled)
        XCTAssertEqual(hands.verbs, ["pointer_down", "pointer_move", "pointer_up"])
        XCTAssertEqual(hands.packets.last?["hold"] as? UInt32, hold)
        XCTAssertEqual(hands.overlaps, 0)
    }

    /// A cancel that names another gesture is stale and must not lift this one.
    @MainActor
    func testAStaleCancelNamingAnotherGestureIsRefused() async {
        let (input, hands) = make()
        _ = await input.call("drag", params(["x": 100, "y": 200, "gesture_id": 9, "phase": "down"]))
        let stale = await input.call("drag", params(["gesture_id": 4, "phase": "cancel"]))
        XCTAssertFalse(stale)
        XCTAssertEqual(hands.verbs, ["pointer_down"], "the live contact was left alone")
    }

    /// Twice is once: a second lift cannot send another release for a contact that
    /// is already gone.
    @MainActor
    func testReleasingTwiceSendsOneRelease() async {
        let (input, hands) = make()
        _ = await input.call("drag", params(["x": 10, "y": 10, "gesture_id": 2, "phase": "down"]))
        async let first: Void = input.releaseContact()
        async let second: Void = input.releaseContact()
        _ = await (first, second)
        let releases = hands.verbs.filter { $0 == "pointer_up" }.count
        XCTAssertEqual(releases, 1)
        XCTAssertEqual(hands.overlaps, 0)
    }
}
