import AVFoundation
import XCTest
@testable import Joyride

/// The demo movie and the spoken captions. Synthetic tones and simulated taps
/// only: no microphone, no call, no account.
final class DemoRecordingTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("joyride-movie-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func tone(_ hz: Double, seconds: Double, amplitude: Float = 0.5) -> [Float] {
        let count = Int(24_000 * seconds)
        return (0..<count).map { Float(sin(2 * .pi * hz * Double($0) / 24_000)) * amplitude }
    }

    /// Energy at one frequency, so a decoded track can be asked which tones it has.
    private func energy(_ samples: [Float], hz: Double) -> Double {
        guard samples.count > 512 else { return 0 }
        let omega = 2 * Double.pi * hz / 24_000
        var real = 0.0, imaginary = 0.0
        for (index, sample) in samples.enumerated() {
            real += Double(sample) * cos(omega * Double(index))
            imaginary += Double(sample) * sin(omega * Double(index))
        }
        return (real * real + imaginary * imaginary).squareRoot() / Double(samples.count)
    }

    // MARK: - gestures

    /// A drag is one contact: pressed, moved, released. Building a mark from a
    /// single command keeps only the press, which is the bug this pins down.
    func testPointerDownMoveUpIsDrawnAsOneLiftedContact() {
        var marks: [DemoGesture] = []
        DemoGesture.mark(["t": "pointer_down", "x": 5_000, "y": 5_000], at: 1.0, in: &marks)
        DemoGesture.mark(["t": "pointer_move", "x": 6_000, "y": 6_000, "ms": 100], at: 1.2, in: &marks)
        DemoGesture.mark(["t": "pointer_up"], at: 1.4, in: &marks)

        XCTAssertGreaterThanOrEqual(marks.count, 3, "down, the move, and the release each leave a mark")
        XCTAssertLessThan(marks[0].duration, 8, "the press was lifted by the release")
        XCTAssertEqual(marks[0].start.x, 0.5, accuracy: 0.0001)
        XCTAssertEqual(marks[0].start.y, 0.5, accuracy: 0.0001)
        for mark in marks { XCTAssertGreaterThan(mark.duration, 0) }
    }

    func testATapIsDrawnShortlyAfterItWasSentAndSwipeKeepsItsDuration() {
        let tap = DemoGesture(command: ["t": "tap", "x": 1_000, "y": 9_000], sentAt: 2)
        XCTAssertEqual(tap?.time ?? 0, 2.15, accuracy: 0.001)
        XCTAssertEqual(tap?.duration ?? 0, 0.25, accuracy: 0.001)
        XCTAssertEqual(tap?.start.y ?? 0, 0.9, accuracy: 0.0001)

        var marks: [DemoGesture] = []
        DemoGesture.mark(["t": "swipe", "x1": 0, "y1": 0, "x2": 10_000, "y2": 10_000, "ms": 400],
                         at: 3, in: &marks)
        XCTAssertEqual(marks.count, 1)
        XCTAssertEqual(marks[0].duration, 0.4, accuracy: 0.001)
        XCTAssertEqual(marks[0].start.x, 0)
        XCTAssertEqual(marks[0].end.x, 1)
    }

    // MARK: - the movie

    /// Builds a real movie with two different tones at two different times, then
    /// decodes it: the audio track must carry both, and the video must exist.
    func testTheMixedMovieCarriesBothVoicesAndDrawsTheTap() throws {
        let url = folder.appendingPathComponent("mixed.mp4")
        let movie = try DemoMovie(url: url, size: CGSize(width: 108, height: 234), origin: 0)

        // Microphone for the first 200 ms, the service voice for the next 200 ms.
        movie.add(tone(1_000, seconds: 0.2), from: .microphone, at: 0.0)
        movie.add(tone(2_000, seconds: 0.2), from: .playback, at: 0.2)
        // Spoken text over the same window as the service voice.
        movie.add(tone(3_000, seconds: 0.1), from: .spoken, at: 0.2)

        let gesture = try XCTUnwrap(DemoGesture(command: ["t": "tap", "x": 5_000, "y": 5_000], sentAt: 0.05))
        let black = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 108, height: 234))
        XCTAssertTrue(try movie.render(black, gestures: [gesture], at: 0.2))
        XCTAssertTrue(try movie.render(black, gestures: [gesture], at: 0.45))

        let finished = expectation(description: "encoder finished")
        var result: Result<URL, Error>?
        try movie.finish(at: 0.5) { result = $0; finished.fulfill() }
        wait(for: [finished], timeout: 20)
        let output = try XCTUnwrap(try result?.get(), "the movie must be written")

        let asset = AVURLAsset(url: output)
        let audio = try audioSamples(of: asset)
        XCTAssertGreaterThan(Double(audio.count), 24_000 * 0.3, "the audio track is not empty")
        let first = Array(audio.prefix(24_000 / 5))
        let second = Array(audio.dropFirst(24_000 / 5).prefix(24_000 / 5))
        XCTAssertGreaterThan(energy(first, hz: 1_000), energy(first, hz: 2_000), "the microphone tone leads")
        XCTAssertGreaterThan(energy(second, hz: 2_000), energy(second, hz: 1_000), "the service voice follows")
        XCTAssertGreaterThan(energy(second, hz: 3_000), 0.01, "and the spoken text is mixed in with it")

        let video = try videoFrames(of: asset)
        XCTAssertGreaterThanOrEqual(video.count, 2)
        XCTAssertEqual(asset.duration.seconds, 0.5, accuracy: 0.2)
    }

    /// A share that was cancelled before its first frame never becomes a file.
    @MainActor
    func testACancelledRecordingLeavesNothingBehind() async throws {
        let recorder = try DemoRecorder(in: folder)
        recorder.cancel()
        let outcome = await recorder.finish()
        if case let .success(url) = outcome { XCTAssertNil(url) } else { XCTFail("cancel is not a failure") }
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertTrue(leftovers.isEmpty, "no partial movie was left behind")
    }

    // MARK: - decoding helpers

    private func audioSamples(of asset: AVAsset) throws -> [Float] {
        let track = try XCTUnwrap(asset.tracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            var length = 0
            var pointer: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil,
                                              totalLengthOut: &length, dataPointerOut: &pointer) == noErr,
                  let pointer else { continue }
            let count = length / 2
            pointer.withMemoryRebound(to: Int16.self, capacity: count) { values in
                for index in 0..<count { samples.append(Float(values[index]) / 32_768) }
            }
        }
        return samples
    }

    private func videoFrames(of asset: AVAsset) throws -> [Double] {
        let track = try XCTUnwrap(asset.tracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var times: [Double] = []
        while let buffer = output.copyNextSampleBuffer() {
            times.append(CMSampleBufferGetPresentationTimeStamp(buffer).seconds)
        }
        return times
    }
}
