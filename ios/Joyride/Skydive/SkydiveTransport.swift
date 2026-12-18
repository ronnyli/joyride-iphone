import AVFoundation
import CoreVideo
import Foundation
@preconcurrency import LiveKitWebRTC

/// One WebRTC peer for one Skydive call.
///
/// Media and signaling stay here. Only JSON text, one data channel and picture
/// metadata cross into the kernel, mirroring Android's `SkydivePeer.kt`.
final class SkydiveTransport: NSObject {
    static let maxFPS: Int32 = 30

    /// The same picture budget upstream uses: 540 on the short edge, even H.264
    /// dimensions, and always portrait — the model's coordinates are the portrait
    /// picture, so a landscape buffer would silently rotate every point.
    static func captureSize(_ size: CGSize) -> (Int, Int) {
        let width = max(2, Int(min(size.width, size.height).rounded()))
        let height = max(2, Int(max(size.width, size.height).rounded()))
        let longEdge = 270 * height / width * 2
        return (540, longEdge & ~1)
    }

    var onMessage: ((String) -> Void)?
    var onPicture: ((_ stamp: Int, _ window: Int, _ width: Int, _ height: Int) -> Void)?
    var onLive: (() -> Void)?
    var onFailure: ((_ message: String, _ accessDenied: Bool) -> Void)?

    private let encoders: H264Encoders
    private let factory: LKRTCPeerConnectionFactory
    private var peer: LKRTCPeerConnection?
    private var channel: LKRTCDataChannel?
    private let source: LKRTCVideoSource
    private let capturer: PushCapturer
    private var mic: LKRTCAudioTrack?
    private var gathering: CheckedContinuation<Void, Never>?
    private var live = false
    private let lock = NSLock()
    /// The current capture generation, readable from the encoder thread.
    private let windowLock = NSLock()
    private var currentWindow = 0

    /// The picture size this call sends. Capture is asked for exactly this, so a
    /// command's coordinates are in the same space the model saw.
    private(set) var encodeSize = (width: 540, height: 1170)

    /// Opted-in demo recording taps, or nil for a normal call. Held for the whole
    /// call because the audio processing module's delegates are weak.
    private let microphoneTap: DemoAudioTap?
    private let playbackTap: DemoAudioTap?
    /// Held for the life of the call: the factory does not keep this for us.
    private let processing: LKRTCDefaultAudioProcessingModule?

    init(microphoneTap: DemoAudioTap? = nil, playbackTap: DemoAudioTap? = nil) {
        self.microphoneTap = microphoneTap
        self.playbackTap = playbackTap
        LKRTCInitializeSSL()
        let encoders = H264Encoders()
        let built = RecordingAudio.build(encoders: encoders, decoders: H264Decoders(),
                                         microphone: microphoneTap, playback: playbackTap)
        let factory = built.factory
        processing = built.processing
        let source = factory.videoSource()
        self.encoders = encoders
        self.factory = factory
        self.source = source
        self.capturer = PushCapturer(delegate: source)
        super.init()
        encoders.window = { [weak self] in self?.window ?? 0 }
        encoders.encoded = { [weak self] picture, width, height in
            // The encoder runs off the main thread. Everything it touches in the
            // session is main-actor state, so hop before publishing, exactly as
            // the working client does, and let the session drop a frame from a dead call.
            Task { @MainActor [weak self] in
                self?.onPicture?(Int(picture.stamp), picture.window, width, height)
            }
        }
    }

    // MARK: - call setup

    /// Builds the offer, waits for host candidates, and hands back the local SDP.
    func offer(_ size: CGSize) async throws -> String {
        let configuration = LKRTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        configuration.iceServers = []
        configuration.bundlePolicy = .maxBundle
        configuration.tcpCandidatePolicy = .disabled
        configuration.continualGatheringPolicy = .gatherContinually
        let constraints = LKRTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let peer = factory.peerConnection(with: configuration, constraints: constraints, delegate: self) else {
            throw TransportFailure.message("Could not open the video connection.")
        }
        self.peer = peer

        // The microphone is negotiated up front but stays disabled until the
        // peer accepts the session, so no audio leaves before consent.
        let mic = factory.audioTrack(withTrackId: "mic")
        mic.isEnabled = false
        self.mic = mic
        let audio = LKRTCRtpTransceiverInit()
        audio.direction = .sendRecv
        guard peer.addTransceiver(with: mic, init: audio) != nil else {
            throw TransportFailure.message("Could not open the microphone.")
        }

        let (width, height) = Self.captureSize(size)
        encodeSize = (width, height)
        source.adaptOutputFormat(toWidth: Int32(width), height: Int32(height), fps: Self.maxFPS)
        let video = factory.videoTrack(with: source, trackId: "screen")
        let videoInit = LKRTCRtpTransceiverInit()
        videoInit.direction = .sendOnly
        guard peer.addTransceiver(with: video, init: videoInit) != nil else {
            throw TransportFailure.message("Could not open the screen track.")
        }

        // Commands are picture coordinates. Shed frames before changing geometry.
        if let sender = peer.senders.first(where: { $0.track?.kind == "video" }) {
            let parameters = sender.parameters
            parameters.degradationPreference = NSNumber(
                value: LKRTCDegradationPreference.maintainResolution.rawValue)
            for encoding in parameters.encodings {
                encoding.maxBitrateBps = 1_500_000
                encoding.maxFramerate = NSNumber(value: Self.maxFPS)
            }
            sender.parameters = parameters
        }

        let channelConfiguration = LKRTCDataChannelConfiguration()
        channelConfiguration.isNegotiated = true
        channelConfiguration.channelId = 0
        guard let channel = peer.dataChannel(forLabel: "sd", configuration: channelConfiguration) else {
            throw TransportFailure.message("Could not open the command channel.")
        }
        channel.delegate = self
        self.channel = channel

        let offer = try await peer.offer(for: constraints)
        try await peer.setLocalDescription(offer)
        await withCheckedContinuation { continuation in
            gathering = continuation
            // Host candidates arrive within a few hundred milliseconds. A peer
            // without them is still worth trying, so never block the call on it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                self?.finishGathering()
            }
        }
        guard let sdp = peer.localDescription?.sdp, sdp.contains("H264/") else {
            throw TransportFailure.message("The iPhone encoder offered no H.264 track.")
        }
        return sdp
    }

    func accept(_ answer: SkydiveAnswer) async throws {
        guard let peer else { throw TransportFailure.message("The video connection closed.") }
        try await peer.setRemoteDescription(LKRTCSessionDescription(type: .answer, sdp: answer.sdp))
    }

    /// The picture changed size. Both dimensions come from `captureSize`, so the
    /// encoded frame keeps the source's aspect ratio: a 540-by-any other number
    /// would letterbox or crop a real screen and every coordinate would be off.
    func adapt(width: Int, height: Int) {
        let size = Self.captureSize(CGSize(width: width, height: height))
        encodeSize = size
        source.adaptOutputFormat(toWidth: Int32(size.0), height: Int32(size.1), fps: Self.maxFPS)
    }

    /// The service accepted this session and the person approved sharing, so the
    /// microphone track is released. The audio session itself was already
    /// configured and activated before this peer was built, the way it is proven to work.
    func begin() {
        lock.withLock { live = true }
        mic?.isEnabled = true
        onLive?()
    }

    /// `resample` is the held frame again because the screen is not changing.
    /// It is the same pixels and the same geometry, so a repeated stamp cannot
    /// point the model at different content.
    func push(_ pixel: CVPixelBuffer, window: Int, resample: Bool) {
        guard lock.withLock({ live }) else { return }
        windowLock.withLock { currentWindow = window }
        // The attachment is how the encoder learns which picture this is. If a
        // platform mapper drops it, `TimedEncoder` falls back to this same value.
        JoyridePictureStamp.mark(pixel, stamp: PictureClock.stamp, window: window)
        capturer.push(pixel, timestampNs: Int64(PictureClock.micros * 1000))
        _ = resample
    }

    /// The generation every picture and every input belongs to.
    var window: Int { windowLock.withLock { currentWindow } }

    @discardableResult
    func send(_ text: String) -> Bool {
        guard let channel, let data = text.data(using: .utf8) else { return false }
        return channel.sendData(LKRTCDataBuffer(data: data, isBinary: false))
    }

    var isLive: Bool { lock.withLock { live } }

    /// Aggregate audio numbers from WebRTC's own report. Never a packet's
    /// contents, never a codec string, never an identifier.
    func audioStats() async -> AudioStats {
        guard let peer else { return AudioStats() }
        return await withCheckedContinuation { continuation in
            peer.statistics { report in
                let entries = report.statistics.values.map { (type: $0.type, values: $0.values) }
                continuation.resume(returning: AudioStats.read(entries))
            }
        }
    }


    func close() {
        lock.withLock { live = false }
        finishGathering()
        mic?.isEnabled = false
        channel?.delegate = nil
        channel?.close()
        peer?.close()
        channel = nil
        peer = nil
        mic = nil
    }

    private func finishGathering() {
        guard let gathering else { return }
        self.gathering = nil
        gathering.resume()
    }
}

extension SkydiveTransport: LKRTCPeerConnectionDelegate {
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didChange stateChanged: LKRTCSignalingState) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didAdd stream: LKRTCMediaStream) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove stream: LKRTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: LKRTCPeerConnection) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didGenerate candidate: LKRTCIceCandidate) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didRemove candidates: [LKRTCIceCandidate]) {}
    func peerConnection(_ peerConnection: LKRTCPeerConnection, didOpen dataChannel: LKRTCDataChannel) {}

    func peerConnection(_ peerConnection: LKRTCPeerConnection,
                        didChange newState: LKRTCIceGatheringState) {
        if newState == .complete { finishGathering() }
    }

    func peerConnection(_ peerConnection: LKRTCPeerConnection,
                        didChange newState: LKRTCIceConnectionState) {
        let message: String?
        switch newState {
        case .failed: message = "The video connection failed."
        case .disconnected: message = "The video connection dropped."
        case .closed: message = "The video connection closed."
        default: message = nil
        }
        guard let message else { return }
        // The peer reports from WebRTC's own queue; the session is main-actor.
        Task { @MainActor [weak self] in self?.onFailure?(message, false) }
    }
}

extension SkydiveTransport: LKRTCDataChannelDelegate {
    func dataChannelDidChangeState(_ dataChannel: LKRTCDataChannel) {
        guard dataChannel.readyState == .closed else { return }
        Task { @MainActor [weak self] in self?.onFailure?("The command channel closed.", false) }
    }

    func dataChannel(_ dataChannel: LKRTCDataChannel,
                     didReceiveMessageWith buffer: LKRTCDataBuffer) {
        guard !buffer.isBinary, buffer.data.count <= 65536,
              let text = String(data: buffer.data, encoding: .utf8) else {
            Task { @MainActor [weak self] in
                self?.onFailure?("The service sent an unreadable message.", false)
            }
            return
        }
        // Data channels deliver on a network queue. The kernel is driven from
        // main so message order matches the rest of the session's state.
        Task { @MainActor [weak self] in self?.onMessage?(text) }
    }
}

struct TransportFailure: LocalizedError {
    let message: String
    static func message(_ text: String) -> TransportFailure { TransportFailure(message: text) }
    var errorDescription: String? { message }
}
