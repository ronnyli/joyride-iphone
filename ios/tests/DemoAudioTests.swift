import AVFoundation
import XCTest
@testable import Joyride

/// The audio bridge for demo movies. No microphone, no call, no account: the
/// samples are synthetic, which is enough to pin the scale, the resampling, the
/// block timing and what happens when a recording is torn down mid-stream.
final class DemoAudioTests: XCTestCase {
    private func tap(_ source: DemoAudioTap.Source = .microphone,
                     _ record: @escaping (DemoAudioTap.Delivered) -> Void = { _ in }) -> DemoAudioTap {
        DemoAudioTap(source: source, deliver: record)
    }

    // MARK: - scale

    /// `RTCAudioBuffer` carries FloatS16, not ±1: upstream clamps to the Int16
    /// range and casts (client-sdk-swift AudioProcessing.swift:34-56). So 16384 is
    /// half scale, and it must divide out to 0.5 rather than saturate.
    func testFloatS16SamplesBecomePlusMinusOne() {
        XCTAssertEqual(DemoAudioTap.floatSample(16_384), 0.5, accuracy: 0.0001)
        XCTAssertEqual(DemoAudioTap.floatSample(-16_384), -0.5, accuracy: 0.0001)
        XCTAssertEqual(DemoAudioTap.floatSample(0), 0)
        XCTAssertEqual(DemoAudioTap.floatSample(8_192), 0.25, accuracy: 0.0001)
        XCTAssertEqual(DemoAudioTap.floatSample(32_767), 0.99997, accuracy: 0.0001)
        XCTAssertEqual(DemoAudioTap.floatSample(32_768), 1)
        XCTAssertEqual(DemoAudioTap.floatSample(-32_768), -1)
        XCTAssertEqual(DemoAudioTap.floatSample(40_000), 1, "past full scale saturates, never wraps")
        XCTAssertEqual(DemoAudioTap.floatSample(-40_000), -1)
    }

    func testChannelsAreAveragedBeforeScaling() {
        XCTAssertEqual(DemoAudioTap.mono([[16_384, -16_384]]), [0.5, -0.5])
        XCTAssertEqual(DemoAudioTap.mono([[32_768, 0], [32_768, 0]]), [1, 0], "identical channels stay at full scale")
        XCTAssertEqual(DemoAudioTap.mono([[32_768, 0], [0, 0]]), [0.5, 0], "one-sided stereo is halved")
        XCTAssertEqual(DemoAudioTap.mono([]), [])
        XCTAssertEqual(DemoAudioTap.mono([[]]), [])
    }

    // MARK: - rate

    func testFortyEightKilohertzBlocksBecomeHalfLengthAtTwentyFour() {
        var carry = 0.0, previous: Float = 0
        let input = [Float](repeating: 16_384, count: 960)
        let out = DemoAudioTap.resample(input, from: 48_000, carry: &carry, previous: &previous)
        XCTAssertEqual(out.count, 480)
        XCTAssertEqual(out[0], 16_384, accuracy: 0.001)
        XCTAssertEqual(out[479], 16_384, accuracy: 1, "a constant block stays constant, no seam")
    }

    /// A stream that already is 24 kHz is passed through untouched.
    func testTwentyFourKilohertzPassesStraightThrough() {
        var carry = 0.0, previous: Float = 0
        let input = (0..<100).map { Float($0) }
        let out = DemoAudioTap.resample(input, from: 24_000, carry: &carry, previous: &previous)
        XCTAssertEqual(out, input)
    }

    /// Route changes hand the tap a new rate; the next block must use it.
    func testARateChangeIsPickedUpByTheNextBlock() {
        let tap = self.tap()
        tap.audioProcessingInitialize(sampleRate: 48_000, channels: 1)
        XCTAssertEqual(tap.ingest([[Float](repeating: 1, count: 960)], hostTime: 1)?.samples.count, 480)

        tap.audioProcessingInitialize(sampleRate: 16_000, channels: 1)
        XCTAssertEqual(tap.ingest([[Float](repeating: 1, count: 320)], hostTime: 2)?.samples.count, 480)
    }

    /// Blocks join without a growing offset: two 48 kHz blocks in, one continuous
    /// 24 kHz stream out.
    func testConsecutiveBlocksJoinWithoutLosingSamples() {
        let tap = self.tap()
        tap.audioProcessingInitialize(sampleRate: 48_000, channels: 1)
        let first = tap.ingest([[Float](repeating: 100, count: 960)], hostTime: 1)
        let second = tap.ingest([[Float](repeating: 100, count: 960)], hostTime: 2)
        XCTAssertEqual(first?.samples.count, 480)
        XCTAssertEqual(second?.samples.count, 480)
    }

    // MARK: - timing

    /// The block is stamped with when it *started*: the callback runs at the end
    /// of the block, so the timestamp is the host clock minus the block duration.
    func testABlockIsStampedWithItsStartInstant() throws {
        let tap = self.tap()
        tap.audioProcessingInitialize(sampleRate: 24_000, channels: 1)
        let now = AVAudioTime.seconds(forHostTime: mach_absolute_time())
        let delivered = try XCTUnwrap(tap.ingest([[Float](repeating: 0, count: 240)], hostTime: mach_absolute_time()))
        XCTAssertTrue(delivered.when.isHostTimeValid)
        let stamp = AVAudioTime.seconds(forHostTime: delivered.when.hostTime)
        XCTAssertEqual(now - stamp, 240.0 / 24_000, accuracy: 0.02)
    }

    /// Silence is a real block: dropping it would shift everything after it.
    func testASilentBlockIsStillDeliveredWithItsFullLength() throws {
        var received: [DemoAudioTap.Delivered] = []
        let tap = self.tap { received.append($0) }
        tap.audioProcessingInitialize(sampleRate: 48_000, channels: 1)
        let delivered = try XCTUnwrap(tap.ingest([[Float](repeating: 0, count: 960)], hostTime: 5))
        XCTAssertEqual(delivered.samples.count, 480)
        XCTAssertTrue(delivered.samples.allSatisfy { $0 == 0 })
        XCTAssertEqual(received.count, 0, "ingest returns the block; the delegate is what delivers")
    }

    // MARK: - lifetime

    /// A hangup releases the delegate. Anything that arrives afterwards belongs to
    /// a call that no longer exists and must not reach the movie.
    func testReleasingTheTapStopsDelivery() {
        var received = 0
        let tap = self.tap { _ in received += 1 }
        tap.audioProcessingInitialize(sampleRate: 48_000, channels: 1)
        _ = tap.ingest([[Float](repeating: 1, count: 480)], hostTime: 1)
        tap.audioProcessingRelease()
        XCTAssertNil(tap.ingest([[Float](repeating: 1, count: 480)], hostTime: 2))
        XCTAssertEqual(received, 0)
    }

    func testAnEmptyBlockDeliversNothing() {
        let tap = self.tap()
        XCTAssertNil(tap.ingest([[]], hostTime: 1))
        XCTAssertNil(tap.ingest([], hostTime: 1))
    }

    /// WebRTC's `RTCAudioCustomProcessingAdapter` ignores the delegate passed to
    /// its initializer: only the property setters install it. This pins that the
    /// production helper sets them after construction, by identity.
    @MainActor
    func testBothDelegatesAreInstalledOnTheModulesOwnProperties() {
        let microphone = DemoAudioTap(source: .microphone) { _ in }
        let playback = DemoAudioTap(source: .playback) { _ in }
        let built = RecordingAudio.build(encoders: H264Encoders(), decoders: H264Decoders(),
                                         microphone: microphone, playback: playback)
        let processing = built.processing
        XCTAssertNotNil(processing, "an opted-in call must carry the processing module")
        XCTAssertTrue(processing?.capturePostProcessingDelegate === microphone)
        XCTAssertTrue(processing?.renderPreProcessingDelegate === playback)
    }

    /// A call that is not recording keeps the plain factory and no module at all.
    @MainActor
    func testACallWithoutDemoRecordingHasNoProcessingModule() {
        let built = RecordingAudio.build(encoders: H264Encoders(), decoders: H264Decoders(),
                                         microphone: nil, playback: nil)
        XCTAssertNil(built.processing)
    }

    // MARK: - the pair

    /// Two taps, one movie: the microphone and the service voice (and, later, the
    /// spoken text playback) arrive labelled so the mixer can keep them apart.
    func testBothSourcesDeliverUnderTheirOwnLabel() throws {
        var sources: [DemoAudioTap.Source] = []
        let microphone = tap(.microphone) { sources.append($0.source) }
        let playback = tap(.playback) { sources.append($0.source) }
        microphone.audioProcessingInitialize(sampleRate: 24_000, channels: 1)
        playback.audioProcessingInitialize(sampleRate: 24_000, channels: 2)

        let fromMic = try XCTUnwrap(microphone.ingest([[Float](repeating: 1, count: 240)], hostTime: 9))
        let fromRemote = try XCTUnwrap(playback.ingest([[Float](repeating: 1, count: 240),
                                                        [Float](repeating: 1, count: 240)], hostTime: 10))
        XCTAssertEqual(fromMic.source, .microphone)
        XCTAssertEqual(fromRemote.source, .playback)
        XCTAssertEqual(fromRemote.samples.count, 240)
    }
}
