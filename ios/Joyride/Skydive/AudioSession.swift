import AVFoundation
import Foundation

/// The audio session belongs to this app while a call runs, and only while it
/// runs. The proven order configures `.playAndRecord`/`.voiceChat` and activates
/// it *before* the WebRTC factory exists; this is the same order.
@MainActor
protocol AudioSessionConfiguring: AnyObject {
    var isActive: Bool { get }
    func activate() throws
    func deactivate()
}

/// The prompt was declined or never granted. This is a settings problem, and the
/// person is told exactly that — not that audio failed.
struct MicrophonePermissionFailure: LocalizedError {
    static let message = "Microphone access is off for Joyride."
    var errorDescription: String? { Self.message }
}

/// Permission is fine but the session would not start. Fixed, actionable copy and
/// never an exception string: those name devices and routes.
struct AudioSetupFailure: LocalizedError {
    static let message = "Couldn't start the microphone. Close other audio apps and try again."
    var errorDescription: String? { Self.message }
}

/// The call ended while the prompt or the session setup was in flight. Not an
/// error to show: nobody is waiting for this call any more.
struct CallCancelled: Error {}

@MainActor
final class SystemAudioSession: AudioSessionConfiguring {
    private(set) var isActive = false

    /// The exact category, mode and options known to work on device.
    func activate() throws {
        guard !isActive else { return }
        let audio = AVAudioSession.sharedInstance()
        do {
            try audio.setCategory(.playAndRecord, mode: .voiceChat,
                                  options: [.allowBluetoothHFP, .defaultToSpeaker, .mixWithOthers])
            try audio.setActive(true)
            isActive = true
        } catch {
            // A half-applied category is still released, so the next try starts
            // from the same state this one did.
            try? audio.setActive(false, options: .notifyOthersOnDeactivation)
            isActive = false
            throw AudioSetupFailure()
        }
    }

    /// Safe to call whether or not `activate()` succeeded, and more than once.
    func deactivate() {
        guard isActive else { return }
        isActive = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// The call order in one place, so it can be tested without a device:
/// permission, then the audio session, then the peer that will use it.
@MainActor
enum CallSetup {
    static func prepare<T>(permission: @escaping () async -> Bool,
                           stillWanted: @escaping () -> Bool,
                           audio: AudioSessionConfiguring,
                           make: () -> T) async throws -> T {
        guard await permission() else { throw MicrophonePermissionFailure() }
        // The prompt can take a long time. If the call was stopped or replaced
        // while it was up, this must not switch the audio session on and must not
        // build a peer for whoever is asking now.
        guard stillWanted() else { throw CallCancelled() }
        try audio.activate()
        guard stillWanted() else {
            audio.deactivate()
            throw CallCancelled()
        }
        return make()
    }
}
