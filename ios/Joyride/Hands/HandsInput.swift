import AVFoundation
import CoreBluetooth
import Foundation

enum HandsDelivery: Equatable {
    /// Joyride Hands acknowledged this exact command.
    case sent
    /// Joyride Hands answered and refused. `reason` is its own word for it.
    case refused(String)
    /// No acknowledgement: the command may or may not have landed.
    case uncertain
}

/// What a native call actually did. `noop` is a real answer, not a success: the
/// kernel asked for something that needs no input (a hover on a touch screen).
enum HandsOutcome {
    case delivered
    case noop
    case refused
}

/// The Joyride Hands command channel. One implementation talks Bluetooth; tests use a
/// recorder and see exactly the JSON the firmware will receive.
@MainActor
protocol HandsSending: AnyObject {
    var isReady: Bool { get }
    func send(_ command: [String: Any], timeout: Duration) async -> HandsDelivery
}

/// The kernel's native RPC surface, translated for an iPhone.
///
/// This mirrors the Android device side instead of inventing a gesture model:
/// `SkydiveForeground.kt` rejects input addressed to a retired window,
/// `SkydiveGesture.kt` treats `skydive_cursor` as an overlay move with no touch,
/// a left click as one short press, a right click as a 600 ms press, and a phased
/// drag as contact → move → release on one gesture id. On iOS the overlay is the
/// board's own pointer, so a hover writes nothing at all.
@MainActor
final class HandsInput {
    var sender: HandsSending?
    private var revision: UInt64 = 0
    private var revoked = false

    func invalidate() {
        revision &+= 1
        revoked = true
        pointerSerial += 1
        liftSerial += 1
        pointerInFlight?.cancel()
        liftTask?.cancel()
        pointerInFlight = nil
        liftTask = nil
        forgetClickHistory()
        cursor = nil
        contact = nil
        pendingHold = nil
    }

    func resume() { revoked = false }

    /// The picture the kernel is addressing, in pixels.
    var frame: () -> (width: Int, height: Int)
    /// The live capture generation. Input addressed to another one is stale.
    var window: () -> Int
    /// Labels and ink are drawn by this app, never typed or clicked.
    var onLabel: (String) -> Void
    var onInk: (_ points: [Int], _ color: String, _ width: Double, _ text: String?) -> Void
    var onInkClear: () -> Void
    /// Counts only, for the local diagnostic. Never the command itself.
    var onOutcome: (_ method: String, _ outcome: HandsOutcome) -> Void
    /// The live screen, for the click guard. Supplied by the capture, read only
    /// when a click needs it, never stored beyond that click.
    var scene: () -> SceneSample? = { nil }
    /// Bounded, debug-only gesture trail. Ratios and outcomes, never a coordinate.
    private(set) var gestures: [GestureEvent] = []
    private(set) var tapsDelivered = 0
    private(set) var tapsRefusedStale = 0

    /// One gesture outcome. `t` is milliseconds since the call started, `scene` is the
    /// percent of sampled cells that differ from the comparison point.
    struct GestureEvent: Equatable {
        /// Milliseconds since the call started.
        let t: Int
        let kind: String
        let outcome: String
        let scene: Int
        let repeated: Bool
        let ms: Int
    }

    /// A pointer command Joyride Hands acknowledged: the normalized packet and the
    /// monotonic instant it was sent. Failed and keyboard commands never arrive.
    var onSent: (_ packet: [String: Any], _ at: Double) -> Void
    /// Commands that arrived with `require_selection`, which iOS cannot verify.
    private(set) var unverifiedSelections = 0

    /// Where the kernel last pointed. Addresses the following click; nothing more.
    private(set) var cursor: (x: Int, y: Int)?
    /// A phased drag: the only thing that may hold the pointer down.
    private struct Contact {
        let gesture: Int
        let hold: UInt32
        /// The point the agent asked for, kept as-is for same-point checks and for
        /// comparing a release. The press itself may be anchored below it.
        var point: (x: Int, y: Int)
        /// The press was anchored on the Home edge because it began in the bar.
        var anchored = false
        /// The one fast upward move has been used.
        var kicked = false
    }
    private var contact: Contact?
    private var lastGesture = 0
    /// Click guard state. `baseline` is the screen sampled before the last
    /// delivered tap, because the tap itself animates the screen for a moment.
    private var lastClick: (x: Int, y: Int)?
    private var baseline: SceneSample?
    /// An aim arrived after the last click, and the screen it was seen on.
    private var aimScene: SceneSample?
    private let started = ProcessInfo.processInfo.systemUptime
    /// One write at a time, in the order the kernel asked. Without this a release
    /// that arrives during a move is refused by the link and the contact is lost.
    /// The pointer command currently out on the link, if any.
    private var pointerInFlight: Task<Bool, Never>?
    private var pointerSerial = 0
    /// The token of a press that is still being sent.
    private var pendingHold: UInt32?
    /// The lift currently in progress. Two callers share one result rather than
    /// one of them returning before the phone confirmed the release.
    private var liftTask: Task<Bool, Never>?
    private var liftSerial = 0

    init(sender: HandsSending? = nil,
         frame: @escaping () -> (width: Int, height: Int),
         window: @escaping () -> Int = { -1 },
         onLabel: @escaping (String) -> Void = { _ in },
         onInk: @escaping ([Int], String, Double, String?) -> Void = { _, _, _, _ in },
         onInkClear: @escaping () -> Void = {},
         onOutcome: @escaping (String, HandsOutcome) -> Void = { _, _ in },
         onSent: @escaping ([String: Any], Double) -> Void = { _, _ in }) {
        self.sender = sender
        self.frame = frame
        self.window = window
        self.onLabel = onLabel
        self.onInk = onInk
        self.onInkClear = onInkClear
        self.onOutcome = onOutcome
        self.onSent = onSent
    }

    /// `false` means the kernel must not report this command as delivered.
    /// There is no third state: an unhandled method is a refusal, never a pass.
    func call(_ method: String, _ params: [String: Any]) async -> Bool {
        switch method {
        case "skydive_cursor":
            return await hover(params)
        case "click":
            return await click(params)
        case "drag":
            return await drag(params)
        case "press_key":
            return await press(params)
        case "type_text":
            return await text(params)
        case "skydive_label":
            return label(params)
        case "skydive_ink":
            return ink(params)
        case "skydive_audio":
            // Audio is the WebRTC track. Joyride Hands has nothing to do here.
            return true
        default:
            // Includes skydive_scroll, which is only offered to a background
            // viewer: a foreground client gets a swipe-shaped `drag` instead.
            return refuse(method)
        }
    }

    /// A cancelled or failed call must never leave the pointer pressed. It waits
    /// for the pointer command already out on the link and keeps the contact if the
    /// lift does not land, so a later attempt can still lift that same token.
    func releaseContact() async {
        guard contact != nil || pendingHold != nil else { return }
        let lift = startLift { [weak self] in
            guard let self else { return false }
            await self.awaitPointerCommand()
            guard let current = self.contact else {
                // The press never landed, so nothing is pressed on the phone.
                self.pendingHold = nil
                return true
            }
            let lifted = await self.write(["t": "pointer_up", "hold": current.hold], timeout: 2_000)
            if lifted { self.contact = nil; self.pendingHold = nil }
            self.note("release", lifted ? "sent" : "failed", nil, false, 0)
            return lifted
        }
        _ = await lift.value
    }

    /// One pointer command at a time. The contact token is recorded before the
    /// press is awaited, so a lift that arrives during the press can still name it.
    private func startPointer(_ command: [String: Any], timeout: Int,
                              then update: @escaping () -> Void) -> Task<Bool, Never> {
        pointerSerial += 1
        let serial = pointerSerial
        let initial = revision
        let task = Task { [weak self] () -> Bool in
            guard let self, self.revision == initial else { return false }
            let sent = await self.write(command, timeout: timeout)
            if self.pointerSerial == serial {
                if sent { update() }
                self.pointerInFlight = nil
            }
            return sent
        }
        pointerInFlight = task
        return task
    }

    /// Starts the lift, or hands back the one already running: overlapping callers
    /// all await the same confirmation.
    private func startLift(_ body: @escaping () async -> Bool) -> Task<Bool, Never> {
        if let liftTask { return liftTask }
        liftSerial += 1
        let serial = liftSerial
        let task = Task { [weak self] () -> Bool in
            let lifted = await body()
            if self?.liftSerial == serial { self?.liftTask = nil }
            return lifted
        }
        liftTask = task
        return task
    }

    /// Waits for the pointer command ahead of a lift. `gesture` scopes it to this
    /// contact, so a lift never waits on another gesture's move. The wait is
    /// bounded by the write's own timeout inside HandsBridge.
    private func awaitPointerCommand(gesture: Int? = nil) async {
        guard let task = pointerInFlight else { return }
        if let gesture, lastGesture != gesture { return }
        _ = await task.value
    }

    /// Anything else offered while a pointer command is out would be refused by
    /// the link, so it is refused here instead, truthfully.
    private var pointerBusy: Bool { pointerInFlight != nil || liftTask != nil }

    // MARK: - pointer

    /// `SkydiveGesture.kt`: `"skydive_cursor" -> done(true)` — an overlay move.
    /// A touch screen has no hover, so this records the point and sends nothing.
    private func hover(_ params: [String: Any]) async -> Bool {
        guard fresh(params) else { return false }
        guard let point = resolve(params, frame()) else { return refuse("skydive_cursor") }
        cursor = point
        aimScene = scene()
        note("aim", "ok", aimScene, false, 0)
        onOutcome("skydive_cursor", .noop)
        return true
    }

    /// Left is one short press and right a 600 ms press at the kernel's point.
    /// The firmware's `tap` and `long_press` press and release atomically, so
    /// neither can leave a held button behind.
    private func click(_ params: [String: Any]) async -> Bool {
        guard fresh(params) else { return false }
        guard !pointerBusy else { return refuse("busy") }
        guard contact == nil else { return refuse("click") }
        guard let point = resolve(params, frame()) else { return refuse("click") }
        cursor = point
        // Sampled before the tap is written, for every click: the tap animates the
        // screen, so a sample taken afterwards would describe the animation.
        guard let before = scene() else { return refuse("no_picture") }
        let repeated = lastClick.map { $0.x == point.x && $0.y == point.y } ?? false
        if repeated {
            let live = before
            let ratio = baseline.map { live.changed(comparedTo: $0) } ?? 0
            // An aim taken on the screen as it is now permits deliberate reuse,
            // even at the same point. An aim that predates the change does not.
            let aimedFreshly = aimScene.map { !live.isBroadChange(from: $0) } ?? false
            if ratio > SceneSample.broadChangeThreshold, !aimedFreshly {
                // No exceptions: until a fresh aim arrives, every repeat at this
                // point is refused. The point is kept so the next attempt is judged
                // the same way.
                tapsRefusedStale += 1
                note("click", "refused_stale", live, repeated, 0, comparedTo: baseline)
                onOutcome("click", .refused)
                return false
            }
        }
        let started = ProcessInfo.processInfo.systemUptime
        switch params["mouse_button"] as? String ?? "left" {
        case "left":
            let delivered = await write(["t": "tap", "x": point.x, "y": point.y],
                                        timeout: 4_000)
            return settle(delivered, before, point, started)
        case "right":
            // 600 ms is inside the firmware's 450...3000 ms long-press window.
            let delivered = await write(["t": "long_press", "x": point.x, "y": point.y, "ms": 600],
                                        timeout: 5_000)
            return settle(delivered, before, point, started)
        default:
            return refuse("click")
        }
    }

    /// Records the outcome of a click and, when it landed, the screen it was aimed
    /// at so the next click can be compared against it.
    private func settle(_ delivered: Bool, _ before: SceneSample?,
                        _ point: (x: Int, y: Int), _ started: Double) -> Bool {
        let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1_000)
        let repeated = lastClick.map { $0.x == point.x && $0.y == point.y } ?? false
        // Judged against the baseline this click was compared with, before that
        // baseline is replaced, otherwise a delivered click always reports 0.
        note("click", delivered ? "delivered" : "failed", before, repeated, ms,
             comparedTo: baseline)
        if delivered {
            baseline = before
            lastClick = point
            aimScene = nil
            tapsDelivered += 1
        }
        return delivered
    }

    /// Bounded trail of the last gestures of this call. Debug builds only.
    private func note(_ kind: String, _ outcome: String, _ sample: SceneSample?,
                      _ repeated: Bool, _ ms: Int, comparedTo reference: SceneSample? = nil) {
        #if DEBUG
        let ratio: Int
        if let sample, let reference { ratio = Int(sample.changed(comparedTo: reference) * 100) }
        else { ratio = 0 }
        gestures.append(GestureEvent(
            t: Int((ProcessInfo.processInfo.systemUptime - started) * 1_000),
            kind: kind, outcome: outcome, scene: ratio, repeated: repeated, ms: ms))
        if gestures.count > 16 { gestures.removeFirst(gestures.count - 16) }
        #endif
    }

    /// Any other input changes the screen, so the click guard starts again.
    private func forgetClickHistory() {
        lastClick = nil
        baseline = nil
        aimScene = nil
    }

    /// Phased (`x`, `y`, `gesture_id`, `phase`) versus one-shot
    /// (`x`/`from_x` … `to_x`, `to_y`) drags, exactly as android.mjs emits them.
    private func drag(_ params: [String: Any]) async -> Bool {
        guard fresh(params) else { return false }
        let size = frame()
        switch params["phase"] as? String ?? "" {
        case "down":
            guard contact == nil, !pointerBusy else { return refuse("drag") }
            guard let gesture = int(params["gesture_id"]), gesture > lastGesture,
                  let hold = UInt32(exactly: gesture),
                  hold != pendingHold, hold != contact?.hold,
                  let point = resolve(params, size) else { return refuse("drag") }
            lastGesture = gesture
            forgetClickHistory()
            // Recorded before the press is awaited, so a lift that arrives while
            // the press is still out can name this token.
            pendingHold = hold
            // A press in the bar is anchored on the edge, so the upward move it is
            // about to make starts where iOS expects it to.
            let anchored = Self.inHomeBar(point)
            let downY = anchored ? 10_000 : point.y
            let press = startPointer(["t": "pointer_down", "x": point.x, "y": downY,
                                      "hold": hold], timeout: 4_000) { [weak self] in
                self?.contact = Contact(gesture: gesture, hold: hold, point: point,
                                        anchored: anchored)
            }
            let sent = await press.value
            if !sent { pendingHold = nil }
            return sent
        case "move":
            guard !pointerBusy else { return refuse("drag") }
            guard let current = contact, let gesture = int(params["gesture_id"]),
                  gesture == current.gesture, let point = resolve(params, size) else {
                return refuse("drag")
            }
            // Android answers a repeated point without dispatching a stroke.
            if point == current.point {
                onOutcome("drag", .noop)
                return true
            }
            let kick = current.anchored && !current.kicked
                && Self.isLongUpward(from: current.point, to: point)
            let slide = startPointer(["t": "pointer_move", "x": point.x, "y": point.y,
                                      "ms": kick ? Self.homeBarMoveMs : Self.glideMs,
                                      "hold": current.hold], timeout: 4_000) { [weak self] in
                self?.contact?.point = point
                if kick { self?.contact?.kicked = true }
            }
            return await slide.value
        case "up":
            // The press may still be on its way, so the gesture is checked against
            // what was recorded rather than against a contact that may not exist yet.
            guard let gesture = int(params["gesture_id"]), gesture == lastGesture,
                  contact != nil || pendingHold != nil else { return refuse("drag") }
            // Android refuses a release that is not on the contact point. Lift it
            // anyway — a stuck pointer is worse than a skipped command — and say
            // truthfully that this was not the release that was asked for.
            let target = resolve(params, size)
            let lift = startLift { [weak self] () -> Bool in
                guard let self else { return false }
                // Follow the press or move this gesture already has on the link, so
                // the release is not refused as an overlap and sees the moved point.
                await self.awaitPointerCommand(gesture: gesture)
                guard let live = self.contact else {
                    // The press never landed: nothing is pressed on the phone.
                    self.pendingHold = nil
                    return false
                }
                let matched = target.map { $0 == live.point } ?? false
                let lifted = await self.write(["t": "pointer_up", "hold": live.hold], timeout: 4_000)
                // Only forget the contact once the lift landed. A discarded contact
                // is a pointer pressed on the phone that nothing can release.
                if lifted { self.contact = nil; self.pendingHold = nil }
                self.note("up", lifted ? (matched ? "sent" : "wrong_point") : "failed", nil, false, 0)
                return matched && lifted
            }
            let lifted = await lift.value
            guard lifted else { return refuse("drag") }
            return true
        case "cancel":
            // SkydiveForeground.kt: a cancel only releases the contact. A cancel
            // that names another gesture is stale and must not lift this one.
            if let gesture = int(params["gesture_id"]), gesture != lastGesture,
               contact != nil || pendingHold != nil {
                return refuse("drag")
            }
            guard contact != nil || pendingHold != nil else {
                onOutcome("drag", .noop)
                return true
            }
            let lift = startLift { [weak self] () -> Bool in
                guard let self else { return false }
                await self.awaitPointerCommand()
                guard let current = self.contact else {
                    self.pendingHold = nil
                    return true
                }
                let lifted = await self.write(["t": "pointer_up", "hold": current.hold], timeout: 4_000)
                if lifted { self.contact = nil; self.pendingHold = nil }
                self.note("cancel", lifted ? "sent" : "failed", nil, false, 0)
                return lifted
            }
            let lifted = await lift.value
            onOutcome("drag", lifted ? .delivered : .refused)
            return lifted
        default:
            return await slide(params, size)
        }
    }

    /// One-shot drag. android.mjs sends `from_x/from_y/to_x/to_y` for a scroll
    /// swipe (no `pointer_drag`) and for a pointer drag (`pointer_drag: true`).
    /// The firmware carries a whole stroke in one write, so the contact inside it
    /// is balanced by the firmware itself.
    private func slide(_ params: [String: Any], _ size: (width: Int, height: Int)) async -> Bool {
        forgetClickHistory()
        guard !pointerBusy else { return refuse("busy") }
        guard let startX = int(params["x"]) ?? int(params["from_x"]),
              let startY = int(params["y"]) ?? int(params["from_y"]),
              let from = resolve(["x": startX, "y": startY], size),
              let endX = int(params["to_x"]), let endY = int(params["to_y"]),
              let to = resolve(["x": endX, "y": endY], size)
        else { return refuse("drag") }
        cursor = to
        // The same measurement applies to a gesture sent in one command.
        let anchored = Self.inHomeBar(from) && Self.isLongUpward(from: from, to: to)
        let anchoredY = anchored ? 10_000 : from.y
        if params["pointer_drag"] as? Bool == true {
            // A held-button drag: 200 ms, the duration Android's single stroke uses.
            return await write(["t": "drag", "path": [[from.x, anchoredY], [to.x, to.y]],
                                "ms": anchored ? Self.homeBarMoveMs : 200, "before": 0, "after": 0],
                               timeout: 6_000)
        }
        // A scroll: a two point swipe with the firmware's default glide budget.
        return await write(["t": "swipe", "x1": from.x, "y1": anchoredY,
                            "x2": to.x, "y2": to.y,
                            "ms": anchored ? Self.homeBarMoveMs : 250], timeout: 6_000)
    }

    // MARK: - keyboard

    /// The canonical `editor_key` names the firmware allowlists. This list must not
    /// drift: `firmware/test/canonical_keys.mjs` compares it with `editor_keys.h` and
    /// with what `commands.mjs` can emit. Anything outside it, including a request
    /// for a hotkey this client never advertises, is refused here.
    static let keys: Set<String> = [
        "ctrl+a", "ctrl+z", "ctrl+shift+z", "ctrl+c", "ctrl+x", "ctrl+v",
        "BackSpace", "Delete", "Home", "End", "Left", "Right", "Up", "Down",
        "shift+Left", "shift+Right", "shift+Up", "shift+Down", "shift+Home", "shift+End",
        "ctrl+Left", "ctrl+Right", "ctrl+Home", "ctrl+End",
        "ctrl+shift+Left", "ctrl+shift+Right", "ctrl+shift+Home", "ctrl+shift+End",
    ]

    /// The keys the kernel can name in `press_key`: the editor allowlist, printable
    /// characters, and the editing keys the `type` verb already sends.
    private func press(_ params: [String: Any]) async -> Bool {
        guard fresh(params) else { return false }
        forgetClickHistory()
        guard !pointerBusy else { return refuse("busy") }
        guard let key = params["key"] as? String, !key.isEmpty else { return refuse("press_key") }
        if let insertion = Self.insertion(for: key) {
            return await write(insertion, timeout: 4_000)
        }
        guard Self.keys.contains(key) else { return refuse("press_key") }
        return await write(["t": "editor_key", "s": key], timeout: 4_000)
    }

    /// The plain keys that are one `type` character rather than an editor chord.
    /// The firmware's keyboard is US ASCII and knows `\n`, `\t` and space.
    static func insertion(for key: String) -> [String: Any]? {
        let character: String
        // The wire key can arrive in any case the model chose; these three are
        // the editing keys the keyboard can type, so casing must not matter.
        switch key.lowercased() {
        case "return", "enter": character = "\n"
        case "tab": character = "\t"
        case "space": character = " "
        default:
            guard key.utf8.count == 1, let byte = key.utf8.first,
                  (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
            else { return nil }
            character = key
        }
        return ["t": "type", "s": character]
    }

    /// One insertion, chunked to what this link can carry in a single write.
    private func text(_ params: [String: Any]) async -> Bool {
        guard fresh(params) else { return false }
        forgetClickHistory()
        guard !pointerBusy else { return refuse("busy") }
        guard let value = params["text"] as? String, !value.isEmpty else { return refuse("type_text") }
        let bytes = Array(value.utf8)
        guard bytes.allSatisfy({ (32...126).contains($0) }) else {
            return refuse("type_text")
        }
        let initial = revision
        for offset in stride(from: 0, to: bytes.count, by: 180) {
            guard initial == revision, fresh(params) else { return false }
            let part = String(decoding: bytes[offset..<min(offset + 180, bytes.count)], as: UTF8.self)
            guard await write(["t": "type", "s": part], timeout: part.utf8.count * 20 + 4_000),
                  revision == initial, fresh(params) else { return false }
        }
        return true
    }

    // MARK: - output only

    private func label(_ params: [String: Any]) -> Bool {
        guard fresh(params) else { return false }
        guard let text = params["text"] as? String, !text.trimmingCharacters(in: .whitespaces).isEmpty
        else { return refuse("skydive_label") }
        onLabel(text)
        onOutcome("skydive_label", .noop)
        return true
    }

    private func ink(_ params: [String: Any]) -> Bool {
        guard fresh(params) else { return false }
        if params["clear"] as? Bool == true {
            onInkClear()
            onOutcome("skydive_ink", .noop)
            return true
        }
        guard let xy = (params["xy"] as? [NSNumber])?.map(\.intValue), xy.count >= 2 else {
            return refuse("skydive_ink")
        }
        onInk(xy, params["color"] as? String ?? "blue",
              (params["size"] as? NSNumber)?.doubleValue ?? 4, params["text"] as? String)
        onOutcome("skydive_ink", .noop)
        return true
    }

    // MARK: - shared

    /// SkydiveForeground.kt rejects anything addressed to a retired generation.
    private func fresh(_ params: [String: Any]) -> Bool {
        let expected = window()
        guard !revoked, !Task.isCancelled, expected >= 0, let addressed = int(params["input_window"]), addressed == expected else {
            note("stale", "refused", nil, false, 0)
            onOutcome("stale", .refused)
            return false
        }
        if params["require_selection"] as? Bool == true || params["after_delete"] as? Bool == true {
            unverifiedSelections += 1
            return refuse("selection_unverified")
        }
        return true
    }

    private func refuse(_ method: String) -> Bool {
        note(method, "refused", nil, false, 0)
        onOutcome(method, .refused)
        return false
    }

    /// The id is assigned before the write, so the acknowledgement can be matched
    /// to this exact command and to nothing else.
    private func write(_ command: [String: Any], timeout: Int) async -> Bool {
        let name = command["t"] as? String ?? "?"
        let start = ProcessInfo.processInfo.systemUptime
        func trace(_ outcome: String) {
            guard name != "tap", name != "long_press" else { return }
            note(name, outcome, nil, false, Int((ProcessInfo.processInfo.systemUptime - start) * 1000))
        }
        let initial = revision
        let target = window()
        guard !revoked, !Task.isCancelled, target >= 0, let sender, sender.isReady else {
            trace("disconnected")
            onOutcome(name, .refused)
            return false
        }
        var packet = command
        packet["id"] = UInt32.random(in: 1...UInt32.max)
        let delivery = await sender.send(packet, timeout: .milliseconds(timeout))
        guard initial == revision, !revoked, !Task.isCancelled, target == window() else { return false }
        switch delivery {
        case .sent:
            trace("delivered")
            onOutcome(name, .delivered)
            // The movie draws what the phone actually did, at the moment it did it.
            if Self.pointerVerbs.contains(name) {
                onSent(packet, AVAudioTime.seconds(forHostTime: mach_absolute_time()))
            }
            return true
        case .refused, .uncertain:
            trace(delivery == .uncertain ? "unacknowledged" : "refused")
            // Refused and unacknowledged are the same answer to the kernel: this
            // input did not happen. Never report either as delivered.
            onOutcome(name, .refused)
            return false
        }
    }

    /// The firmware rejects a pointer glide outside 40...2000 ms.
    static let glideMs = 250

    /// Measured on one phone: a slow upward swipe that starts a little above the
    /// bottom edge (98-99 percent of the picture height) stayed in the app, while a
    /// press anchored on the edge and moved within 105 ms reached the Home bar.
    /// These describe the bar, not any particular app.
    static let homeBarTop = 9_800        // bottom 2 percent of the picture
    static let homeBarLeft = 3_333       // middle third
    static let homeBarRight = 6_667
    static let homeBarMoveMs = 105
    static let longMoveFraction = 3_333  // a third of the picture height

    /// Normalized point sits on the Home bar: bottom sliver, middle third.
    static func inHomeBar(_ point: (x: Int, y: Int)) -> Bool {
        point.y >= homeBarTop && point.x >= homeBarLeft && point.x <= homeBarRight
    }

    /// Mostly vertical, upward, and at least a third of the picture.
    static func isLongUpward(from: (x: Int, y: Int), to: (x: Int, y: Int)) -> Bool {
        let dy = from.y - to.y, dx = abs(to.x - from.x)
        return dy >= longMoveFraction && dy >= dx
    }

    /// Verbs the demo movie can draw. Keyboard and text commands are not gestures.
    static let pointerVerbs: Set<String> = [
        "tap", "long_press", "double_tap", "pointer_down", "pointer_move", "pointer_up",
        "swipe", "drag",
    ]

    private func resolve(_ params: [String: Any], _ size: (width: Int, height: Int)) -> (x: Int, y: Int)? {
        guard let x = int(params["x"]), let y = int(params["y"]),
              size.width > 0, size.height > 0,
              x >= 0, y >= 0, x < size.width, y < size.height else { return nil }
        return (Self.normalise(x, of: size.width), Self.normalise(y, of: size.height))
    }

    /// Picture pixels to the board's 0...10000 grid.
    static func normalise(_ value: Int, of extent: Int) -> Int {
        guard extent > 0 else { return 0 }
        return min(10_000, max(0, value * 10_000 / extent))
    }

    private func int(_ value: Any?) -> Int? {
        (value as? NSNumber)?.intValue
    }
}
