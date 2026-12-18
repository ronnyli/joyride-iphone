import XCTest
@testable import Joyride

/// The measured Home-bar adjustment. Numbers come from a real phone: a press
/// anchored on the edge and moved within 105 ms reaches Home, while a slow move
/// from a little above the edge stays in the app.
final class HomeBarTests: XCTestCase {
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

    // x 270 of 540 and y 1150 of 1170 is the middle of the bar, about 98.3 percent
    // down the picture. y 600 is the middle of the screen.
    private let barPoint = (x: 270, y: 1150)
    private let middlePoint = (x: 270, y: 600)

    @MainActor
    func testAPressInTheBarIsAnchoredOnTheEdgeAndKeepsTheAskedPoint() async throws {
        let (input, hands) = make()
        let down = await input.call("drag", params(["x": barPoint.x, "y": barPoint.y,
                                                    "gesture_id": 4, "phase": "down"]))
        XCTAssertTrue(down)
        let packet = try XCTUnwrap(hands.packets.first)
        XCTAssertEqual(packet["y"] as? Int, 10_000, "the press reached the edge")
        XCTAssertEqual(packet["x"] as? Int, 5_000, "the horizontal position is untouched")

        // The release is compared with the point that was asked for, not the edge.
        let up = await input.call("drag", params(["x": barPoint.x, "y": barPoint.y,
                                                  "gesture_id": 4, "phase": "up"]))
        XCTAssertTrue(up, "the intended point still matches")
        XCTAssertEqual(hands.verbs, ["pointer_down", "pointer_up"])
    }

    @MainActor
    func testTheFirstLongUpwardMoveFromTheBarIsFastAndTheNextIsOrdinary() async throws {
        let (input, hands) = make()
        _ = await input.call("drag", params(["x": barPoint.x, "y": barPoint.y,
                                             "gesture_id": 5, "phase": "down"]))
        // Upward by two thirds of the picture: long and mostly vertical.
        let first = await input.call("drag", params(["x": barPoint.x, "y": 600,
                                                     "gesture_id": 5, "phase": "move"]))
        XCTAssertTrue(first)
        XCTAssertEqual(hands.packets.last?["ms"] as? Int, 105, "the measured timing")

        let second = await input.call("drag", params(["x": barPoint.x, "y": 300,
                                                      "gesture_id": 5, "phase": "move"]))
        XCTAssertTrue(second)
        XCTAssertEqual(hands.packets.last?["ms"] as? Int, 250, "only the first move is kicked")
    }

    @MainActor
    func testAShortOrSidewaysMoveFromTheBarKeepsTheOrdinaryTiming() async throws {
        let (input, hands) = make()
        _ = await input.call("drag", params(["x": barPoint.x, "y": barPoint.y,
                                             "gesture_id": 6, "phase": "down"]))
        // A fifth of the picture: not long enough.
        let short = await input.call("drag", params(["x": barPoint.x, "y": 920,
                                                     "gesture_id": 6, "phase": "move"]))
        XCTAssertTrue(short)
        XCTAssertEqual(hands.packets.last?["ms"] as? Int, 250)

        // Long, but mostly sideways.
        let sideways = await input.call("drag", params(["x": 60, "y": 700,
                                                        "gesture_id": 6, "phase": "move"]))
        XCTAssertTrue(sideways)
        XCTAssertEqual(hands.packets.last?["ms"] as? Int, 250)
    }

    @MainActor
    func testAnOrdinaryDragIsUntouched() async throws {
        let (input, hands) = make()
        _ = await input.call("drag", params(["x": middlePoint.x, "y": middlePoint.y,
                                             "gesture_id": 7, "phase": "down"]))
        XCTAssertEqual(hands.packets.last?["y"] as? Int, 5_128, "the press stayed where asked")
        let move = await input.call("drag", params(["x": middlePoint.x, "y": 300,
                                                    "gesture_id": 7, "phase": "move"]))
        XCTAssertTrue(move)
        XCTAssertEqual(hands.packets.last?["ms"] as? Int, 250)
    }

    /// A press outside the middle third of the bar is not the Home bar.
    @MainActor
    func testAPressInTheBottomCornerIsNotAnchored() async throws {
        let (input, hands) = make()
        _ = await input.call("drag", params(["x": 40, "y": 1150, "gesture_id": 8, "phase": "down"]))
        XCTAssertEqual(hands.packets.last?["y"] as? Int, 9_829, "left of the middle third")
    }

    @MainActor
    func testAOneShotPointerDragFromTheBarGetsTheSameTweak() async throws {
        let (input, hands) = make()
        let sent = await input.call("drag", params(["from_x": 270, "from_y": 1150,
                                                    "to_x": 270, "to_y": 500,
                                                    "pointer_drag": true]))
        XCTAssertTrue(sent)
        let packet = try XCTUnwrap(hands.packets.first)
        let path = try XCTUnwrap(packet["path"] as? [[Int]])
        XCTAssertEqual(path.first, [5_000, 10_000], "the stroke starts on the edge")
        XCTAssertEqual(packet["ms"] as? Int, 105)
        XCTAssertEqual(path.last, [5_000, 4_273], "the end point is untouched")
    }

    @MainActor
    func testAOneShotLongUpwardScrollFromTheBarGetsTheSameTweak() async throws {
        let (input, hands) = make()
        let sent = await input.call("drag", params(["from_x": 270, "from_y": 1150,
                                                    "to_x": 270, "to_y": 500]))
        XCTAssertTrue(sent)
        let packet = try XCTUnwrap(hands.packets.first)
        XCTAssertEqual(packet["t"] as? String, "swipe")
        XCTAssertEqual(packet["y1"] as? Int, 10_000)
        XCTAssertEqual(packet["ms"] as? Int, 105)
        XCTAssertEqual(packet["y2"] as? Int, 4_273)
    }

    @MainActor
    func testAShortOneShotGestureFromTheBarKeepsItsOrdinaryShape() async throws {
        let (input, hands) = make()
        _ = await input.call("drag", params(["from_x": 270, "from_y": 1150,
                                             "to_x": 270, "to_y": 1000]))
        let packet = try XCTUnwrap(hands.packets.first)
        XCTAssertEqual(packet["y1"] as? Int, 9_829, "not long enough to be anchored")
        XCTAssertEqual(packet["ms"] as? Int, 250)
    }

    /// Taps and typing never take the bar path.
    @MainActor
    func testTapsAndTypingAreUnaffected() async {
        let (input, hands) = make()
        let tapped = await input.call("click", params(["x": 270, "y": 1150, "mouse_button": "left"]))
        XCTAssertTrue(tapped)
        XCTAssertEqual(hands.packets.last?["t"] as? String, "tap")
        XCTAssertEqual(hands.packets.last?["y"] as? Int, 9_829, "a tap is not a drag")

        let typed = await input.call("type_text", params(["text": "ok"]))
        XCTAssertTrue(typed)
        XCTAssertEqual(hands.packets.last?["t"] as? String, "type")
    }
}
