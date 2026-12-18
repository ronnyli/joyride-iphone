import AVFoundation
import Photos
import UIKit

/// Saving to the photo library, add-only.
enum PhotoSaver {
    enum Failure: LocalizedError {
        case denied
        case save

        var errorDescription: String? {
            switch self {
            case .denied: return "Allow adding to Photos in Settings to keep demos."
            case .save: return "The demo could not be saved to Photos."
            }
        }
    }

    /// Asked once, when the person turns recording on. `.addOnly` never grants
    /// read access, so Joyride cannot look at the library.
    static func requestAddOnly() async -> Bool {
        let current = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if current == .authorized || current == .limited { return true }
        if current == .denied || current == .restricted { return false }
        return await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: status == .authorized || status == .limited)
            }
        }
    }

    /// A short, legal window that also covers the final encode, so a call that
    /// ends while Joyride is in the background still finishes its movie.
    @MainActor
    static func beginBackgroundWork() -> UIBackgroundTaskIdentifier {
        UIApplication.shared.beginBackgroundTask(withName: "joyride.save-demo")
    }

    @MainActor
    static func endBackgroundWork(_ id: UIBackgroundTaskIdentifier) {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
    }

    static func save(_ url: URL) async -> Result<Void, Failure> {
        guard await requestAddOnly() else { return .failure(.denied) }
        var created = false
        do {
            try await PHPhotoLibrary.shared().performChanges {
                // A nil request means the video was never added. Reporting success
                // there would tell the person their demo was saved when it was not.
                created = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url) != nil
            }
        } catch {
            // Never quote the underlying error: it can name the file.
            return .failure(.save)
        }
        return created ? .success(()) : .failure(.save)
    }
}

/// Owns at most one demo movie for one opted-in call.
///
/// No recording exists unless the person opted in: nothing is captured, no file
/// is created, and a share that is cancelled before the first frame leaves no
/// trace. The movie starts on the first upright shared frame.
@MainActor
final class DemoRecorder {
    struct Counts: Equatable {
        var frames = 0
        var microphoneBlocks = 0
        var playbackBlocks = 0
        var spokenBlocks = 0
        var marks = 0
    }

    private var recording: DemoRecording!
    private let url: URL
    private(set) var counts = Counts()
    private var finished = false
    private var outcome: Result<URL?, Error>?
    private var pending: CheckedContinuation<Result<URL?, Error>, Never>?
    /// Nothing is mixed until the first shared frame exists: a movie with audio
    /// and no picture is not a demo.
    private var seeing = false

    /// The WebRTC taps for this call's two voices.
    private(set) var microphoneTap: DemoAudioTap!
    private(set) var playbackTap: DemoAudioTap!

    init(in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("demo-\(UUID().uuidString).mp4")
        // The taps run on WebRTC's audio thread: copy what is needed, then hop.
        // Weak, so the recorder and its taps do not keep each other alive.
        microphoneTap = DemoAudioTap(source: .microphone) { [weak self] delivered in
            let samples = delivered.samples, when = delivered.when
            Task { @MainActor in self?.audio(samples, source: .microphone, when: when) }
        }
        playbackTap = DemoAudioTap(source: .playback) { [weak self] delivered in
            let samples = delivered.samples, when = delivered.when
            Task { @MainActor in self?.audio(samples, source: .playback, when: when) }
        }
        recording = DemoRecording(url: url, started: {}, completed: { [weak self] result in
            Task { @MainActor in self?.settle(result) }
        })
    }

    private func settle(_ result: Result<URL?, Error>) {
        outcome = result
        guard let pending else { return }
        self.pending = nil
        pending.resume(returning: result)
    }

    var fileURL: URL { url }

    /// The first upright shared frame is what starts the movie.
    func screen(_ pixel: CVPixelBuffer) {
        guard !finished else { return }
        seeing = true
        counts.frames += 1
        recording.screen(pixel, orientation: .up)
    }

    func audio(_ samples: [Float], source: DemoMovie.AudioSource, when: AVAudioTime) {
        guard !finished, seeing else { return }
        switch source {
        case .microphone: counts.microphoneBlocks += 1
        case .playback: counts.playbackBlocks += 1
        case .spoken: counts.spokenBlocks += 1
        }
        recording.audio(samples, from: source, when: when)
    }

    /// Only a command Joyride Hands acknowledged becomes a mark. The packet is the
    /// normalized one that was sent (0...10000), and the time is when it was sent.
    func mark(_ packet: [String: Any], at time: Double) {
        guard !finished else { return }
        // Same array, same order as the commands were delivered, so a press is
        // followed by its own move and release instead of a lone first mark.
        counts.marks += 1
        recording.mark(command: packet, sentAt: time)
    }

    /// Ends the movie and hands back the file. `nil` means nothing was recorded,
    /// which is not a failure: the share never produced a frame.
    func finish() async -> Result<URL?, Error> {
        if let outcome { return outcome }
        guard !finished else { return .success(nil) }
        finished = true
        return await withCheckedContinuation { continuation in
            pending = continuation
            recording.finish()
        }
    }

    func cancel() {
        guard !finished else { return }
        finished = true
        recording.cancel()
        outcome = .success(nil)
    }
}
