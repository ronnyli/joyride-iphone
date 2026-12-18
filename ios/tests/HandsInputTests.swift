import XCTest
@testable import Joyride

/// Records every packet Joyride Hands would receive, and answers like the firmware.
@MainActor
final class FakeHands: HandsSending {
    var isReady = true
    var didSend: (() -> Void)?
    var replies: [HandsDelivery] = []
    private(set) var packets: [[String: Any]] = []

    func send(_ command: [String: Any], timeout: Duration) async -> HandsDelivery {
        packets.append(command)
        didSend?()
        return replies.isEmpty ? .sent : replies.removeFirst()
    }

    var verbs: [String] { packets.compactMap { $0["t"] as? String } }
    func packet(_ index: Int) -> [String: Any] { packets[index] }
}

/// Drives the real `HandsInput` with a fake board. Nothing here re-implements the
/// mapping: every assertion is on the JSON the firmware would actually receive.
final class HandsInputTests: XCTestCase {
    private let window = 1

    @MainActor
    private func make(window: Int? = nil, ready: Bool = true) -> (HandsInput, FakeHands) {
        let hands = FakeHands()
        hands.isReady = ready
        let input = HandsInput(sender: hands,
                               frame: { (width: 540, height: 1170) },
                               window: { window ?? self.window })
        input.scene = { SceneSample(cells: [0]) }
        return (input, hands)
    }

    private func params(_ extra: [String: Any] = [:], window: Int = 1) -> [String: Any] {
        var value: [String: Any] = ["input_window": window, "stream_id": "s"]
        for (key, item) in extra { value[key] = item }
        return value
    }

    // MARK: - hover and click

    /// SkydiveGesture.kt: `"skydive_cursor" -> done(true)`. It moves an overlay and
    /// touches nothing, so an agent that only looks must not press the phone.
    @MainActor
    func testAMoveWithoutAClickSendsNoInputAtAll() async throws {
        let (input, hands) = make()
        let accepted = await input.call("skydive_cursor", params(["x": 270, "y": 585]))
        XCTAssertTrue(accepted)
        XCTAssertTrue(hands.packets.isEmpty, "a hover is not a gesture")
        XCTAssertEqual(input.cursor?.x, 5000)
        XCTAssertEqual(input.cursor?.y, 5000)
    }

    @MainActor
    func testLeftClickIsOneTapAtTheKernelsPoint() async throws {
        let (input, hands) = make()
        _ = await input.call("skydive_cursor", params(["x": 270, "y": 585]))
        let accepted = await input.call("click", params(["x": 270, "y": 585, "mouse_button": "left"]))
        XCTAssertTrue(accepted)
        XCTAssertEqual(hands.verbs, ["tap"], "one atomic press, never a held pointer")
        XCTAssertEqual(hands.packet(0)["x"] as? Int, 5000)
        XCTAssertEqual(hands.packet(0)["y"] as? Int, 5000)
        XCTAssertNil(hands.packet(0)["hold"], "a tap carries no hold")
    }

    @MainActor
    func testRightClickIsAFirmSixHundredMillisecondPress() async throws {
        let (input, hands) = make()
        let accepted = await input.call("click", params(["x": 54, "y": 117, "mouse_button": "right"]))
        XCTAssertTrue(accepted)
        XCTAssertEqual(hands.verbs, ["long_press"])
        XCTAssertEqual(hands.packet(0)["ms"] as? Int, 600, "inside the firmware's 450...3000 window")
        XCTAssertEqual(hands.packet(0)["x"] as? Int, 1000)
    }

    @MainActor
    func testAnUnknownButtonAndAPointOutsideThePictureAreRefused() async throws {
        let (input, hands) = make()
        let middle = await input.call("click", params(["x": 10, "y": 10, "mouse_button": "middle"]))
        let outside = await input.call("click", params(["x": 900, "y": 10, "mouse_button": "left"]))
        XCTAssertFalse(middle)
        XCTAssertFalse(outside)
        XCTAssertTrue(hands.packets.isEmpty)
    }

    // MARK: - stale input

    /// SkydiveForeground.kt: `if (p.optLong("input_window", -1) != generation) return done(false)`.
    @MainActor
    func testInputAddressedToARetiredWindowIsRefusedWithoutAWrite() async throws {
        let (input, hands) = make()
        let accepted = await input.call("click", params(["x": 10, "y": 10, "mouse_button": "left"], window: 9))
        XCTAssertFalse(accepted)
        XCTAssertTrue(hands.packets.isEmpty)

        // A missing window is stale too, exactly as Android defaults it to -1.
        let missing = await input.call("skydive_cursor", ["x": 1, "y": 1])
        XCTAssertFalse(missing)
    }

    @MainActor
    func testBeforeCaptureThereIsNoWindowAndNothingIsDelivered() async throws {
        let (input, hands) = make(window: -1)
        let accepted = await input.call("press_key", params(["key": "ctrl+a"]))
        XCTAssertFalse(accepted)
        XCTAssertTrue(hands.packets.isEmpty)
    }

    // MARK: - drag

    @MainActor
    func testAPhasedDragIsOneContactFromDownToUp() async throws {
        let (input, hands) = make()
        _ = await input.call("drag", params(["x": 100, "y": 200, "gesture_id": 7, "phase": "down"]))
        _ = await input.call("drag", params(["x": 300, "y": 400, "gesture_id": 7, "phase": "move"]))
        let released = await input.call("drag", params(["x": 300, "y": 400, "gesture_id": 7, "phase": "up"]))

        XCTAssertTrue(released)
        XCTAssertEqual(hands.verbs, ["pointer_down", "pointer_move", "pointer_up"])
        let hold = try XCTUnwrap(hands.packet(0)["hold"] as? UInt32)
        XCTAssertEqual(hold, 7, "the gesture id is the contact token")
        XCTAssertEqual(hands.packet(1)["hold"] as? UInt32, hold)
        XCTAssertEqual(hands.packet(2)["hold"] as? UInt32, hold)
        XCTAssertEqual(hands.packet(1)["ms"] as? Int, 250, "the firmware refuses a glide without ms")
    }

    @MainActor
    func testAMoveWithNoContactOrTheWrongGestureIdIsRefused() async throws {
        let (input, hands) = make()
        let orphan = await input.call("drag", params(["x": 1, "y": 1, "gesture_id": 3, "phase": "move"]))
        XCTAssertFalse(orphan)

        _ = await input.call("drag", params(["x": 100, "y": 200, "gesture_id": 3, "phase": "down"]))
        let wrongID = await input.call("drag", params(["x": 30, "y": 40, "gesture_id": 4, "phase": "move"]))
        XCTAssertFalse(wrongID)
        XCTAssertEqual(hands.verbs, ["pointer_down"], "no move was sent for a different gesture")
    }

    @MainActor
    func testADownReusesNoOldGestureAndNoSecondContact() async throws {
        let (input, hands) = make()
        _ = await input.call("drag", params(["x": 10, "y": 10, "gesture_id": 5, "phase": "down"]))
        let second = await input.call("drag", params(["x": 20, "y": 20, "gesture_id": 6, "phase": "down"]))
        XCTAssertFalse(second, "one contact at a time")
        _ = await input.call("drag", params(["x": 10, "y": 10, "gesture_id": 5, "phase": "up"]))

        let reused = await input.call("drag", params(["x": 10, "y": 10, "gesture_id": 5, "phase": "down"]))
        XCTAssertFalse(reused, "a gesture id is used once")
        XCTAssertEqual(hands.verbs, ["pointer_down", "pointer_up"])
    }

    @MainActor
    func testAReleaseAwayFromTheContactStillLiftsThePointerAndReportsFailure() async throws {
        let (input, hands) = make()
        _ = await input.call("drag", params(["x": 100, "y": 200, "gesture_id": 2, "phase": "down"]))
        let released = await input.call("drag", params(["x": 500, "y": 900, "gesture_id": 2, "phase": "up"]))
        XCTAssertFalse(released, "Android refuses a release that is not on the contact")
        XCTAssertEqual(hands.verbs.last, "pointer_up", "but a stuck pointer is worse than a skipped command")
    }

    @MainActor
    func testACancelledDragOnlyLiftsAndIsHarmlessWhenNothingIsHeld() async throws {
        let (input, hands) = make()
        let val1 = await input.call("drag", params(["phase": "cancel"]))
        XCTAssertTrue(val1)

        _ = await input.call("drag", params(["x": 100, "y": 200, "gesture_id": 2, "phase": "down"]))
        let val2 = await input.call("drag", params(["phase": "cancel"]))
        XCTAssertTrue(val2)
        XCTAssertEqual(hands.verbs, ["pointer_down", "pointer_up"])
    }

    @MainActor
    func testATeardownLiftsAnOutstandingContact() async throws {
        let (input, hands) = make()
        _ = await input.call("drag", params(["x": 100, "y": 200, "gesture_id": 9, "phase": "down"]))
        await input.releaseContact()
        XCTAssertEqual(hands.verbs, ["pointer_down", "pointer_up"])
        XCTAssertEqual(hands.packet(1)["hold"] as? UInt32, 9)

        let before = hands.packets.count
        await input.releaseContact()
        XCTAssertEqual(hands.packets.count, before, "nothing held, nothing sent")
    }

    /// android.mjs sends `from_x/from_y/to_x/to_y` for a scroll, with no
    /// `pointer_drag`. The firmware's own two point swipe is the whole gesture.
    @MainActor
    func testAScrollBecomesOneSwipeWithTheFirmwareWireFields() async throws {
        let (input, hands) = make()
        let accepted = await input.call("drag", params([
            "from_x": 270, "from_y": 900, "to_x": 270, "to_y": 300,
        ]))
        XCTAssertTrue(accepted)
        XCTAssertEqual(hands.verbs, ["swipe"])
        let packet = hands.packet(0)
        XCTAssertEqual(packet["x1"] as? Int, 5000)
        XCTAssertEqual(packet["y1"] as? Int, 7692)
        XCTAssertEqual(packet["x2"] as? Int, 5000)
        XCTAssertEqual(packet["y2"] as? Int, 2564)
        XCTAssertEqual(packet["ms"] as? Int, 250)
    }

    @MainActor
    func testAPointerDragIsOneAtomicPathWithEveryRequiredField() async throws {
        let (input, hands) = make()
        let accepted = await input.call("drag", params([
            "from_x": 100, "from_y": 200, "to_x": 300, "to_y": 400, "pointer_drag": true,
        ]))
        XCTAssertTrue(accepted)
        XCTAssertEqual(hands.verbs, ["drag"])
        let packet = hands.packet(0)
        let path = try XCTUnwrap(packet["path"] as? [[Int]])
        XCTAssertEqual(path.count, 2)
        XCTAssertEqual(packet["ms"] as? Int, 200)
        XCTAssertEqual(packet["before"] as? Int, 0)
        XCTAssertEqual(packet["after"] as? Int, 0)
        XCTAssertNil(packet["hold"], "the firmware balances this contact inside the one write")
    }

    // MARK: - keyboard

    @MainActor
    func testEditorKeysUseTheAllowlistAndNeverASystemShortcut() async throws {
        let (input, hands) = make()
        for key in ["ctrl+a", "ctrl+shift+z", "ctrl+shift+Left", "ctrl+Home", "BackSpace"] {
        let val3 = await input.call("press_key", params(["key": key]))
        XCTAssertTrue(val3)
        }
        XCTAssertEqual(hands.verbs, Array(repeating: "editor_key", count: 5))
        XCTAssertEqual(hands.packets.compactMap { $0["s"] as? String },
                       ["ctrl+a", "ctrl+shift+z", "ctrl+shift+Left", "ctrl+Home", "BackSpace"])
    }

    @MainActor
    func testAKeyOutsideTheContractIsRefused() async throws {
        let (input, hands) = make()
        for key in ["ctrl+q", "Escape", "F5", "cmd+a", "ctrl +a", ""] {
            let refused = await input.call("press_key", params(["key": key]))
            XCTAssertFalse(refused, key)
        }
        XCTAssertTrue(hands.verbs.isEmpty, "nothing reached Joyride Hands")
    }

    /// Nothing advertises the Spotlight hotkey any more, so a request for it is
    /// refused here and never becomes a board command.
    @MainActor
    func testAnUnsolicitedSpotlightRequestIsRefusedWithoutABoardWrite() async throws {
        let (input, hands) = make()
        let refused = await input.call("press_key", params(["key": "spotlight"]))
        XCTAssertFalse(refused)
        XCTAssertTrue(hands.packets.isEmpty, "no button press was sent")
        XCTAssertFalse(HandsInput.keys.contains("spotlight"), "and it is not part of the contract")
    }

    /// Typing is the only way Joyride Hands can send a plain character or an editing
    /// key, because the flashed `editor_key` allowlist carries neither.
    @MainActor
    func testPrintableKeysReturnTabAndSpaceGoThroughType() async throws {
        let (input, hands) = make()
        for key in ["a", "Z", "7", "Return", "Enter", "Tab", "space"] {
        let val6 = await input.call("press_key", params(["key": key]))
        XCTAssertTrue(val6)
        }
        XCTAssertEqual(hands.verbs, Array(repeating: "type", count: 7))
        XCTAssertEqual(hands.packets.compactMap { $0["s"] as? String },
                       ["a", "Z", "7", "\n", "\n", "\t", " "])
    }

    @MainActor
    func testTypingIsChunkedWithoutLosingTextAndNonAsciiIsRefused() async throws {
        let (input, hands) = make()
        let value = String(repeating: "a", count: 400)
        let val7 = await input.call("type_text", params(["text": value]))
        XCTAssertTrue(val7)
        XCTAssertEqual(hands.packets.count, 3)
        XCTAssertEqual(hands.packets.compactMap { $0["s"] as? String }.joined(), value)

        let before = hands.packets.count
        let val8 = await input.call("type_text", params(["text": "héllo"]))
        XCTAssertFalse(val8)
        XCTAssertEqual(hands.packets.count, before)
    }

    // MARK: - refusals and identity

    @MainActor
    func testEveryVoiceReachingTheDongleCarriesAnIDForItsAck() async throws {
        let (input, hands) = make()
        _ = await input.call("click", params(["x": 10, "y": 10, "mouse_button": "left"]))
        _ = await input.call("press_key", params(["key": "ctrl+a"]))
        _ = await input.call("type_text", params(["text": "ok"]))
        XCTAssertFalse(hands.packets.isEmpty)
        for packet in hands.packets {
            XCTAssertNotNil(packet["id"] as? UInt32, "no id means no ack can ever match")
        }
    }

    @MainActor
    func testARefusedOrUnacknowledgedWriteIsNeverReportedAsDelivered() async throws {
        let (input, hands) = make()
        hands.replies = [.refused("pointer_unavailable")]
        let val9 = await input.call("click", params(["x": 10, "y": 10, "mouse_button": "left"]))
        XCTAssertFalse(val9)

        hands.replies = [.uncertain]
        let val10 = await input.call("press_key", params(["key": "Delete"]))
        XCTAssertFalse(val10)

        hands.replies = [.sent, .uncertain]
        let val11 = await input.call("type_text", params(["text": String(repeating: "x", count: 300)]))
        XCTAssertFalse(val11)
    }

    @MainActor
    func testWithoutTheDongleEveryInputPathFailsClosed() async throws {
        let (input, hands) = make(ready: false)
        let val12 = await input.call("click", params(["x": 10, "y": 10, "mouse_button": "left"]))
        XCTAssertFalse(val12)
        let val13 = await input.call("press_key", params(["key": "ctrl+a"]))
        XCTAssertFalse(val13)
        let val14 = await input.call("type_text", params(["text": "hi"]))
        XCTAssertFalse(val14)
        let val15 = await input.call("drag", params(["x": 1, "y": 1, "gesture_id": 1, "phase": "down"]))
        XCTAssertFalse(val15)
        XCTAssertTrue(hands.packets.isEmpty)
    }

    @MainActor
    func testTheKernelNeverGetsASuccessForAMethodThisDeviceDoesNotDo() async throws {
        let (input, hands) = make()
        // skydive_scroll is only offered to a background viewer upstream.
        let val16 = await input.call("skydive_scroll", params(["x": 1, "y": 1, "dx": 0, "dy": 40]))
        XCTAssertFalse(val16)
        let val17 = await input.call("computer.confirm", params())
        XCTAssertFalse(val17)
        XCTAssertTrue(hands.packets.isEmpty)
    }

    // MARK: - output only

    @MainActor
    func testALabelIsLocalAndUnverifiedSelectionBlocksEditing() async throws {
        var label: String?
        let hands = FakeHands()
        let input = HandsInput(sender: hands, frame: { (540, 1170) }, window: { self.window },
                               onLabel: { label = $0 })
        let val18 = await input.call("skydive_label", params(["text": "Opening Settings"]))
        XCTAssertTrue(val18)
        XCTAssertEqual(label, "Opening Settings")
        XCTAssertTrue(hands.packets.isEmpty)

        let verified = await input.call("press_key", params([
            "key": "BackSpace", "require_selection": true, "after_delete": true,
        ]))
        XCTAssertFalse(verified)
        XCTAssertEqual(input.unverifiedSelections, 1)
        XCTAssertTrue(hands.packets.isEmpty)
    }

    @MainActor
    func testTheIDIsInTheBytesAndMatchesTheAckItWaitsFor() throws {
        let encoded = try XCTUnwrap(HandsPacket.encode(["t": "type", "s": "hi"], limit: 512))
        let decoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded.data) as? [String: Any])
        XCTAssertEqual((decoded["id"] as? NSNumber)?.uint32Value, encoded.id)
        XCTAssertEqual(decoded["t"] as? String, "type")
        XCTAssertNotEqual(encoded.id, 0)

        // Too large for one write is refused rather than truncated.
        XCTAssertNil(HandsPacket.encode(["t": "type", "s": String(repeating: "x", count: 400)], limit: 128))
    }
}

extension HandsInputTests {
    @MainActor
    func testInvalidationDuringTypingCannotResumeTheOldRequest() async {
        let (input, hands) = make()
        hands.didSend = { [weak input] in
            input?.invalidate()
            input?.resume()
        }
        let sent = await input.call("type_text", params(["text": String(repeating: "a", count: 361)]))
        XCTAssertFalse(sent)
        XCTAssertEqual(hands.verbs, ["type"])
    }

    @MainActor
    func testUnverifiedEditsAndMissingPictureCauseZeroWrites() async {
        let (input, hands) = make()
        for text in ["draft\nnext", "draft\tfield"] {
            let ok = await input.call("type_text", params(["text": text]))
            XCTAssertFalse(ok)
        }
        let replacement = await input.call("type_text", params(["text": "draft", "require_selection": true]))
        XCTAssertFalse(replacement)
        input.scene = { nil }
        let click = await input.call("click", params(["x": 12, "y": 14]))
        XCTAssertFalse(click)
        XCTAssertTrue(hands.packets.isEmpty)
    }
}

extension HandsInputTests {
    func testBoardProofAndReplayProtection() throws {
        let proof = Data([0x00,0x00,0x00,0x01,0x39,0xbe,0xe1,0xc2,0xf2,0x5d,0x9b,0x33,0x48,0xb7,0xfd,0x14,0xec,0x6f,0x5c,0xb6,0xfb,0x91,0xca,0xa1,0xdd])
        let expected = Data([0x00,0x00,0x00,0x01,0x99,0x35,0x85,0xdb,0x97,0x3b,0x43,0x39,0x6b,0x9d,0x2f,0x4a,0xf5,0xe7,0xd6,0xf5,0xe2])
        var link = BoardChannel(secret: Data(0..<32), phone: Data(32..<48), board: Data(48..<64))
        var damaged = proof
        damaged[4] ^= 1
        XCTAssertNil(link.open(damaged))
        XCTAssertEqual(link.open(proof), Data("board".utf8))
        XCTAssertNil(link.open(proof))
        XCTAssertEqual(link.seal(Data([1])), expected)
        var other = BoardChannel(secret: Data(1...32), phone: Data(32..<48), board: Data(48..<64))
        XCTAssertNil(other.open(proof))
    }
}

extension HandsInputTests {
    func testBoardRecoveryAfterUnlockAndDuringHandshake() {
        func next(_ unlocked: Bool, attached: Bool, ready: Bool = false,
                  scanning: Bool = true, powered: Bool = true) -> BoardRecovery {
            BoardRecovery.action(scanning: scanning, powered: powered, unlocked: unlocked,
                                 ready: ready, attached: attached)
        }
        XCTAssertEqual(next(false, attached: false), .wait)
        XCTAssertEqual(next(true, attached: false), .discover)
        XCTAssertEqual(next(true, attached: true), .restart)
        XCTAssertEqual(next(true, attached: true, ready: true), .wait)
        XCTAssertEqual(next(true, attached: false, scanning: false), .wait)
        XCTAssertEqual(next(true, attached: false, powered: false), .wait)
    }
}
