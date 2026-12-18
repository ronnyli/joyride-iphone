import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UIKit

struct CaptureFailure: LocalizedError {
    let message: String
    static func message(_ text: String) -> CaptureFailure { CaptureFailure(message: text) }
    var errorDescription: String? { message }
}

#if canImport(ScreenCaptureKit)
import ScreenCaptureKit

/// Screen capture through ScreenCaptureKit's system consent UI.
///
/// The picker is the only way to obtain a content filter on iPhone, and it is
/// also the consent prompt: nothing is captured until the person picks what to
/// share. This follows the configuration the shipped build uses (a default
/// `SCStreamConfiguration`, full size frames, the encoder does the scaling), and
/// it keeps the last frame so a static screen can still be republished — an idle
/// display produces no new pixels, and a picture that never changes would never
/// authorise the kernel's next command.
@MainActor
final class SkydiveCapture: NSObject, SCStreamDelegate, SCStreamOutput, SCContentSharingPickerObserver {
    /// Fresh pixels from the stream, with the input window they belong to.
    var onFrame: ((CVPixelBuffer, Int) -> Void)?
    /// The held frame again, for a screen that is not changing.
    var onResample: ((CVPixelBuffer, Int) -> Void)?
    /// The picture changed size. The transport re-adapts the encoder.
    var onResize: ((_ width: Int, _ height: Int, _ window: Int) -> Void)?
    /// Capture is over. `nil` means the person stopped sharing normally.
    var onInvalidated: (() -> Void)?
    var onStopped: ((String?) -> Void)?

    private var picker: SCContentSharingPicker?
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "com.ronnyli.joyride.capture")
    private var window = 0
    private var size = CGSize.zero
    private var pixel: CVPixelBuffer?
    private(set) var pixelFormat = ""
    private var wanted = false
    private var observing = false
    private var waiting = false
    private var outstanding: CheckedContinuation<Void, Error>?
    private var pickerDeadline: Task<Void, Never>?
    private var firstFrame: Task<Void, Never>?
    private var resampling: Task<Void, Never>?
    /// Only used when the stream says the frame is not upright.
    private lazy var ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// How often a static picture is republished. The kernel needs one fresh
    /// picture per input, so this is the worst case latency of a second action.
    private static let resampleMs = 100

    /// Asks for consent and starts publishing frames.
    func start() async throws {
        guard UIApplication.shared.applicationState == .active else {
            throw CaptureFailure.message("Open Joyride to share the screen.")
        }
        wanted = true
        let picker = SCContentSharingPicker.shared
        guard picker.isAvailable else {
            throw CaptureFailure.message("Screen sharing is not available on this device.")
        }
        self.picker = picker
        if !observing { picker.add(self); observing = true }
        waiting = true
        picker.isActive = true
        try await withCheckedThrowingContinuation { continuation in
            outstanding = continuation
            picker.present()
            // A picker dismissed without a callback must not hang the call.
            pickerDeadline = Task { [weak self] in
                try? await Task.sleep(for: .seconds(180))
                guard !Task.isCancelled, let self, self.waiting else { return }
                self.onStopped?("Screen sharing was not started.")
                self.finish(error: CaptureFailure.message("timed out"))
            }
        }
    }

    /// Called by the person choosing what to share.
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker,
                                          didUpdateWith filter: SCContentFilter,
                                          for existing: SCStream?) {
        Task { @MainActor in
            guard self.wanted else { return }
            // The picker also reports a *change* of what is being shared. Replace
            // the stream rather than stacking a second one.
            if let existing {
                guard existing === self.stream else { return }
                self.stopStream(existing)
            }
            do {
                try await self.begin(filter: filter)
                self.finish(error: nil)
            } catch {
                self.onStopped?(error.localizedDescription)
                self.finish(error: error)
            }
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker,
                                          didCancelFor existing: SCStream?) {
        Task { @MainActor in
            self.waiting = false
            self.wanted = false
            self.onStopped?("Screen sharing was cancelled.")
            self.finish(error: CaptureFailure.message("cancelled"))
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in
            self.waiting = false
            self.onStopped?(error.localizedDescription)
            self.finish(error: error)
        }
    }

    private func begin(filter: SCContentFilter) async throws {
        // The default configuration, as the shipped build uses. The encoder
        // pins the size the model sees; the stream stays full resolution.
        let stream = SCStream(filter: filter, configuration: SCStreamConfiguration(), delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        self.stream = stream
        waiting = false
        try await stream.startCapture()
        guard self.stream === stream else {
            try? await stream.stopCapture()
            return
        }
        // A share that never produces a frame is a share that never works.
        firstFrame = Task { [weak self, weak stream] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self, let stream, self.stream === stream,
                  self.pixel == nil else { return }
            self.stopStream(stream)
            self.onStopped?("The shared screen produced no frames.")
        }
        beginResampling()
    }

    func stop() {
        wanted = false
        waiting = false
        resampling?.cancel()
        resampling = nil
        firstFrame?.cancel()
        firstFrame = nil
        pickerDeadline?.cancel()
        pickerDeadline = nil
        if observing { picker?.remove(self); picker?.isActive = false; observing = false }
        picker = nil
        if let stream { stopStream(stream) }
        pixel = nil
        size = .zero
        finish(error: nil)
    }

    var validWindow: Int? { pixel == nil ? nil : window }

    func retirePicture() {
        pixel = nil
        size = .zero
        onInvalidated?()
    }

    private func stopStream(_ stream: SCStream) {
        if self.stream === stream { self.stream = nil }
        firstFrame?.cancel()
        firstFrame = nil
        retirePicture()
        Task { try? await stream.stopCapture() }
    }

    private func finish(error: Error?) {
        pickerDeadline?.cancel()
        pickerDeadline = nil
        guard let outstanding else { return }
        self.outstanding = nil
        if let error { outstanding.resume(throwing: error) } else { outstanding.resume() }
    }

    /// Republish the held frame while the screen is static. The pixels and the
    /// geometry are the same ones the kernel already has, so a repeated stamp can
    /// never point the model at different content.
    private func beginResampling() {
        resampling?.cancel()
        resampling = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(Self.resampleMs))
                guard !Task.isCancelled, let self, let pixel = self.pixel else { continue }
                self.onResample?(pixel, self.window)
            }
        }
    }

    /// A cheap look at the frame currently held. Reading the retained frame keeps
    /// no second buffer alive.
    func sampleScene() -> SceneSample? {
        guard let pixel else { return nil }
        return SceneSample.read(pixel)
    }

    /// Pixel-accurate upright copy. A no-op for the normal portrait frame, so the
    /// cost is only paid on a device that is physically rotated.
    private func upright(_ pixel: CVPixelBuffer, _ orientation: CGImagePropertyOrientation) -> CVPixelBuffer? {
        guard orientation != .up else { return pixel }
        let image = CIImage(cvPixelBuffer: pixel).oriented(orientation)
        let extent = image.extent.integral
        guard extent.width >= 2, extent.height >= 2 else { return nil }
        let normalised = image.transformed(
            by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
        var output: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, Int(extent.width), Int(extent.height),
                                  CVPixelBufferGetPixelFormatType(pixel), attributes, &output) == kCVReturnSuccess,
              let output else { return nil }
        ciContext.render(normalised, to: output)
        return output
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        let message = error.localizedDescription
        Task { @MainActor in
            guard self.stream === stream else { return }
            self.stopStream(stream)
            self.onStopped?(message)
        }
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                            of type: SCStreamOutputType) {
        guard type == .screen else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]]
        let raw = attachments?.first?[.status] as? Int
        let status = raw.flatMap(SCFrameStatus.init(rawValue:))
        Task { @MainActor in
            guard self.stream === stream else { return }
            if status == .idle { return }   // no new pixels: the held frame is republished
            guard status == .complete || status == .started,
                  let pixel = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                // Blank, suspended or stopped: the held frame is no longer valid.
                self.retirePicture()
                return
            }
            // The stream can hand back a frame whose orientation is not upright.
            // Rotate it here rather than letting the encoder squash a landscape
            // buffer into the portrait picture the model is given.
            let orientation = (attachments?.first?[.videoOrientation] as? NSNumber)
                .flatMap { CGImagePropertyOrientation(rawValue: $0.uint32Value) } ?? .up
            let frame = self.upright(pixel, orientation) ?? pixel
            if self.pixelFormat.isEmpty { self.pixelFormat = SceneSample.format(of: frame) }
            let width = CVPixelBufferGetWidth(frame), height = CVPixelBufferGetHeight(frame)
            if CGSize(width: width, height: height) != self.size {
                if self.pixel != nil { self.retirePicture() }
                self.size = CGSize(width: width, height: height)
                self.window += 1
                self.onResize?(width, height, self.window)
            }
            self.pixel = frame
            self.firstFrame?.cancel()
            self.firstFrame = nil
            self.onFrame?(frame, self.window)
        }
    }
}
#else

/// The simulator has no ScreenCaptureKit. Capture is device-only; the kernel and
/// every native input path are exercised on the simulator through their own tests.
@MainActor
final class SkydiveCapture {
    var onFrame: ((CVPixelBuffer, Int) -> Void)?
    var onResample: ((CVPixelBuffer, Int) -> Void)?
    var onResize: ((Int, Int, Int) -> Void)?
    var onInvalidated: (() -> Void)?
    var onStopped: ((String?) -> Void)?

    private(set) var pixelFormat = ""

    func start() async throws {
        throw CaptureFailure.message("Screen capture is not available in this build.")
    }
    var validWindow: Int? { nil }
    func retirePicture() { onInvalidated?() }
    func stop() {}

    func sampleScene() -> SceneSample? { nil }
}
#endif
