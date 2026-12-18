import AVFoundation
import CoreVideo
import XCTest
@testable import Joyride

/// The click guard, and the profile this client declares. All samples are
/// synthetic: no screen, no call, no board.
final class SceneGuardTests: XCTestCase {
    private let window = 1

    private func sample(_ level: UInt8, changedCells: Int = 0, to: UInt8 = 200) -> SceneSample {
        var cells = [UInt8](repeating: level, count: SceneSample.columns * SceneSample.rows)
        for index in 0..<min(changedCells, cells.count) { cells[index] = to }
        return SceneSample(cells: cells)
    }

    // MARK: - comparison

    func testChangeRatioCountsOnlyCellsThatActuallyMoved() {
        let flat = sample(100)
        XCTAssertEqual(flat.changed(comparedTo: flat), 0)
        // Ten of 288 cells is about 3.5 percent.
        let tiny = sample(100, changedCells: 10)
        XCTAssertEqual(tiny.changed(comparedTo: flat), 10.0 / 288.0, accuracy: 0.001)
        XCTAssertFalse(tiny.isBroadChange(from: flat))
        let broad = sample(200)
        XCTAssertEqual(broad.changed(comparedTo: flat), 1)
        XCTAssertTrue(broad.isBroadChange(from: flat))
    }

    func testAGridOfADifferentSizeCountsAsAChange() {
        let small = SceneSample(cells: [UInt8](repeating: 0, count: 8))
        XCTAssertEqual(small.changed(comparedTo: sample(0)), 1)
    }

    /// An unknown pixel format must disable the guard instead of reading memory
    /// with the wrong stride.
    func testAnUnsupportedPixelFormatIsRefusedRatherThanRead() throws {
        var pixel: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 32, 32, kCVPixelFormatType_32ARGB, nil, &pixel)
        XCTAssertEqual(status, kCVReturnSuccess)
        XCTAssertNil(SceneSample.read(try XCTUnwrap(pixel)))
    }

    func testAKnownFormatIsReadAtTheExpectedResolution() throws {
        for format in [kCVPixelFormatType_32BGRA,
                       kCVPixelFormatType_420YpCbCr8BiPlanarFullRange] {
            var pixel: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, 64, 64, format, nil, &pixel), kCVReturnSuccess)
            let read = try XCTUnwrap(SceneSample.read(try XCTUnwrap(pixel)), "\(format)")
            XCTAssertEqual(read.cells.count, SceneSample.columns * SceneSample.rows)
        }
    }

    // MARK: - the guard

    @MainActor
    private func make() -> (HandsInput, FakeHands, SceneFeed) {
        let hands = FakeHands()
        let feed = SceneFeed()
        let input = HandsInput(sender: hands, frame: { (width: 540, height: 1170) },
                               window: { self.window })
        input.scene = { feed.next() }
        return (input, hands, feed)
    }

    private func click(_ input: HandsInput, x: Int = 10, y: Int = 20) async -> Bool {
        await input.call("click", ["x": x, "y": y, "mouse_button": "left", "input_window": window])
    }

    /// The failure this exists for: a repeat at the same point after the screen
    /// changed must not land, and the kernel is told plainly that it did not.
    @MainActor
    func testARepeatedClickAfterABroadChangeIsRefusedWithoutAWrite() async {
        let (input, hands, feed) = make()
        feed.push(sample(100))
        let first = await click(input)
        XCTAssertTrue(first)
        XCTAssertEqual(hands.verbs, ["tap"])

        feed.push(sample(200))
        let refused = await click(input)
        XCTAssertFalse(refused)
        XCTAssertEqual(hands.verbs, ["tap"], "no second tap reached the board")
        XCTAssertEqual(input.tapsRefusedStale, 1)
    }

    /// A double click on a screen that is not changing is still a double click.
    @MainActor
    func testARepeatedClickOnAStaticScreenIsDelivered() async {
        let (input, hands, feed) = make()
        feed.push(sample(100))
        feed.push(sample(100))
        let delivered = await click(input)
        XCTAssertTrue(delivered)
        let delivered2 = await click(input)
        XCTAssertTrue(delivered2)
        XCTAssertEqual(hands.verbs, ["tap", "tap"])
    }

    /// A tiny animation is not a new screen.
    @MainActor
    func testARepeatedClickWithATinyAnimationIsDelivered() async {
        let (input, hands, feed) = make()
        feed.push(sample(100))
        feed.push(sample(100, changedCells: 12))
        let delivered3 = await click(input)
        XCTAssertTrue(delivered3)
        let delivered4 = await click(input)
        XCTAssertTrue(delivered4)
        XCTAssertEqual(hands.verbs, ["tap", "tap"])
    }

    /// Aiming somewhere else is always a fresh intent, whatever the screen did.
    @MainActor
    func testANewPointAfterABroadChangeIsDelivered() async {
        let (input, hands, feed) = make()
        feed.push(sample(100))
        let outcome = await click(input, x: 10)
        XCTAssertTrue(outcome)
        feed.push(sample(200))
        let outcome2 = await click(input, x: 400)
        XCTAssertTrue(outcome2)
        XCTAssertEqual(hands.verbs, ["tap", "tap"])
    }

    /// An aim taken on the screen as it is now permits reuse of the same point.
    @MainActor
    func testAnAimTakenAfterTheChangePermitsTheSamePoint() async {
        let (input, hands, feed) = make()
        feed.push(sample(100))          // the click that lands
        let delivered5 = await click(input)
        XCTAssertTrue(delivered5)
        feed.push(sample(200))          // the screen changes
        _ = await input.call("skydive_cursor", ["x": 10, "y": 20, "input_window": window])
        feed.push(sample(200))          // the agent aimed on the new screen
        let delivered6 = await click(input)
        XCTAssertTrue(delivered6)
        XCTAssertEqual(hands.verbs, ["tap", "tap"])
    }

    /// An aim that was taken before the change is not evidence about the new screen.
    @MainActor
    func testAnAimThatPredatesTheChangeDoesNotPermitReuse() async {
        let (input, hands, feed) = make()
        feed.push(sample(100))
        _ = await input.call("skydive_cursor", ["x": 10, "y": 20, "input_window": window])
        let delivered7 = await click(input)
        XCTAssertTrue(delivered7)
        feed.push(sample(200))          // changed after that aim
        let outcome3 = await click(input)
        XCTAssertFalse(outcome3)
        XCTAssertEqual(hands.verbs, ["tap"])
    }

    @MainActor
    func testRepeatedFramesDoNotAuthorizeAnotherTapWithoutAiming() async {
        let (input, hands, feed) = make()
        feed.push(sample(100))
        let first = await click(input)
        XCTAssertTrue(first)
        for _ in 0..<3 {
            feed.push(sample(200))
            let retried = await click(input)
            XCTAssertFalse(retried)
        }
        XCTAssertEqual(hands.verbs, ["tap"])
        XCTAssertEqual(input.tapsRefusedStale, 3)
    }

    #if DEBUG
    @MainActor
    func testGestureHistoryReportsDeliveryAndBoundsItsSize() async {
        let (input, hands, feed) = make()
        feed.push(sample(100))
        for _ in 0..<20 { _ = await click(input) }
        hands.replies = [.uncertain]
        _ = await input.call("drag", ["x": 25, "y": 35, "gesture_id": 1,
                                       "phase": "down", "input_window": window])
        XCTAssertEqual(input.gestures.count, 16)
        XCTAssertEqual(input.gestures.last?.kind, "pointer_down")
        XCTAssertEqual(input.gestures.last?.outcome, "unacknowledged")
    }
    #endif

    /// Dragging and typing change the screen by design, so they clear the guard.
    @MainActor
    func testDragAndTypingAreNeverBlockedByTheGuard() async {
        let (input, hands, feed) = make()
        feed.push(sample(100))
        let delivered9 = await click(input)
        XCTAssertTrue(delivered9)
        feed.push(sample(200))
        let dragged = await input.call("drag", ["x": 10, "y": 20, "gesture_id": 3,
                                                "phase": "down", "input_window": window])
        XCTAssertTrue(dragged)
        let outcome4 = await input.call("type_text", ["text": "hi", "input_window": window])
        XCTAssertTrue(outcome4)
        XCTAssertEqual(hands.verbs, ["tap", "pointer_down", "type"])
    }

    // MARK: - the declared profile

    /// No hotkey is advertised, so the service has no reason to ask for one.
    func testTheProfileAdvertisesNoSymbolicHotkeys() throws {
        let computer = try computer(SkydiveProfile.body(sdp: "s"))
        XCTAssertEqual(computer["keyboard"] as? [String: [String]],
                       ["keys": [], "symbolic_hotkeys": []])
        XCTAssertEqual(computer["platform"] as? String, "macos")
        XCTAssertEqual(computer["drawing"] as? [String: [String]], ["supported": []])
        XCTAssertEqual((computer["previews"] as? [Any])?.count, 0)
    }

    private func computer(_ body: [String: Any]) throws -> [String: Any] {
        let session = try XCTUnwrap(body["session"] as? [String: Any])
        return try XCTUnwrap(session["computer"] as? [String: Any])
    }

}

/// Feeds the click guard fixed observations, one per call.
@MainActor
final class SceneFeed {
    private var queue: [SceneSample] = []
    private var last: SceneSample?

    func push(_ sample: SceneSample) { queue.append(sample) }

    func next() -> SceneSample? {
        if queue.isEmpty { return last }
        let next = queue.removeFirst()
        last = next
        return next
    }
}
