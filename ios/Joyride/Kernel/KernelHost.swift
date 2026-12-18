import Foundation
import JavaScriptCore

/// A single queue owns the JS heap and everything the kernel can reach.
///
/// This is the iOS counterpart of Android's `SkydiveCalls.kt`. It injects the
/// exact globals `peer.mjs` expects, then drives the kernel one JSON message at
/// a time through `pump()`. The kernel files themselves are bundled unmodified
/// apart from imports, exports and the inlined `timing.json`.
final class KernelHost {
    enum Outcome {
        case finished
        case failed
        case accessDenied
    }

    /// Where the bundle was found, for the log line on the start screen.
    let source: String

    private let queue = DispatchQueue(label: "com.ronnyli.joyride.kernel")
    private let context: JSContext
    private var pump: JSValue?
    private var current = ""
    private var alarms: [Int: DispatchWorkItem] = [:]
    private var closed = false
    private var started = false
    private var queued: [String] = []

    /// Kernel -> host: one data-channel frame of JSON text.
    var sendMessage: (String) -> Void = { _ in }
    /// The peer accepted the session; start screen capture and the microphone.
    var activate: () -> Void = {}
    /// The kernel decided the call is over. `accessDenied` means a startup refusal.
    var end: (Outcome) -> Void = { _ in }
    /// Kernel -> native RPC. `false` means upstream must not report the command
    /// as delivered. There is no optional result: an unimplemented method is a
    /// refusal, never a silent success.
    var call: (_ method: String, _ params: [String: Any]) async -> Any = { _, _ in false }

    init?() {
        guard let loaded = KernelHost.resources() else { return nil }
        source = loaded.source
        guard let context = JSContext() else { return nil }
        self.context = context
        context.exceptionHandler = { _, exception in
            NSLog("[joyride] kernel exception: %@", exception?.toString() ?? "unknown")
        }
        install(in: context)
        context.evaluateScript(loaded.code, withSourceURL: URL(fileURLWithPath: loaded.source))
        if let exception = context.exception {
            NSLog("[joyride] kernel failed to load: %@", exception.toString() ?? "unknown")
            return nil
        }
        guard let pump = context.objectForKeyedSubscript("pump"), !pump.isUndefined else {
            NSLog("[joyride] kernel has no pump()")
            return nil
        }
        self.pump = pump
    }

    // MARK: - kernel lifecycle

    /// `{type:"start", value:{id, task, ink}}`. An empty task means Live Voice.
    func start(id: String, task: String, ink: Bool) {
        queue.async { [weak self] in
            guard let self, !self.started else { return }
            self.started = true
            self.postLocked("start", value: ["id": id, "task": task, "ink": ink], id: 0)
            let queued = self.queued
            self.queued.removeAll()
            for message in queued { self.postLocked("event", value: message, id: 0) }
        }
    }

    /// One data-channel payload, verbatim.
    func deliver(message: String) {
        queue.async { [weak self] in
            guard let self else { return }
            // A message can win the race against signaling. Hold it, in order,
            // until the kernel has its session, instead of failing the call.
            guard self.started else {
                if self.queued.count < 128 { self.queued.append(message) }
                return
            }
            self.postLocked("event", value: message, id: 0)
        }
    }

    /// One encoded picture. Metadata only: the kernel never decodes pixels.
    func deliverFrame(_ metadata: [String: Any]) {
        post("frame", value: metadata)
    }

    func interrupt() {
        post("interrupt")
    }

    func close() {
        queue.async { [weak self] in
            guard let self else { return }
            self.closed = true
            self.alarms.values.forEach { $0.cancel() }
            self.alarms.removeAll()
            self.pump = nil
        }
    }

    var isStarted: Bool {
        queue.sync { started && !closed }
    }

    // MARK: - message plumbing

    private func post(_ type: String, value: Any? = nil, id: Int = 0) {
        queue.async { [weak self] in
            self?.postLocked(type, value: value, id: id)
        }
    }

    private func postLocked(_ type: String, value: Any?, id: Int) {
        guard !closed, let pump else { return }
        if type == "alarm" { alarms.removeValue(forKey: id) }
        var message: [String: Any] = ["type": type, "id": id]
        // Matches the Android host: a nil value is an absent key, not JSON null.
        if let value { message["value"] = value }
        guard let data = try? JSONSerialization.data(withJSONObject: message),
              let text = String(data: data, encoding: .utf8) else { return }
        current = text
        pump.call(withArguments: [])
        current = ""
    }

    private func dispatch(_ id: Int, _ method: String, _ params: String) {
        let parsed = (try? JSONSerialization.jsonObject(with: Data(params.utf8))) as? [String: Any] ?? [:]
        Task { [weak self] in
            guard let self else { return }
            // No coercion here: a refusal stays a refusal, and nothing that the
            // native side did not do can be acknowledged as done.
            self.post("reply", value: await self.call(method, parsed), id: id)
        }
    }

    private func finish(failed: Bool, denied: Bool) {
        // Publish before releasing anything: a normal shutdown racing the flag
        // must not be reported as the reason.
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            self.closed = true
            self.alarms.values.forEach { $0.cancel() }
            self.alarms.removeAll()
            let outcome: Outcome = denied ? .accessDenied : (failed ? .failed : .finished)
            DispatchQueue.main.async { self.end(outcome) }
        }
    }

    // MARK: - injected globals

    private func install(in context: JSContext) {
        let takeMessage: @convention(block) () -> String = { [weak self] in self?.current ?? "" }
        let randomUUID: @convention(block) () -> String = { UUID().uuidString.lowercased() }
        let utf8Size: @convention(block) (String) -> Int = { $0.utf8.count }
        let activate: @convention(block) () -> Void = { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async { self.activate() }
        }
        let endCall: @convention(block) (Bool, Bool) -> Void = { [weak self] failed, denied in
            self?.finish(failed: failed, denied: denied)
        }
        let sendMessage: @convention(block) (String) -> Void = { [weak self] text in
            guard let self else { return }
            self.sendMessage(text)
        }
        let alarm: @convention(block) (Double, Double) -> Void = { [weak self] raw, ms in
            guard let self, !self.closed else { return }
            let id = Int(raw)
            let work = DispatchWorkItem { [weak self] in self?.post("alarm", id: id) }
            self.alarms[id]?.cancel()
            self.alarms[id] = work
            self.queue.asyncAfter(deadline: .now() + max(0, ms) / 1000, execute: work)
        }
        let cancelAlarm: @convention(block) (Double) -> Void = { [weak self] raw in
            guard let self else { return }
            let id = Int(raw)
            self.queue.async { [weak self] in
                self?.alarms.removeValue(forKey: id)?.cancel()
            }
        }
        let dispatchCall: @convention(block) (Double, String, String) -> Void = { [weak self] raw, method, params in
            guard let self else { return }
            let id = Int(raw)
            self.queue.async { [weak self] in self?.dispatch(id, method, params) }
        }

        context.setObject(takeMessage, forKeyedSubscript: "takeMessage" as NSString)
        context.setObject(randomUUID, forKeyedSubscript: "randomUUID" as NSString)
        context.setObject(utf8Size, forKeyedSubscript: "utf8Size" as NSString)
        context.setObject(activate, forKeyedSubscript: "activate" as NSString)
        context.setObject(endCall, forKeyedSubscript: "endCall" as NSString)
        context.setObject(sendMessage, forKeyedSubscript: "sendMessage" as NSString)
        context.setObject(alarm, forKeyedSubscript: "alarm" as NSString)
        context.setObject(cancelAlarm, forKeyedSubscript: "cancelAlarm" as NSString)
        context.setObject(dispatchCall, forKeyedSubscript: "dispatch" as NSString)
    }

    // MARK: - bundle

    struct Bundled {
        let code: String
        let source: String
    }

    /// Looks for the build-time bundle in the app, then in every test bundle.
    static func resources() -> Bundled? {
        var bundles: [Bundle] = [Bundle.main]
        for bundle in Bundle.allBundles + Bundle.allFrameworks where !bundles.contains(bundle) {
            bundles.append(bundle)
        }
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["JOYRIDE_KERNEL_PATH"],
           let code = try? String(contentsOfFile: path, encoding: .utf8) {
            return Bundled(code: code, source: path)
        }
        #endif
        for bundle in bundles {
            guard let url = bundle.url(forResource: "skydive", withExtension: "mjs"),
                  let code = try? String(contentsOf: url, encoding: .utf8) else { continue }
            return Bundled(code: code, source: url.path)
        }
        return nil
    }
}
