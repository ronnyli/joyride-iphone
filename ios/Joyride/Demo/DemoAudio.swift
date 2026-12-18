import AVFoundation
import Foundation
@preconcurrency import LiveKitWebRTC

/// Reads one PCM stream out of WebRTC's voice engine and hands it to a sink.
///
/// This is a `RTCAudioCustomProcessingDelegate`, which the audio processing module
/// calls on the capture path (`capturePostProcessingDelegate`, after echo
/// cancellation) or on the playout path (`renderPreProcessingDelegate`). The
/// per-track renderer cannot be used for the microphone: LiveKit routes local
/// track renderers through its own `AudioManager`, not through WebRTC, so on this
/// build the module is the only place both voices pass through.
///
/// **Scale.** `RTCAudioBuffer` samples are FloatS16, not ±1: upstream's own
/// conversion clamps them to `Int16.min...Int16.max` and casts
/// (`client-sdk-swift`, `Sources/LiveKit/Convenience/AudioProcessing.swift:34-56`).
/// They are divided by 32768 here so a sink sees ±1 like every other mixer.
///
/// Nothing is written to disk on this thread. A block is delivered to `deliver`
/// with its own start time; the sink decides what to do with it.
final class DemoAudioTap: NSObject, LKRTCAudioCustomProcessingDelegate {
    /// Mirrors `DemoMovie.AudioSource` so the movie can mix a third source later
    /// (spoken text playback) without touching this bridge.
    enum Source {
        case microphone
        case playback
    }

    struct Delivered {
        var samples: [Float]
        var source: Source
        var when: AVAudioTime
    }

    typealias Deliver = (Delivered) -> Void

    /// 24 kHz mono is what the movie writer takes.
    static let outputRate = 24_000.0

    let source: Source
    /// How often WebRTC actually called this tap. A zero here means the module
    /// never ran; a non-zero here with zero deliveries means it ran and was empty.
    private(set) var callbacks = 0
    private(set) var initialized = 0
    private let deliver: Deliver
    private let lock = NSLock()
    private var inputRate = outputRate
    private var released = false
    /// Fractional read position carried between blocks, and the last sample of
    /// the previous block, so a resampled stream stays continuous.
    private var carry: Double = 0
    private var previous: Float = 0

    init(source: Source, deliver: @escaping Deliver) {
        self.source = source
        self.deliver = deliver
    }

    func audioProcessingInitialize(sampleRate sampleRateHz: Int, channels: Int) {
        lock.withLock {
            initialized += 1
            // WebRTC releases and re-initializes for a route change; that is a new
            // stream, so it re-opens the tap rather than staying shut.
            released = false
            if Double(sampleRateHz) != inputRate { carry = 0; previous = 0 }
            inputRate = sampleRateHz > 0 ? Double(sampleRateHz) : DemoAudioTap.outputRate
        }
    }

    func audioProcessingProcess(audioBuffer: LKRTCAudioBuffer) {
        lock.withLock { callbacks += 1 }
        let channels = Int(audioBuffer.channels), frames = Int(audioBuffer.frames)
        guard channels > 0, frames > 0, !isReleased else { return }
        var planes: [[Float]] = []
        planes.reserveCapacity(channels)
        for channel in 0..<channels {
            planes.append(Array(UnsafeBufferPointer(start: audioBuffer.rawBuffer(forChannel: channel),
                                                    count: frames)))
        }
        if let delivered = ingest(planes, hostTime: mach_absolute_time()) { deliver(delivered) }
    }

    func audioProcessingRelease() {
        lock.withLock { released = true }
    }

    private var isReleased: Bool { lock.withLock { released } }

    /// One block of FloatS16 planes to 24 kHz mono float, stamped with the instant
    /// the block *started*: `hostTime` is when this callback ran, so the block
    /// began `count / outputRate` seconds earlier. A silent block is a real block
    /// and is passed on, so a gap of silence keeps its time on the timeline.
    func ingest(_ planes: [[Float]], hostTime: UInt64) -> Delivered? {
        // Converted and resampled under the same lock that guards the carried
        // position: one audio thread at a time, and no state after `release`.
        let converted: [Float]? = lock.withLock {
            guard !released else { return nil }
            let mono = Self.mono(planes)
            guard !mono.isEmpty else { return nil }
            let samples = Self.resample(mono, from: inputRate, carry: &carry, previous: &previous)
            return samples.isEmpty ? nil : samples
        }
        guard let samples = converted else { return nil }
        let started = hostTime &- AVAudioTime.hostTime(forSeconds: Double(samples.count) / Self.outputRate)
        return Delivered(samples: samples, source: source, when: AVAudioTime(hostTime: started))
    }

    /// FloatS16 channels averaged to one, then taken to ±1.
    static func mono(_ planes: [[Float]]) -> [Float] {
        guard let first = planes.first, !first.isEmpty else { return [] }
        let channels = planes.count
        var output = [Float](repeating: 0, count: first.count)
        for index in 0..<first.count {
            var sum: Float = 0
            for plane in planes where index < plane.count { sum += plane[index] }
            output[index] = floatSample(channels > 1 ? sum / Float(channels) : sum)
        }
        return output
    }

    /// FloatS16 to ±1. `Int16`'s range is asymmetric, so the divisor is 32768 and
    /// anything past full scale saturates instead of wrapping.
    static func floatSample(_ value: Float) -> Float {
        min(1, max(-1, value / 32_768))
    }

    /// Linear resample to `outputRate`, carrying the fractional position so blocks
    /// join without a seam or a growing offset.
    static func resample(_ input: [Float], from rate: Double,
                         carry: inout Double, previous: inout Float) -> [Float] {
        guard !input.isEmpty, rate > 0 else { return [] }
        if rate == outputRate {
            previous = input[input.count - 1]
            return input
        }
        let step = rate / outputRate
        var output: [Float] = []
        output.reserveCapacity(Int(Double(input.count) / step) + 2)
        var position = carry
        while position < Double(input.count) {
            let lower = Int(position)
            let fraction = Float(position - Double(lower))
            let a = lower < input.count ? input[lower] : previous
            let b = lower + 1 < input.count ? input[lower + 1] : a
            output.append(a + (b - a) * fraction)
            position += step
        }
        carry = position - Double(input.count)
        previous = input[input.count - 1]
        return output
    }
}

/// The module for an opted-in call, or the untouched default factory for a
/// normal one. The module holds its delegates weakly, so the caller keeps the
/// taps for the life of the call.
enum RecordingAudio {
    struct Built {
        let factory: LKRTCPeerConnectionFactory
        /// Kept by the caller for the whole call. The module is what holds the two
        /// taps, and the factory does not own it for us.
        let processing: LKRTCDefaultAudioProcessingModule?
    }

    static func build(encoders: H264Encoders,
                      decoders: H264Decoders,
                      microphone: DemoAudioTap?,
                      playback: DemoAudioTap?) -> Built {
        guard microphone != nil || playback != nil else {
            return Built(factory: LKRTCPeerConnectionFactory(encoderFactory: encoders,
                                                             decoderFactory: decoders),
                         processing: nil)
        }
        // Built first, delegates set second, then held: this is the order the
        // LiveKit SDK uses, and the reason it keeps the module in a `static let`.
        let processing = LKRTCDefaultAudioProcessingModule(
            config: nil, capturePostProcessingDelegate: nil, renderPreProcessingDelegate: nil)
        processing.capturePostProcessingDelegate = microphone
        processing.renderPreProcessingDelegate = playback
        let factory = LKRTCPeerConnectionFactory(audioDeviceModuleType: .platformDefault,
                                                 bypassVoiceProcessing: false,
                                                 encoderFactory: encoders,
                                                 decoderFactory: decoders,
                                                 audioProcessingModule: processing)
        return Built(factory: factory, processing: processing)
    }
}
