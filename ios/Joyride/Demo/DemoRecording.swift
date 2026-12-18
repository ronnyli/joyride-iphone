import AVFoundation
import CoreImage

final class DemoRecording: @unchecked Sendable {
    static var now: Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }
    private let queue = DispatchQueue(label: "com.ronnyli.joyride.demo.writer", qos: .userInitiated)
    private let frameSlot = DispatchSemaphore(value: 1)
    private var timer: DispatchSourceTimer?
    private var movie: DemoMovie?
    private var latest: CIImage?
    private var changed = false
    private var lastDraw = 0.0
    private var gestures: [DemoGesture] = []
    private var ended = false
    private let url: URL
    private let started: @Sendable () -> Void
    private let completed: @Sendable (Result<URL?, Error>) -> Void

    init(url: URL, started: @escaping @Sendable () -> Void, completed: @escaping @Sendable (Result<URL?, Error>) -> Void) {
        self.url = url
        self.started = started
        self.completed = completed
    }

    func screen(_ pixel: CVPixelBuffer, orientation: CGImagePropertyOrientation) {
        guard frameSlot.wait(timeout: .now()) == .success else { return }
        let image = CIImage(cvPixelBuffer: pixel).oriented(orientation)
        let time = Self.now
        queue.async { [self] in
            defer { frameSlot.signal() }
            guard !ended else { return }
            latest = image
            changed = true
            guard movie == nil else { return }
            do {
                movie = try DemoMovie(url: url, size: image.extent.size, origin: time)
                try tick(time)
                let clock = DispatchSource.makeTimerSource(queue: queue)
                clock.schedule(deadline: .now(), repeating: .milliseconds(33), leeway: .milliseconds(3))
                clock.setEventHandler { [weak self] in
                    do { try self?.tick(Self.now) } catch { self?.fail(error) }
                }
                timer = clock
                clock.resume()
                started()
            } catch { fail(error) }
        }
    }

    func audio(_ samples: [Float], from source: DemoMovie.AudioSource, when: AVAudioTime) {
        let time = when.isHostTimeValid ? AVAudioTime.seconds(forHostTime: when.hostTime) : Self.now - Double(samples.count) / 24000
        queue.async { [self] in movie?.add(samples, from: source, at: time) }
    }

    func mark(command: [String: Any], sentAt time: Double) {
        queue.async { [self] in
            guard movie != nil else { return }
            DemoGesture.mark(command, at: time, in: &gestures)
        }
    }

    func mark(_ gesture: DemoGesture) {
        queue.async { [self] in
            if movie != nil { gestures.append(gesture) }
        }
    }

    private func tick(_ time: Double) throws {
        guard let movie, let latest else { return }
        try movie.flushAudio(until: time - 0.35)
        guard changed || !gestures.isEmpty || time - lastDraw >= 0.5 else { return }
        gestures.removeAll { $0.time + $0.duration + 0.32 <= time }
        changed = try !movie.render(latest, gestures: gestures, at: time)
        if !changed { lastDraw = time }
    }

    private func releaseFrames() {
        ended = true
        timer?.cancel()
        timer = nil
        latest = nil
        movie = nil
    }

    private func fail(_ error: Error) {
        movie?.writer.cancelWriting()
        releaseFrames()
        try? FileManager.default.removeItem(at: url)
        completed(.failure(error))
    }

    /// Nothing is kept when the person stops sharing before the movie started, or
    /// stops the recording: the writer is cancelled and the file removed.
    func cancel() {
        queue.async { [self] in
            guard !ended else { return }
            movie?.writer.cancelWriting()
            releaseFrames()
            try? FileManager.default.removeItem(at: url)
            completed(.success(nil))
        }
    }

    func finish() {
        let stop = Self.now
        queue.async { [self] in
            guard !ended else { return }
            guard let movie else {
                releaseFrames()
                completed(.success(nil))
                return
            }
            do {
                changed = true
                try tick(stop)
                try movie.finish(at: stop) { [completed] result in completed(result.map { Optional($0) }) }
                releaseFrames()
            } catch { fail(error) }
        }
    }
}
