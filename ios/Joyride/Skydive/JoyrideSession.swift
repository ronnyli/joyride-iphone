import AVFoundation
import Combine
import Foundation
import UIKit

/// One voice-first Skydive call.
///
/// The kernel owns the session state machine, receipts, stale-picture refusals
/// and safety holds. This class only wires it to the iPhone: the WebRTC peer,
/// ScreenCaptureKit, the microphone and Joyride Hands.
@MainActor
final class JoyrideSession: ObservableObject {
    enum Phase: Equatable {
        case idle
        case working(String)
        case live
        case failed(String)

        static let boardUnavailable = Phase.failed("Connect the board before starting.")

        var isBusy: Bool { if case .working = self { return true }; return false }
        var isLive: Bool { self == .live }
    }

    struct Line: Identifiable, Equatable {
        let id = UUID()
        let text: String
        let fromPerson: Bool
    }

    struct InkMark: Identifiable, Equatable {
        let id = UUID()
        let points: [Int]
        let color: String
        let width: Double
        let text: String?
    }

    /// Counts only, for the device check on the phone itself. Never a frame, a
    /// key, a label, a transcript or a token.
    struct Diagnostics: Equatable {
        var frames = 0
        var actions = 0
        var failures = 0
        var unverifiedSelections = 0

        var line: String {
            "frames \(frames) · actions \(actions) · failures \(failures)"
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var lines: [Line] = []
    @Published private(set) var label: String?
    @Published private(set) var ink: [InkMark] = []
    @Published private(set) var kernelReady = false
    @Published private(set) var diagnostics = Diagnostics()
    @Published private(set) var picture = (width: 540, height: 1170)
    /// Opt-in demo recording. Off unless the person turns it on.
    @Published private(set) var recordDemos = false
    @Published private(set) var recording: RecordingState = .off
    /// A finished movie that could not be added to Photos, kept for sharing.
    @Published private(set) var demoFile: URL?
    /// Why signing out did not finish, if it did not. Shown on the idle screen.
    @Published private(set) var signOutNote: String?

    enum RecordingState: Equatable {
        case off
        case needsPermission
        case on
        case saving
        case saved
        case failed(String)

        var isOn: Bool { self == .on }
    }
    @Published var typed = ""

    let account = SkydiveAccount()
    let hands = HandsBridge.shared

    private var kernel: KernelHost?
    private var transport: SkydiveTransport?
    private var capture: SkydiveCapture?
    private var input: HandsInput?
    private var labelTimer: Task<Void, Never>?
    /// The capture generation the kernel's pictures belong to. Input addressed to
    /// any other one is stale, exactly as Android refuses it.
    private var window = -1
    private var safetyHold: String?

    private func invalidateInput() {
        window = -1
        input?.invalidate()
        hands.setControl(false)
    }

    private func handleSafety(_ text: String) {
        guard let event = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let type = event["type"] as? String else { return }
        switch type {
        case "computer.safety.started":
            safetyHold = event["check_id"] as? String ?? ""
            invalidateInput()
            capture?.retirePicture()
        case "computer.safety.finished":
            if let check = safetyHold, !check.isEmpty, check == event["check_id"] as? String,
               event["outcome"] as? String == "allowed" {
                safetyHold = nil
            } else { invalidateInput() }
        case "closed", "error": invalidateInput()
        default: break
        }
    }
    /// Counts for the health file, by delivered kind. Never the command itself.
    private var deliveredByKind: [String: Int] = [:]
    private var audio = AudioStats()
    private var healthTimer: Task<Void, Never>?
    private var closed = true
    /// Identifies one call. Every await re-checks it, so a late return from a
    /// previous call can never write into the next one.
    private var callID = UUID()

    private var recorder: DemoRecorder?
    private var speech: LabelSpeech?
    private var demoCounts = DemoRecorder.Counts()
    /// Kept after the call so the health file can show the gesture trail.
    private var lastGestures: [HandsInput.GestureEvent] = []
    private var sceneFormat = ""
    private var tapCounts = (delivered: 0, refused: 0)
    /// Kept after the call so the health file can show what the speech pipeline did.
    private var speechCounts = LabelSpeech.Counts()
    private var liveSpeechCounts: LabelSpeech.Counts { speech?.counts ?? speechCounts }
    /// Which save owns the state transitions, so an old one cannot report into a
    /// later call.
    private var saveGeneration = UUID()
    private let audioSession: AudioSessionConfiguring

    init(audioSession: AudioSessionConfiguring? = nil) {
        self.audioSession = audioSession ?? SystemAudioSession()
        kernel = KernelHost()
        kernelReady = kernel != nil
        hands.onControlLost = { [weak self] in
            guard let self, self.phase.isLive || self.phase.isBusy else { return }
            self.finish("Board disconnected. Start again when Ready appears.", accessDenied: false)
        }
        // Unsaved demos do not survive a relaunch, and old ones expire.
        DemoStore.deleteAll()
        hands.onStartRequested = { [weak self] in self?.start() }
        hands.onEndRequested = { [weak self] in self?.stop() }
    }

    // MARK: - demo recording

    /// Turning it on asks for add-only Photos access straight away, so the call
    /// itself never has to interrupt with a permission sheet.
    func setRecordDemos(_ wanted: Bool) async {
        // A save is in flight: it owns the file and the verdict.
        guard !phase.isLive, !phase.isBusy, recording != .saving else { return }
        if !wanted {
            recordDemos = false
            recording = .off
            return
        }
        guard await PhotoSaver.requestAddOnly() else {
            recordDemos = false
            recording = .needsPermission
            return
        }
        recordDemos = true
        recording = .on
        writeHealth()
    }

    // MARK: - the call

    func boardBecameReady() {
        if phase == .boardUnavailable { phase = .idle }
    }

    func start() {
        guard phase == .idle || isFailed else { return }
        // Never begin a call on top of a save that is still finishing.
        guard recording != .saving else { return }
        guard hands.isReady else {
            phase = .boardUnavailable
            hands.recover()
            return
        }
        signOutNote = nil
        safetyHold = nil
        guard let kernel else {
            phase = .failed("The Skydive kernel is missing from this build.")
            return
        }
        guard account.connected else {
            phase = .failed("Sign in with ChatGPT first.")
            return
        }
        phase = .working("Connecting")
        closed = false
        // Taken here, synchronously, and handed to the async work: a Stop that
        // lands before the Task even starts must not let it adopt the next call.
        callID = UUID()
        let id = callID
        deliveredByKind.removeAll()
        audio = AudioStats()
        writeHealth()
        lines.removeAll()
        label = nil
        ink.removeAll()
        diagnostics = Diagnostics()
        window = -1
        hands.start()
        hands.showFace("thinking")
        speech?.stop()
        speech = nil
        recorder?.cancel()
        recorder = nil
        demoCounts = DemoRecorder.Counts()
        speechCounts = LabelSpeech.Counts()
        lastGestures = []
        tapCounts = (delivered: 0, refused: 0)
        sceneFormat = ""
        demoFile = DemoStore.replacePending(existing: demoFile, with: nil)
        recording = recordDemos ? .on : .off
        if recordDemos {
            do {
                DemoStore.prepare()
                recorder = try DemoRecorder(in: DemoStore.directory)
            } catch {
                // Say so instead of recording nothing and looking like it worked.
                recorder = nil
                recording = .failed("Demo recording could not start.")
            }
        }
        let speech = LabelSpeech()
        // Chosen before the first reply, off the main actor.
        speech.prefetch()
        speech.onPlayback = { [weak self] samples, when in
            guard let self, self.callID == id else { return }
            self.recorder?.audio(samples, source: .spoken, when: when)
        }
        self.speech = speech

        let input = HandsInput(sender: hands,
                               frame: { [weak self] in self?.picture ?? (540, 1170) },
                               window: { [weak self] in
                                   guard let self, self.callID == id, self.safetyHold == nil,
                                         self.window == self.capture?.validWindow else { return -1 }
                                   return self.window
                               },
                               onLabel: { [weak self] text in
                                   guard let self, self.callID == id else { return }
                                   self.showLabel(text)
                               },
                               onInk: { [weak self] points, color, width, text in
                                   self?.ink.append(InkMark(points: points, color: color, width: width, text: text))
                               },
                               onInkClear: { [weak self] in self?.ink.removeAll() },
                               onOutcome: { [weak self] method, outcome in
                                   guard let self, self.callID == id else { return }
                                   switch outcome {
                                   case .delivered:
                                       self.diagnostics.actions += 1
                                       self.deliveredByKind[method, default: 0] += 1
                                   case .noop:
                                       break
                                   case .refused:
                                       self.diagnostics.failures += 1
                                   }
                                   self.writeHealth()
                               },
                               onSent: { [weak self] packet, at in
                                   guard let self, self.callID == id,
                                         let recorder = self.recorder else { return }
                                   recorder.mark(packet, at: at)
                                   self.demoCounts = recorder.counts
                               })
        // The click guard reads the capture's already-retained live frame, so no
        // second buffer outlives the capture.
        input.scene = { [weak self] in self?.capture?.sampleScene() }
        self.input = input

        kernel.activate = { [weak self] in if self?.callID == id { self?.beginCapture() } }
        kernel.end = { [weak self] outcome in
            guard self?.callID == id else { return }
            switch outcome {
            case .finished: self?.finish(nil, accessDenied: false)
            case .failed: self?.finish("The service ended the call.", accessDenied: false)
            case .accessDenied: self?.finish("Skydive refused this account.", accessDenied: true)
            }
        }
        kernel.call = { [weak input] method, params in
            guard let input else { return false }
            return await input.call(method, params)
        }
        Task { await connect(id, kernel) }
    }

    /// The proven order: ask for the microphone, then
    /// configure and activate the audio session, and only then build the peer.
    private func wire(_ transport: SkydiveTransport, _ kernel: KernelHost) {
        // Every callback checks it still belongs to the live call: a peer that
        // outlives a hangup must not republish a frame, a label or a failure into
        // the next one.
        let id = callID
        transport.onMessage = { [weak self, weak transport, weak kernel] text in
            guard let self, self.callID == id, self.transport === transport, self.kernel === kernel else { return }
            self.handleSafety(text)
            kernel?.deliver(message: text)
        }
        transport.onPicture = { [weak self, weak transport, weak kernel] stamp, window, width, height in
            guard let self, self.callID == id, self.transport === transport, self.kernel === kernel else { return }
            if width > 0, height > 0 { self.picture = (width: width, height: height) }
            guard self.safetyHold == nil, self.capture?.validWindow == window, self.phase.isLive else { return }
            self.window = window
            self.input?.resume()
            self.hands.setControl(true)
            self.diagnostics.frames += 1
            kernel?.deliverFrame([
                "input_window": window, "frame_id": stamp, "input_video_capture_ntp_ms": stamp,
                "width": width, "height": height,
            ])
        }
        transport.onLive = { [weak self, weak transport] in
            guard let self, self.callID == id, self.transport === transport else { return }
            self.phase = .live
            self.hands.showFace("listening")
            self.writeHealth()
            if let transport { self.startHealthTimer(transport) }
        }
        transport.onFailure = { [weak self, weak transport] message, denied in
            guard let self, self.callID == id, self.transport === transport else { return }
            self.finish(message, accessDenied: denied)
        }

        kernel.sendMessage = { [weak self, weak transport, weak kernel] text in
            guard let self, self.callID == id, self.transport === transport, self.kernel === kernel else { return }
            guard let transport, transport.send(text) else {
                // An unsent event means the kernel's receipts can never arrive.
                // Close rather than leave a call that looks alive.
                self.finish("The call dropped.", accessDenied: false)
                return
            }
        }
    }

    private func connect(_ id: UUID, _ kernel: KernelHost) async {
        guard callID == id else { return }
        do {
            // The peer — and so the WebRTC factory — is built only after the
            // microphone is granted and the audio session is live.
            let transport = try await CallSetup.prepare(
                permission: Self.requestMicrophone,
                stillWanted: { [weak self] in
                    guard let self else { return false }
                    return self.callID == id && self.phase.isBusy
                },
                audio: audioSession) {
                    SkydiveTransport(microphoneTap: self.recorder?.microphoneTap,
                                     playbackTap: self.recorder?.playbackTap)
                }
            // A stop or a second start during permission or session setup must not
            // adopt this peer: it belongs to the call that asked for it.
            guard callID == id, phase.isBusy, !Task.isCancelled else {
                transport.close()
                return
            }
            self.transport = transport
            wire(transport, kernel)
            let token = try await account.access()
            guard callID == id, self.transport === transport, !Task.isCancelled else { return }
            phase = .working("Connecting")
            let offer = try await transport.offer(Self.pictureSize())
            // Stop pressed while candidates were gathering: never open a session
            // that nothing will close.
            guard callID == id, self.transport === transport else { return }
            phase = .working("Starting the session")
            let answer = try await SkydiveSignaling.answer(sdp: offer, token: token)
            guard callID == id, self.transport === transport else { return }
            // Upstream order, exactly: SkydivePeer.kt posts `start` and only then
            // applies the answer, so the kernel has its session before any
            // `session.created` can arrive on the channel.
            kernel.start(id: answer.id, task: "", ink: true)
            try await transport.accept(answer)
            guard callID == id, self.transport === transport else { return }
            writeHealth()
        } catch is CallCancelled {
            // Stopped while the prompt or the session was starting: nothing to say
            // and nothing to tear down (the stop already did it).
            return
        } catch let failure as SignalingFailure {
            guard callID == id else { return }
            finish(failure.errorDescription, accessDenied: failure.accessDenied)
        } catch let failure as LocalizedError {
            guard callID == id else { return }
            finish(failure.errorDescription, accessDenied: false)
        } catch {
            guard callID == id else { return }
            finish("The call could not start.", accessDenied: false)
        }
    }

    private func beginCapture() {
        guard let transport, capture == nil else { return }
        let call = callID
        let capture = SkydiveCapture()
        self.capture = capture
        capture.onInvalidated = { [weak self] in
            guard let self, self.callID == call else { return }
            self.invalidateInput()
            self.kernel?.interrupt()
        }
        capture.onFrame = { [weak transport, weak self] pixel, window in
            guard let self, self.callID == call, self.transport === transport else { return }
            // Recorded before WebRTC scales it, so the movie keeps the full frame.
            self.recorder?.screen(pixel)
            self.demoCounts = self.recorder?.counts ?? DemoRecorder.Counts()
            transport?.push(pixel, window: window, resample: false)
        }
        // A static screen produces no new pixels, and a picture that never
        // changes would never authorise the next command. Re-publish the held
        // frame, exactly as Android's capture keeps sending.
        capture.onResample = { [weak transport] pixel, window in
            transport?.push(pixel, window: window, resample: true)
        }
        capture.onResize = { [weak transport] width, height, _ in
            transport?.adapt(width: width, height: height)
        }
        capture.onStopped = { [weak self] message in
            guard let self, self.callID == call else { return }
            // `nil` means the person stopped sharing from the system UI. Either
            // way the call ends: an agent with no picture must not keep going.
            self.finish(message ?? "Screen sharing ended.", accessDenied: false)
        }
        Task {
            do {
                try await capture.start()
                guard self.capture === capture, self.transport === transport else { return }
                transport.begin()
            } catch {
                guard self.capture === capture else { return }
                finish(error.localizedDescription, accessDenied: false)
            }
        }
    }

    func stop() {
        guard phase != .idle else { return }
        finish(nil, accessDenied: false)
    }

    /// The kernel's own Live Voice follow-up shape. In Live Voice it never has a
    /// typed submission outstanding, so its receipt is ignored, never misread.
    func send() {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, phase == .live, let transport else { return }
        typed = ""
        let event: [String: Any] = [
            "type": "input.text.append", "source": "typed", "text": text,
            "event_id": UUID().uuidString.lowercased(),
            "submission_id": UUID().uuidString.lowercased(),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: event),
              let json = String(data: data, encoding: .utf8), transport.send(json) else {
            finish("The call ended before that message was sent.", accessDenied: false)
            return
        }
        lines.append(Line(text: text, fromPerson: true))
    }

    /// A label is a caption, not a permanent banner: clear it on the same
    /// schedule the Android overlay uses.
    private func showLabel(_ text: String) {
        label = text
        speech?.speak(text)
        labelTimer?.cancel()
        labelTimer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(6500))
            guard !Task.isCancelled else { return }
            self?.label = nil
        }
    }

    private func finish(_ reason: String?, accessDenied: Bool) {
        let wasActive = phase != .idle
        // Invalidate first: every in-flight continuation compares against this, so
        // a late permission denial or await error becomes a no-op instead of
        // colouring the next call, or an idle screen, as failed.
        callID = UUID()
        labelTimer?.cancel()
        labelTimer = nil
        healthTimer?.cancel()
        healthTimer = nil
        closed = true
        invalidateInput()
        let held = input
        let endedCapture = capture
        let endedTransport = transport
        let endedKernel = kernel
        // Detach first: every in-flight continuation checks the identity of what
        // it was working on, so a late return cannot revive this call.
        transport = nil
        capture = nil
        input = nil
        kernel = nil
        window = -1
        speechCounts = speech?.counts ?? speechCounts
        // Snapshotted from the held references: the properties are already nil.
        lastGestures = held?.gestures ?? lastGestures
        tapCounts = (held?.tapsDelivered ?? tapCounts.delivered,
                     held?.tapsRefusedStale ?? tapCounts.refused)
        sceneFormat = endedCapture?.pixelFormat ?? sceneFormat
        speech?.stop()
        speech = nil
        let endedRecorder = recorder
        recorder = nil
        endedKernel?.close()
        endedCapture?.stop()
        endedTransport?.close()
        // Released whether activation succeeded, failed after half a change, or
        // the call is ending because something else went wrong.
        audioSession.deactivate()
        // The authenticated stop bypasses the firmware queue and lifts any contact.
        hands.showFace("idle")
        if wasActive {
            if accessDenied {
                do { try account.signOut() }
                catch { signOutNote = error.localizedDescription }
            }
            phase = reason.map { Phase.failed($0) } ?? .idle
        }
        // A fresh kernel for the next call: no state survives between calls.
        kernel = KernelHost()
        kernelReady = kernel != nil
        writeHealth()
        if let endedRecorder {
            recording = .saving
            saveDemo(endedRecorder)
        }
    }

    /// Finishes the movie and puts it in Photos. The background window is taken
    /// before the encode, so a call that ends outside the app still completes.
    private func saveDemo(_ recorder: DemoRecorder) {
        demoCounts = recorder.counts
        saveGeneration = UUID()
        let generation = saveGeneration
        Task { [weak self] in
            // Taken before the encode, so the last frames are written even if the
            // call ended with Joyride in the background.
            let task = await PhotoSaver.beginBackgroundWork()
            defer { Task { await PhotoSaver.endBackgroundWork(task) } }
            let finished = await recorder.finish()
            guard let self, self.saveGeneration == generation else {
                // A newer save or a sign out owns the folder now, so this encode
                // must not leave its movie behind.
                if case let .success(url) = finished, let url {
                    try? FileManager.default.removeItem(at: url)
                }
                return
            }
            switch finished {
            case let .success(url):
                guard let url else {
                    // Nothing was ever recorded: no file, and not a failure.
                    self.recording = .off
                    return
                }
                let saved = await PhotoSaver.save(url)
                guard self.saveGeneration == generation else { return }
                switch saved {
                case .success:
                    try? FileManager.default.removeItem(at: url)
                    // Whatever failed before this is superseded, not kept as latest.
                    self.demoFile = DemoStore.replacePending(existing: self.demoFile, with: nil)
                    self.recording = .saved
                case let .failure(failure):
                    // Keep this one file so the person can still share it, and drop
                    // any older waiting file so nothing stale is ever offered.
                    DemoStore.protect(url)
                    self.demoFile = DemoStore.replacePending(existing: self.demoFile, with: url)
                    self.recording = .failed(failure.errorDescription ?? "The demo was not saved.")
                }
                self.writeHealth()
            case let .failure(error):
                try? FileManager.default.removeItem(at: recorder.fileURL)
                self.recording = .failed(error.localizedDescription)
                self.writeHealth()
            }
        }
    }

    static func demoDirectory() -> URL { DemoStore.directory }

    /// Drops a demo that Photos refused. The file is removed, not just forgotten.
    func deleteDemo() {
        guard let file = demoFile else { return }
        demoFile = DemoStore.replacePending(existing: file, with: nil)
        guard !FileManager.default.fileExists(atPath: file.path) else {
            // Put the reference back so the person can try again.
            demoFile = file
            recording = .failed("Could not delete the demo. Try again.")
            return
        }
        recording = .off
    }

    /// Signing out ends any call, cancels pending work, forgets the demo and removes
    /// the saved login. Returns a message when the login could not be removed.
    func signOut() async -> String? {
        signOutNote = nil
        // Any call in progress stops first: media and control end with it.
        recorder?.cancel()
        recorder = nil
        if phase != .idle { stop() }
        // Abandon a save that is still running, then take the files away.
        saveGeneration = UUID()
        demoFile = DemoStore.replacePending(existing: demoFile, with: nil)
        DemoStore.deleteAll()
        recording = .off
        recordDemos = false
        // In-memory state belongs to the session that just ended.
        lines.removeAll()
        typed = ""
        label = nil
        ink.removeAll()
        diagnostics = Diagnostics()
        lastGestures = []
        tapCounts = (delivered: 0, refused: 0)
        speechCounts = LabelSpeech.Counts()
        demoCounts = DemoRecorder.Counts()
        sceneFormat = ""
        writeHealth()
        do {
            try account.signOut()
            return nil
        } catch {
            signOutNote = error.localizedDescription
            return signOutNote
        }
    }

    // MARK: - health

    /// Refreshed every two seconds while live so a wedged call is visible from
    /// the file alone, without asking the person to read a log.
    private func startHealthTimer(_ transport: SkydiveTransport) {
        healthTimer?.cancel()
        healthTimer = Task { [weak self, weak transport] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self, self.transport === transport else { return }
                guard let transport else { return }
                // Read first, publish second: a stats callback that lands after a
                // hangup belongs to a call that no longer exists.
                let stats = await transport.audioStats()
                guard !Task.isCancelled, self.transport === transport else { return }
                self.audio = stats
                self.writeHealth()
            }
        }
    }

    private var stage: String {
        switch phase {
        case .idle: return "idle"
        case .working: return "connecting"
        case .live: return "live"
        case .failed: return "failed"
        }
    }

    private func writeHealth() {
        #if DEBUG
        Health.write(Health.Snapshot(stage: stage, closed: closed,
                                     frames: diagnostics.frames,
                                     microphonePackets: audio.outgoing,
                                     audioPacketsIn: audio.incoming,
                                     microphoneSeconds: audio.sourceSeconds,
                                     microphoneHeard: audio.heardSound,
                                     actions: diagnostics.actions,
                                     failures: diagnostics.failures,
                                     delivered: deliveredByKind,
                                     labelsAccepted: liveSpeechCounts.accepted,
                                     speechPlayed: liveSpeechCounts.played,
                                     demoFrames: demoCounts.frames,
                                     demoMicrophone: demoCounts.microphoneBlocks,
                                     demoPlayback: demoCounts.playbackBlocks,
                                     demoSpoken: demoCounts.spokenBlocks,
                                     demoMarks: demoCounts.marks,
                                     demoMicCallbacks: recorder?.microphoneTap?.callbacks ?? 0,
                                     demoPlaybackCallbacks: recorder?.playbackTap?.callbacks ?? 0,
                                     demoSaved: recording == .saved,
                                     tapsDelivered: input?.tapsDelivered ?? tapCounts.delivered,
                                     tapsRefusedStale: input?.tapsRefusedStale ?? tapCounts.refused,
                                     sceneFormat: sceneFormat.isEmpty ? (capture?.pixelFormat ?? "") : sceneFormat,
                                     gestures: (input?.gestures ?? lastGestures).map {
                                         ["t": Int($0.t), "kind": $0.kind, "outcome": $0.outcome,
                                          "scene": $0.scene, "repeated": $0.repeated, "ms": $0.ms]
                                     }))
        #endif
    }

    private var isFailed: Bool { if case .failed = phase { return true }; return false }

    /// Portrait, in device pixels. The picture is always taller than it is wide,
    /// whatever the device orientation reports, because the kernel's coordinates
    /// are the portrait ones the model reasons about.
    static func pictureSize() -> CGSize {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        let bounds = scene?.screen.bounds ?? UIScreen.main.bounds
        let scale = scene?.screen.scale ?? UIScreen.main.scale
        let wide = max(bounds.width, bounds.height) * scale
        let narrow = min(bounds.width, bounds.height) * scale
        return CGSize(width: narrow, height: wide)
    }

    private static func requestMicrophone() async -> Bool {
        if AVAudioApplication.shared.recordPermission == .granted { return true }
        return await AVAudioApplication.requestRecordPermission()
    }
}
