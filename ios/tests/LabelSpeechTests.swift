import AVFoundation
import XCTest
@testable import Joyride

/// Spoken captions: what is said, what is not, and that stopping really stops.
final class LabelSpeechTests: XCTestCase {
    // MARK: - what gets spoken

    func testTheSameCaptionIsNotRepeatedWithinTheWindow() {
        XCTAssertEqual(LabelSpeech.decide("Opening Settings", previous: "opening settings",
                                          previousAt: 10, now: 11), .skip)
        XCTAssertEqual(LabelSpeech.decide("opening   SETTINGS ", previous: "opening settings",
                                          previousAt: 10, now: 12.9), .skip, "spacing and case are not new words")
    }

    /// Said again after the window, it is a new instruction and is spoken again.
    func testTheSamecaptionIsSpokenAgainOnceTheWindowHasPassed() {
        XCTAssertEqual(LabelSpeech.decide("Done", previous: "done", previousAt: 10, now: 20),
                       .speak(replacing: false))
    }

    /// Captions that grow while the agent writes them must replace, not queue.
    func testAGrowingCaptionReplacesTheOneBeingSaid() {
        XCTAssertEqual(LabelSpeech.decide("Opening Settings", previous: "opening", previousAt: 10, now: 10.3),
                       .speak(replacing: true))
        XCTAssertEqual(LabelSpeech.decide("Opening", previous: "opening settings", previousAt: 10, now: 10.3),
                       .speak(replacing: true))
    }

    func testAnUnrelatedCaptionQueuesAsItsOwnSentence() {
        XCTAssertEqual(LabelSpeech.decide("Now tapping Save", previous: "opening settings",
                                          previousAt: 10, now: 10.5), .speak(replacing: false))
    }

    func testEmptyCaptionsAreNeverSpoken() {
        XCTAssertEqual(LabelSpeech.decide("", previous: "", previousAt: 0, now: 1), .skip)
        XCTAssertEqual(LabelSpeech.decide("   \n ", previous: "x", previousAt: 0, now: 1), .skip)
    }

    // MARK: - lifecycle

    /// Accepted captions are counted; stopping clears everything and later captions
    /// are only accepted once speaking is asked for again.
    @MainActor
    func testStoppingClearsTheQueueAndForgetsWhatWasSaid() {
        let speech = LabelSpeech()
        speech.speak("Opening Settings", at: 100)
        XCTAssertEqual(speech.counts.accepted, 1)
        speech.speak("Opening Settings", at: 100.5)
        XCTAssertEqual(speech.counts.accepted, 1, "the duplicate is dropped")

        speech.stop()
        XCTAssertEqual(speech.counts.played, 0, "nothing was audibly played")
        // After a stop, the same caption is no longer "recently said".
        speech.speak("Opening Settings", at: 101)
        XCTAssertEqual(speech.counts.accepted, 2)
        speech.stop()
    }

    @MainActor
    func testACaptionThatReplacesAnotherIsCountedAsInterrupted() {
        let speech = LabelSpeech()
        speech.speak("Opening", at: 10)
        speech.speak("Opening Settings", at: 10.2)
        XCTAssertEqual(speech.counts.interrupted, 1)
        speech.stop()
    }

    // MARK: - the actual voice

    /// A real call activates the audio session before Joy speaks. This test
    /// runs without a call and needs only the playback route.
    @MainActor
    func testTheCaptionIsActuallyAudible() async throws {
        let session = AVAudioSession.sharedInstance()
        let category = session.category
        let mode = session.mode
        let options = session.categoryOptions
        try session.setCategory(.playback, mode: .default)
        defer {
            try? session.setActive(false)
            try? session.setCategory(category, mode: mode, options: options)
        }
        try session.setActive(true)

        let speech = LabelSpeech()
        defer { speech.stop() }
        let audible = expectation(description: "The output mixer delivers speech")
        var energy: Float = 0
        var blocks = 0
        speech.onPlayback = { samples, _ in
            let wasSilent = energy <= 0.001
            energy += samples.reduce(Float.zero) { $0 + $1 * $1 }
            blocks += 1
            if wasSilent && energy > 0.001 { audible.fulfill() }
        }
        speech.speak("Joyride audio check.", at: DemoClock.now)
        speech.speak("Joyride audio check.", at: DemoClock.now)

        await fulfillment(of: [audible], timeout: 45)
        if energy <= 0.001 {
            let outputs = session.currentRoute.outputs.map { $0.portType.rawValue }
            print("Audio outputs \(outputs), \(session.outputNumberOfChannels) channels at \(session.sampleRate) Hz, \(AVSpeechSynthesisVoice.speechVoices().count) voices")
        }

        XCTAssertEqual(speech.counts.accepted, 1, "the repeat was deduplicated")
        XCTAssertGreaterThan(blocks, 0, "the output mixer produced buffers")
        XCTAssertGreaterThan(energy, 0.001, "the mixer carried actual sound, not silence")
    }

    /// The voice is the phone's own language and the best quality already
    /// installed in it — no download, no account, and never a personal voice.
    func testTheBestInstalledVoiceForThePhonesLanguageIsChosen() {
        let voices = [
            LabelSpeech.VoiceChoice(identifier: "com.apple.en.default", language: "en-US", quality: 1, isPersonal: false, isNovelty: false),
            LabelSpeech.VoiceChoice(identifier: "com.apple.en.enhanced", language: "en-US", quality: 2, isPersonal: false, isNovelty: false),
            LabelSpeech.VoiceChoice(identifier: "com.apple.en-GB.premium", language: "en-GB", quality: 3, isPersonal: false, isNovelty: false),
            LabelSpeech.VoiceChoice(identifier: "com.apple.en.personal", language: "en-US", quality: 3, isPersonal: true, isNovelty: false),
            LabelSpeech.VoiceChoice(identifier: "com.apple.de.premium", language: "de-DE", quality: 3, isPersonal: false, isNovelty: false),
        ]
        XCTAssertEqual(LabelSpeech.chooseVoice(from: voices, preferred: ["en-US"]), "com.apple.en.enhanced",
                       "the phone's own region, not another region's premium")
        XCTAssertEqual(LabelSpeech.chooseVoice(from: voices, preferred: ["en_US"]), "com.apple.en.enhanced")
        XCTAssertEqual(LabelSpeech.chooseVoice(from: voices, preferred: ["en_GB", "en-US"]), "com.apple.en-GB.premium")
        XCTAssertEqual(LabelSpeech.chooseVoice(from: voices, preferred: ["de-DE"]), "com.apple.de.premium")
        // Only the phone's own language is considered: another language's premium
        // voice is not better than the built-in default.
        XCTAssertNil(LabelSpeech.chooseVoice(from: voices, preferred: ["fr-FR"]))
        XCTAssertNil(LabelSpeech.chooseVoice(from: [], preferred: ["en-US"]))
        let onlyPersonal = [voices[3]]
        XCTAssertNil(LabelSpeech.chooseVoice(from: onlyPersonal, preferred: ["en-US"]))
    }

    /// The scratchiness came from converting each buffer on its own: a one-shot
    /// converter dropped tail frames at every boundary. Scheduling the voice's own
    /// buffers must therefore preserve every frame, in order, at the same level,
    /// for irregular block sizes.
    func testIrregularBlocksKeepEveryFrameAndTheirLevel() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 22_050,
                                                 channels: 1, interleaved: false))
        let sizes = [512, 128, 512, 1, 300, 7, 512, 2, 512]
        var original: [Float] = []
        var copied: [Float] = []
        for (index, size) in sizes.enumerated() {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(size)))
            buffer.frameLength = AVAudioFrameCount(size)
            let data = try XCTUnwrap(buffer.floatChannelData)
            for frame in 0..<size {
                let value = Float(sin(2 * Double.pi * 440 * Double(original.count + frame) / 22_050)) * 0.4
                data[0][frame] = value
                original.append(value)
            }
            let owned = try XCTUnwrap(LabelSpeech.owned(buffer), "block \(index) was dropped")
            XCTAssertEqual(owned.frameLength, AVAudioFrameCount(size), "frame count preserved")
            XCTAssertEqual(owned.format, format)
            let source = try XCTUnwrap(owned.floatChannelData)
            copied.append(contentsOf: UnsafeBufferPointer(start: source[0], count: size))
        }
        XCTAssertEqual(copied.count, original.count, "no frames lost across boundaries")
        XCTAssertEqual(copied, original, "and no sample was shifted or rescaled")

        // A 16-bit buffer keeps its level too, lifted by 1/32768.
        let intFormat = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 22_050,
                                                   channels: 1, interleaved: false))
        let intBuffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: intFormat, frameCapacity: 4))
        intBuffer.frameLength = 4
        let intData = try XCTUnwrap(intBuffer.int16ChannelData)
        for (frame, value) in [Int16(0), 16_384, -16_384, -32_768].enumerated() { intData[0][frame] = value }
        let lifted = try XCTUnwrap(LabelSpeech.owned(intBuffer))
        XCTAssertEqual(lifted.frameLength, 4)
        XCTAssertEqual(try XCTUnwrap(lifted.floatChannelData)[0][1], 0.5, accuracy: 0.0001)
    }

    /// Buffer channel handling is what feeds the movie, so it is checked directly.
    func testChannelsAreAveragedAndSamplesAreCopied() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000,
                                                 channels: 2, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3))
        buffer.frameLength = 3
        let data = try XCTUnwrap(buffer.floatChannelData)
        data[0][0] = 1; data[1][0] = 0
        data[0][1] = 0.5; data[1][1] = 0.5
        data[0][2] = -1; data[1][2] = -1
        XCTAssertEqual(LabelSpeech.copyMono(buffer), [0.5, 0.5, -1])
    }
}
