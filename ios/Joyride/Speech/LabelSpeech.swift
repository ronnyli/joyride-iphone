import AVFoundation
import Foundation

/// One clock for everything a movie mixes: the movie origin, the audio blocks and
/// the gesture marks all use it, so a tap lands on the frame it happened on.
enum DemoClock {
    static var now: Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }
}

/// Speaks the agent's captions.
///
/// The only thing that reaches the voice is a validated `computer.label` /
/// `computer.label.updated` caption — the same string drawn on screen. Typed
/// input, commands, keystrokes, logs and errors never go through here.
///
/// It synthesizes to PCM, plays that through an `AVAudioPlayerNode` on its own
/// engine, and taps the *output* mixer: the samples handed to the movie are the
/// ones the person actually heard. Nothing is captured from the microphone, and
/// the audio session is never reconfigured — WebRTC owns it for the call.
@MainActor
final class LabelSpeech {
    struct Counts: Equatable {
        var accepted = 0
        var played = 0
        var interrupted = 0
    }

    /// Where the caption goes. `replacing` means the previous one was cut short.
    enum Decision: Equatable {
        case speak(replacing: Bool)
        case skip
    }

    private(set) var counts = Counts()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let synthesizer = AVSpeechSynthesizer()
    private var generation = 0
    private var lastSpoken = ""
    private var lastAt: Double = -.infinity
    private var debounce: Task<Void, Never>?
    /// The node is attached and the tap installed once for the life of the app;
    /// only the engine is stopped between calls.
    private var prepared = false
    private var carry: Double = 0
    private var previous: Float = 0
    /// The format the player is currently wired at.
    private var playedFormat: AVAudioFormat?
    /// Chosen once, off the main actor. Only the identifier is kept.
    private var voiceIdentifier: String?
    private var voiceLookupStarted = false

    /// Actual playback PCM, 24 kHz mono, stamped with the host time it started.
    var onPlayback: ((_ samples: [Float], _ when: AVAudioTime) -> Void)?

    /// Caption de-duplication. Identical text is not repeated within the window,
    /// and a longer version of what was just said replaces it instead of queueing
    /// behind it. Nothing about the content is inspected beyond that comparison.
    nonisolated static func decide(_ text: String, previous: String, previousAt: Double,
                                   now: Double, window: Double = 4) -> Decision {
        let candidate = normalise(text)
        guard !candidate.isEmpty else { return .skip }
        guard !previous.isEmpty else { return .speak(replacing: false) }
        let recent = now - previousAt <= window
        if candidate == previous { return recent ? .skip : .speak(replacing: false) }
        guard recent else { return .speak(replacing: false) }
        if candidate.hasPrefix(previous) || previous.hasPrefix(candidate) {
            return .speak(replacing: true)
        }
        return .speak(replacing: false)
    }

    nonisolated static func normalise(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    // MARK: - speaking

    func speak(_ text: String, at now: Double = DemoClock.now) {
        switch Self.decide(text, previous: lastSpoken, previousAt: lastAt, now: now) {
        case .skip:
            return
        case let .speak(replacing):
            counts.accepted += 1
            lastSpoken = Self.normalise(text)
            lastAt = now
            generation += 1
            let token = generation
            if replacing { counts.interrupted += 1 }
            // Stop what is playing and clear what is queued, then speak only the
            // newest text: a caption still arriving must not trail behind.
            synthesizer.stopSpeaking(at: .immediate)
            player.stop()
            debounce?.cancel()
            debounce = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(220))
                guard !Task.isCancelled, let self, self.generation == token else { return }
                self.ensureEngine()
                self.synthesize(text, token: token)
            }
        }
    }

    /// Stopped on hangup. The node stays attached so the next call has nothing to
    /// tear down or rebuild.
    func stop() {
        generation += 1
        debounce?.cancel()
        debounce = nil
        synthesizer.stopSpeaking(at: .immediate)
        player.stop()
        if engine.isRunning { engine.stop() }
        lastSpoken = ""
        lastAt = -.infinity
    }

    private func ensureEngine() {
        if !prepared {
            engine.attach(player)
            // Output mixer, not the microphone: this is what is audible. The
            // callback runs on an audio thread, so it copies the PCM and hands
            // work to the main actor; it never touches actor state itself.
            engine.mainMixerNode.installTap(onBus: 0, bufferSize: 1_024, format: nil) { [weak self] buffer, when in
                let samples = LabelSpeech.copyMono(buffer)
                let rate = buffer.format.sampleRate
                let hostTime = when.hostTime
                guard !samples.isEmpty else { return }
                Task { @MainActor in
                    self?.deliver(samples, rate: rate, hostTime: hostTime)
                }
            }
            prepared = true
        }
    }

    /// Actual playback, on the main actor.
    private func deliver(_ samples: [Float], rate: Double, hostTime: UInt64) {
        guard prepared else { return }
        let resampled = DemoAudioTap.resample(samples, from: rate, carry: &carry, previous: &previous)
        guard !resampled.isEmpty else { return }
        // Silence is not playback: only a block that carries sound counts, but the
        // block is still forwarded so a pause keeps its place in the movie.
        if resampled.contains(where: { $0 != 0 }) { counts.played += 1 }
        // A mixer tap timestamps the start of its own buffer, so this is already
        // the instant the sound began — unlike WebRTC, which stamps arrival.
        onPlayback?(resampled, AVAudioTime(hostTime: hostTime))
    }

    /// Schedules the voice's own buffers, unconverted. The player is connected at
    /// the voice's sample rate and the mixer does the single continuous
    /// conversion to hardware, so block boundaries cannot lose or jump samples.
    private func synthesize(_ text: String, token: Int) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        if let identifier = voiceIdentifier, let voice = AVSpeechSynthesisVoice(identifier: identifier) {
            utterance.voice = voice
        } else {
            prefetch()
        }
        var scheduled = 0
        synthesizer.write(utterance) { [weak self] buffer in
            guard let pcm = buffer as? AVAudioPCMBuffer else { return }
            // Copied inside the callback: the synthesizer reuses its storage.
            let owned = Self.owned(pcm)
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                guard let owned else {
                    // End of the utterance, including a one-frame tail.
                    self.finishSpeaking()
                    return
                }
                guard self.prepareEngine(format: owned.format) else { return }
                self.player.scheduleBuffer(owned, completionHandler: nil)
                scheduled += 1
                // A short prebuffer rides out scheduling jitter; a short reply
                // starts as soon as it has anything at all.
                if !self.player.isPlaying, scheduled >= 2 { self.player.play() }
            }
        }
    }

    /// Looks for a better installed voice once, off the main actor. No network,
    /// no download, no settings: whatever the phone already has.
    func prefetch() {
        guard !voiceLookupStarted else { return }
        voiceLookupStarted = true
        Task.detached(priority: .utility) { [weak self] in
            let available = AVSpeechSynthesisVoice.speechVoices().map(Self.choice(for:))
            let identifier = Self.chooseVoice(from: available, preferred: Locale.preferredLanguages)
            await self?.setVoice(identifier)
        }
    }

    private func setVoice(_ identifier: String?) { voiceIdentifier = identifier }

    struct VoiceChoice: Equatable {
        let identifier: String
        let language: String
        /// `AVSpeechSynthesisVoiceQuality` raw value: default 1, enhanced 2, premium 3.
        let quality: Int
        let isPersonal: Bool
        let isNovelty: Bool
    }

    /// The phone's own language first, then the best quality installed in it.
    /// Personal and novelty voices are never chosen; nothing is downloaded.
    nonisolated static func chooseVoice(from candidates: [VoiceChoice], preferred: [String]) -> String? {
        guard let first = preferred.first else { return nil }
        // `en_US` and `en-US` are the same locale, and the region matters: an
        // en-GB voice is not the phone's en-US voice.
        let tag = first.replacingOccurrences(of: "_", with: "-").lowercased()
        // Only an installed enhanced or premium voice of that exact language is
        // better than the built-in default. Anything else falls back to it.
        return candidates.filter {
            !$0.isPersonal && !$0.isNovelty && $0.quality > 1 &&
                $0.language.replacingOccurrences(of: "_", with: "-").lowercased() == tag
        }.max(by: { $0.quality < $1.quality })?.identifier
    }

    nonisolated static func choice(for voice: AVSpeechSynthesisVoice) -> VoiceChoice {
        VoiceChoice(identifier: voice.identifier, language: voice.language,
                    quality: voice.quality.rawValue,
                    isPersonal: voice.voiceTraits.contains(.isPersonalVoice),
                    isNovelty: voice.voiceTraits.contains(.isNoveltyVoice))
    }

    private func finishSpeaking() {
        guard prepared, engine.isRunning, !player.isPlaying else { return }
        player.play()
    }

    /// Connects the player at the voice's own format. Called for the first buffer
    /// of each utterance; reconnecting with the same format is a no-op.
    private func prepareEngine(format: AVAudioFormat) -> Bool {
        if playedFormat != format {
            playedFormat = format
            engine.connect(player, to: engine.mainMixerNode, format: format)
        }
        if !engine.isRunning {
            engine.prepare()
            do { try engine.start() } catch { return false }
        }
        return true
    }

    // MARK: - pcm

    nonisolated static func copyMono(_ buffer: AVAudioPCMBuffer) -> [Float] {
        let frames = Int(buffer.frameLength), channels = Int(buffer.format.channelCount)
        // Interleaved storage has one plane, so per-channel indexing would run off it.
        guard frames > 0, channels > 0, !buffer.format.isInterleaved else { return [] }
        if let data = buffer.floatChannelData {
            var output = [Float](repeating: 0, count: frames)
            for index in 0..<frames {
                var sum: Float = 0
                for channel in 0..<channels { sum += data[channel][index] }
                output[index] = channels > 1 ? sum / Float(channels) : sum
            }
            return output
        }
        if let data = buffer.int16ChannelData {
            var output = [Float](repeating: 0, count: frames)
            for index in 0..<frames {
                var sum = 0
                for channel in 0..<channels { sum += Int(data[channel][index]) }
                output[index] = Float(channels > 1 ? sum / channels : sum) / 32_768
            }
            return output
        }
        return []
    }

    /// A private copy of one synthesizer buffer: same frame count, same channels,
    /// same level. Int16 is lifted to float without rescaling beyond 1/32768.
    nonisolated static func owned(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frames = buffer.frameLength
        guard frames > 0, buffer.format.sampleRate > 0, buffer.format.channelCount > 0,
              !buffer.format.isInterleaved else { return nil }
        // Standard mono/stereo float at the voice's own rate: the one format the
        // player is always willing to take, and the mixer converts it once.
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: buffer.format.sampleRate,
                                         channels: buffer.format.channelCount,
                                         interleaved: false),
              let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let target = copy.floatChannelData else { return nil }
        copy.frameLength = frames
        let channels = Int(format.channelCount)
        if let source = buffer.floatChannelData {
            for channel in 0..<channels {
                target[channel].update(from: source[channel], count: Int(frames))
            }
            return copy
        }
        if let source = buffer.int16ChannelData {
            // Int16 lifted to float by 1/32768: same level, same rate.
            for channel in 0..<channels {
                for frame in 0..<Int(frames) {
                    target[channel][frame] = Float(source[channel][frame]) / 32_768
                }
            }
            return copy
        }
        return nil
    }

}
