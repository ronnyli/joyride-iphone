import XCTest
@testable import Joyride

/// Records the native side while the real upstream kernel runs in JavaScriptCore.
final class Recorder: @unchecked Sendable {
    struct Call {
        let method: String
        let params: [String: Any]
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _sent: [String] = []
    private var _activated = 0
    private var _outcomes: [KernelHost.Outcome] = []
    /// Reply for RPCs that upstream treats as `accepted`. `false` means "not accepted".
    var accept = true

    var calls: [Call] { lock.withLock { _calls } }
    var sent: [String] { lock.withLock { _sent } }
    var activated: Int { lock.withLock { _activated } }
    var outcomes: [KernelHost.Outcome] { lock.withLock { _outcomes } }

    var methods: [String] { calls.map(\.method) }

    func note(_ call: Call) { lock.withLock { _calls.append(call) } }
    func note(sent text: String) { lock.withLock { _sent.append(text) } }
    func note(activated: Void) { lock.withLock { _activated += 1 } }
    func note(outcome: KernelHost.Outcome) { lock.withLock { _outcomes.append(outcome) } }

    /// Command receipts the kernel put on the wire, in order.
    var results: [(id: String, status: String, code: String?)] {
        sent.compactMap { text -> [(String, String, String?)]? in
            guard let data = text.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["type"] as? String == "computer.command.results",
                  let rows = object["results"] as? [[String: Any]] else { return nil }
            return rows.map { ($0["command_id"] as? String ?? "", $0["status"] as? String ?? "",
                               $0["code"] as? String) }
        }.flatMap { $0 }
    }

    func params(of method: String) -> [[String: Any]] {
        calls.filter { $0.method == method }.map(\.params)
    }
}

/// One Live Voice session driven through the real kernel.
@MainActor
final class Lab {
    let host: KernelHost
    let recorder = Recorder()
    private var stamp: Int = 999
    private var window: Int = 1

    init() throws {
        guard let host = KernelHost() else {
            throw XCTSkip("the JS kernel is missing from this build")
        }
        self.host = host
        let recorder = self.recorder
        host.activate = { recorder.note(activated: ()) }
        host.end = { outcome in recorder.note(outcome: outcome) }
        host.sendMessage = { text in recorder.note(sent: text) }
        host.call = { method, params in
            recorder.note(Recorder.Call(method: method, params: params))
            // Upstream treats `false` as "not accepted": the input never landed.
            if ["skydive_cursor", "click", "drag", "press_key", "type_text"].contains(method) {
                return recorder.accept
            }
            return true
        }
    }

    func start(id: String = "session-1", task: String = "", ink: Bool = true) {
        host.start(id: id, task: task, ink: ink)
    }

    func deliver(_ json: String) { host.deliver(message: json) }

    func deliver(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        host.deliver(message: String(decoding: data, as: UTF8.self))
    }

    /// Publish one encoded picture and give the kernel a moment to consume it.
    func publish(width: Int = 540, height: Int = 1170) async {
        stamp += 1000
        host.deliverFrame([
            "input_window": window, "frame_id": stamp,
            "input_video_capture_ntp_ms": stamp, "width": width, "height": height,
        ])
        try? await Task.sleep(for: .milliseconds(60))
    }

    var currentStamp: Int { stamp }

    func rotate() { window += 1 }

    /// The service confirms a Live Voice session and capture starts.
    func open() async throws {
        start()
        deliver(#"{"type":"session.created","session":{"id":"session-1"}}"#)
        try await wait("capture to start") { self.recorder.activated == 1 }
        await publish()
    }

    func ready(_ id: String, _ command: [String: Any], stamp: Int? = nil) -> [[String: Any]] {
        [
            ["command_id": id, "op": "begin", "command_type": command["type"] as? String ?? ""],
            ["command_id": id, "op": "ready", "command": command,
             "input_video_capture_ntp_ms": stamp ?? currentStamp],
        ]
    }

    func batch(_ seq: Int, _ updates: [[String: Any]]) async {
        guard let data = try? JSONSerialization.data(withJSONObject: [
            "type": "computer.commands", "batch_seq": seq, "updates": updates,
        ]) else { return }
        deliver(String(decoding: data, as: UTF8.self))
        try? await Task.sleep(for: .milliseconds(120))
    }

    func wait(_ what: String, timeout: TimeInterval = 3, _ test: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if test() { return }
            try await Task.sleep(for: .milliseconds(15))
        }
        XCTFail("timed out waiting for \(what)")
        throw CancellationError()
    }
}

final class KernelHostTests: XCTestCase {
    @MainActor
    func testKernelLoadsFromTheBuildTimeBundle() throws {
        let kernel = try XCTUnwrap(KernelHost.resources(), "scripts/bundle-kernel.sh did not produce skydive.mjs")
        XCTAssertTrue(kernel.code.contains("function openSkydive"), "upstream android.mjs is in the bundle")
        XCTAssertTrue(kernel.code.contains("function typedSession"), "upstream session.mjs is in the bundle")
        XCTAssertTrue(kernel.code.contains("skydiveHoldMs"), "timing.json is inlined")
        XCTAssertFalse(kernel.code.contains("\nimport "), "no node imports survive the bundle")
        XCTAssertFalse(kernel.code.contains("\nexport "), "no module exports survive the bundle")
        _ = try XCTUnwrap(KernelHost(), "the bundled kernel must evaluate in JavaScriptCore")
    }

    @MainActor
    func testCaptureStartsOnlyAfterTheServiceConfirmsTheSession() async throws {
        let lab = try Lab()
        lab.start()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(lab.recorder.activated, 0, "nothing is captured before session.created")
        lab.deliver(#"{"type":"session.created","session":{"id":"session-1"}}"#)
        try await lab.wait("activate") { lab.recorder.activated == 1 }
        XCTAssertEqual(lab.recorder.activated, 1, "and exactly once")
    }

    @MainActor
    func testMoveThenClickReachesTheDongleAtPictureCoordinates() async throws {
        let lab = try Lab()
        try await lab.open()
        await lab.batch(0, lab.ready("m1", ["type": "computer.move",
                                            "x": ["absolute": 100], "y": ["absolute": 200]])
            + lab.ready("m2", ["type": "computer.click", "button": "left"]))

        let cursor = try XCTUnwrap(lab.recorder.params(of: "skydive_cursor").first)
        XCTAssertEqual(cursor["x"] as? Int, 100)
        XCTAssertEqual(cursor["y"] as? Int, 200)
        XCTAssertEqual(cursor["input_window"] as? Int, 1, "input is addressed to the picture's window")

        let click = try XCTUnwrap(lab.recorder.params(of: "click").first)
        XCTAssertEqual(click["x"] as? Int, 100)
        XCTAssertEqual(click["y"] as? Int, 200)
        XCTAssertEqual(click["mouse_button"] as? String, "left")

        XCTAssertEqual(lab.recorder.results.map(\.id), ["m1", "m2"])
        XCTAssertEqual(lab.recorder.results.map(\.status), ["succeeded", "succeeded"])
    }

    @MainActor
    func testSelectAllHoldPressReleaseThenReplacementTypesOnce() async throws {
        let lab = try Lab()
        try await lab.open()
        await lab.batch(1, lab.ready("h", ["type": "computer.hold", "key": "cmd"])
            + lab.ready("p", ["type": "computer.press", "key": "a"])
            + lab.ready("r", ["type": "computer.release", "key": "cmd"]))

        XCTAssertEqual(lab.recorder.params(of: "press_key").map { $0["key"] as? String }, ["ctrl+a"])
        // The modifier never leaves the kernel as its own RPC.
        XCTAssertEqual(lab.recorder.methods.filter { $0 == "press_key" }.count, 1)

        await lab.publish()
        await lab.batch(2, lab.ready("t", ["type": "computer.text", "text": "hello"]))

        let typed = lab.recorder.params(of: "type_text")
        XCTAssertEqual(typed.map { $0["text"] as? String }, ["hello"])
        XCTAssertEqual(lab.recorder.results.map(\.status), ["succeeded", "succeeded", "succeeded", "succeeded"])
    }

    @MainActor
    func testAPictureThatNeverExistedIsRefusedAndNothingIsReplayed() async throws {
        let lab = try Lab()
        try await lab.open()
        let before = lab.recorder.calls.count
        await lab.batch(3, lab.ready("s", ["type": "computer.click", "button": "left"], stamp: 7))

        XCTAssertEqual(lab.recorder.calls.count, before, "a stale picture never becomes input")
        XCTAssertEqual(lab.recorder.results.last?.id, "s")
        XCTAssertEqual(lab.recorder.results.last?.status, "skipped")
        XCTAssertEqual(lab.recorder.results.last?.code, "stale_context")
    }

    @MainActor
    func testANewInputWindowRetiresTheOldPicture() async throws {
        let lab = try Lab()
        try await lab.open()
        await lab.batch(0, lab.ready("m", ["type": "computer.move",
                                           "x": ["absolute": 10], "y": ["absolute": 20]]))
        let stale = lab.currentStamp
        lab.rotate()
        await lab.publish()
        let before = lab.recorder.calls.count
        await lab.batch(1, lab.ready("c", ["type": "computer.click", "button": "left"], stamp: stale))
        XCTAssertEqual(lab.recorder.calls.count, before, "the previous window's picture is gone")
        XCTAssertEqual(lab.recorder.results.last?.status, "skipped")
    }

    @MainActor
    func testADeniedSafetyHoldEndsTheCallWithoutInput() async throws {
        let lab = try Lab()
        try await lab.open()
        let before = lab.recorder.calls.count
        lab.deliver(#"{"type":"computer.safety.started","check_id":"c1"}"#)
        try? await Task.sleep(for: .milliseconds(50))
        lab.deliver(#"{"type":"computer.safety.finished","check_id":"c1","outcome":"denied"}"#)
        try await lab.wait("the call to end") { !lab.recorder.outcomes.isEmpty }

        XCTAssertEqual(lab.recorder.calls.count, before, "a refused safety check sends no input")
        XCTAssertEqual(lab.recorder.outcomes, [.failed])
    }

    @MainActor
    func testAnAllowedSafetyHoldLetsTheBatchRun() async throws {
        let lab = try Lab()
        try await lab.open()
        lab.deliver(#"{"type":"computer.safety.started","check_id":"c1"}"#)
        lab.deliver(#"{"type":"computer.safety.finished","check_id":"c1","outcome":"allowed"}"#)
        try? await Task.sleep(for: .milliseconds(60))
        await lab.batch(0, lab.ready("m", ["type": "computer.move",
                                           "x": ["absolute": 10], "y": ["absolute": 20]]))
        XCTAssertEqual(lab.recorder.methods, ["skydive_cursor"])
        XCTAssertEqual(lab.recorder.results.last?.status, "succeeded")
    }

    @MainActor
    func testALocalInterruptReleasesWithoutReplayingTheGesture() async throws {
        let lab = try Lab()
        try await lab.open()
        await lab.batch(0, lab.ready("m", ["type": "computer.move",
                                           "x": ["absolute": 30], "y": ["absolute": 40]]))
        // Wait for the move itself: a fixed sleep is a coin toss for whether the
        // kernel has finished its RPC round trip.
        try await lab.wait("the move to land") { lab.recorder.calls.count == 1 }
        let count = lab.recorder.calls.count
        lab.host.interrupt()
        try? await Task.sleep(for: .milliseconds(80))
        await lab.batch(1, lab.ready("c", ["type": "computer.click", "button": "left"]))
        XCTAssertEqual(lab.recorder.calls.count, count, "the interrupted picture is not reusable")
        XCTAssertEqual(lab.recorder.results.last?.status, "skipped")
    }

    @MainActor
    func testTheServiceClosingEndsTheCallOnce() async throws {
        let lab = try Lab()
        try await lab.open()
        lab.deliver(#"{"type":"closed","reason":"server_closed"}"#)
        try await lab.wait("endCall") { !lab.recorder.outcomes.isEmpty }
        XCTAssertEqual(lab.recorder.outcomes, [.finished])
    }

    @MainActor
    func testAMissingBatchSequenceEndsTheCallInsteadOfGuessing() async throws {
        let lab = try Lab()
        try await lab.open()
        await lab.batch(0, [])
        await lab.batch(5, [])
        try await lab.wait("the call to end") { !lab.recorder.outcomes.isEmpty }
        XCTAssertEqual(lab.recorder.outcomes, [.failed], "a gap in the batch sequence is fatal")
        XCTAssertTrue(lab.recorder.calls.isEmpty, "a malformed batch never becomes input")
    }

    @MainActor
    func testStopAndHangupAreTerminal() async throws {
        let lab = try Lab()
        try await lab.open()
        let stopsBefore = lab.recorder.sent.count
        await lab.batch(0, lab.ready("stop", ["type": "computer.stop"]))
        try await lab.wait("a receipt for stop") { lab.recorder.results.contains { $0.id == "stop" } }
        XCTAssertEqual(lab.recorder.results.first { $0.id == "stop" }?.status, "succeeded")
        XCTAssertGreaterThan(lab.recorder.sent.count, stopsBefore)
        XCTAssertEqual(lab.recorder.outcomes, [], "a voice stop ends the turn, not the app's session")
    }

    /// The native side answering `false` must reach the wire as "not delivered".
    /// Before this, a `nil` from the bridge was coerced to `true` and the kernel
    /// acknowledged input that never happened.
    @MainActor
    func testANativeRefusalIsNeverReportedAsSucceeded() async throws {
        let lab = try Lab()
        try await lab.open()
        // Aim first: upstream refuses a click that was never pointed at anything.
        await lab.batch(0, lab.ready("m", ["type": "computer.move",
                                           "x": ["absolute": 10], "y": ["absolute": 20]]))
        lab.recorder.accept = false
        await lab.batch(1, lab.ready("c", ["type": "computer.click", "button": "left"]))
        XCTAssertEqual(lab.recorder.results.last?.id, "c")
        XCTAssertEqual(lab.recorder.results.last?.status, "skipped")
    }

    @MainActor
    func testHangupEndsTheCall() async throws {
        let lab = try Lab()
        try await lab.open()
        await lab.batch(0, lab.ready("bye", ["type": "computer.hangup"]))
        try await lab.wait("hangup to end the call") { !lab.recorder.outcomes.isEmpty }
        XCTAssertEqual(lab.recorder.outcomes, [.finished])
    }

    /// The kernel's relative sleep is a host alarm, not a JS timer. If the alarm
    /// or its cancellation were missing, this batch would never complete.
    @MainActor
    func testARelativeSleepRunsOnTheHostAlarmAndThenExecutesTheNextCommand() async throws {
        let lab = try Lab()
        try await lab.open()
        let started = Date()
        await lab.batch(0, lab.ready("pause", ["type": "computer.sleep", "ms": 120]))
        try await lab.wait("the sleep receipt") { lab.recorder.results.contains { $0.id == "pause" } }
        XCTAssertEqual(lab.recorder.results.first { $0.id == "pause" }?.status, "succeeded")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.1, "the sleep actually waited")
        await lab.batch(1, lab.ready("m", ["type": "computer.move",
                                            "x": ["absolute": 5], "y": ["absolute": 6]]))
        XCTAssertEqual(lab.recorder.methods, ["skydive_cursor"], "the queue resumes after the alarm")
    }

    /// A sleep that is still running when the session interrupts is cancelled
    /// and reported as skipped, not waited out and then reported as succeeded.
    @MainActor
    func testASleepIsCancelledWhenTheSessionInterrupts() async throws {
        let lab = try Lab()
        try await lab.open()
        lab.deliver(["type": "computer.commands", "batch_seq": 0,
                     "updates": lab.ready("pause", ["type": "computer.sleep", "ms": 900])])
        try await Task.sleep(for: .milliseconds(120))
        let interrupted = Date()
        lab.host.interrupt()
        try await lab.wait("the sleep receipt") { !lab.recorder.results.isEmpty }
        XCTAssertEqual(lab.recorder.results.last?.status, "skipped")
        XCTAssertLessThan(Date().timeIntervalSince(interrupted), 0.6, "the wait was abandoned, not finished")
        XCTAssertTrue(lab.recorder.calls.isEmpty)
    }
}

extension KernelHostTests {
    @MainActor
    func testHomeTransitionSkipsSecondClickAndAcceptsNewAim() async throws {
        let lab = try Lab()
        let board = AnimatedBoard()
        let input = HandsInput(sender: board, frame: { (540, 1170) }, window: { 1 })
        input.scene = { board.scene }
        lab.host.call = { method, params in await input.call(method, params) }
        try await lab.open()

        let aim: [String: Any] = ["type": "computer.move", "x": ["absolute": 265], "y": ["absolute": 835]]
        let click: [String: Any] = ["type": "computer.click", "button": "left"]
        await lab.batch(0, lab.ready("aim", aim) + lab.ready("home", click) + lab.ready("repeat", click))
        try await lab.wait("Home receipts") { lab.recorder.results.count == 3 }
        XCTAssertEqual(board.verbs, ["tap"])
        XCTAssertEqual(lab.recorder.results.last?.status, "skipped")

        await lab.publish()
        await lab.batch(1, lab.ready("fresh", aim) + lab.ready("tapAgain", click))
        try await lab.wait("fresh aim receipts") { lab.recorder.results.count == 5 }
        XCTAssertEqual(board.verbs, ["tap", "tap"])
        XCTAssertEqual(lab.recorder.results.last?.status, "succeeded")
    }
}

/// The Home Screen appears while the first Bluetooth command is still in flight.
@MainActor
private final class AnimatedBoard: HandsSending {
    let isReady = true
    var verbs = [String]()
    var scene = SceneSample(cells: [UInt8](repeating: 28, count: 288))

    func send(_ command: [String: Any], timeout: Duration) async -> HandsDelivery {
        verbs.append(command["t"] as? String ?? "unknown")
        scene = SceneSample(cells: (0..<288).map { UInt8(120 + ($0 * 13 % 100)) })
        await Task.yield()
        return .sent
    }
}
