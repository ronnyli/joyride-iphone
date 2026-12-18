import AVFoundation
import CoreImage
import UIKit

struct DemoGesture {
    let start: CGPoint
    let end: CGPoint
    private(set) var duration: Double
    let time: Double
    private var holding = false

    private init(_ start: CGPoint, _ end: CGPoint, at time: Double, duration: Double) {
        self.start = start
        self.end = end
        self.time = time
        self.duration = duration
    }

    init?(command: [String: Any], sentAt time: Double) {
        var marks = [DemoGesture]()
        Self.mark(command, at: time, in: &marks)
        guard let first = marks.first else { return nil }
        self = first
    }

    // Movie times approximate the board's motion. Never draw onto a frame sent to the agent.
    static func mark(_ command: [String: Any], at time: Double, in marks: inout [DemoGesture]) {
        func point(_ x: Any?, _ y: Any?) -> CGPoint? {
            guard let x = x as? Int, let y = y as? Int,
                  (0...10000).contains(x), (0...10000).contains(y) else { return nil }
            return CGPoint(x: Double(x) / 10000, y: Double(y) / 10000)
        }
        func seconds(_ key: String) -> Double { Double(command[key] as? Int ?? 0) / 1000 }
        func hold(_ p: CGPoint, at: Double) -> Self {
            var mark = Self(p, p, at: at, duration: 8)
            mark.holding = true
            return mark
        }
        let duration = seconds("ms")
        let target = point(command["x"], command["y"])
        switch command["t"] as? String {
        case "tap", "long_press", "double_tap", "pointer_down":
            guard let p = target else { return }
            let first = time + 0.15
            switch command["t"] as? String {
            case "double_tap":
                marks.append(Self(p, p, at: first, duration: 0.07))
                marks.append(Self(p, p, at: first + 0.16, duration: 0.07))
            case "pointer_down": marks.append(hold(p, at: first))
            case "long_press": marks.append(Self(p, p, at: first, duration: duration))
            default: marks.append(Self(p, p, at: first, duration: 0.25))
            }
        case "pointer_up", "pointer_move":
            guard let last = marks.last, last.holding else { return }
            marks[marks.count - 1].holding = false
            marks[marks.count - 1].duration = max(0.01, time - last.time)
            if let p = target, duration > 0 {
                marks.append(Self(last.end, p, at: time, duration: duration))
                marks.append(hold(p, at: time + duration))
            }
        case "swipe":
            guard let a = point(command["x1"], command["y1"]), let b = point(command["x2"], command["y2"]), duration > 0 else { return }
            marks.append(Self(a, b, at: time + 0.10, duration: duration))
        case "drag":
            guard let path = command["path"] as? [[Int]], path.count >= 2, duration > 0 else { return }
            let points = path.compactMap { $0.count == 2 ? point($0[0], $0[1]) : nil }
            guard points.count == path.count, let start = points.first, let end = points.last else { return }
            let before = seconds("before"), after = seconds("after")
            var at = time + 0.06
            if before > 0 { marks.append(Self(start, start, at: at, duration: before)) }
            at += before
            let interval = duration / Double(points.count - 1)
            for (a,b) in zip(points, points.dropFirst()) {
                marks.append(Self(a, b, at: at, duration: interval))
                at += interval
            }
            if after > 0 { marks.append(Self(end, end, at: at, duration: after)) }
        default: break
        }
    }

    func draw(in context: CGContext, rect: CGRect, at now: Double) {
        let elapsed = now - time
        guard elapsed >= 0, elapsed < duration + 0.32 else { return }
        func position(_ f: Double) -> CGPoint {
            CGPoint(x: rect.minX + (start.x + (end.x - start.x) * f) * rect.width,
                    y: rect.minY + (start.y + (end.y - start.y) * f) * rect.height)
        }
        let progress = min(1, elapsed / duration)
        let center = position(progress)
        let radius = min(rect.width, rect.height) * 0.038
        let circle = CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius)
        context.saveGState()
        context.setAlpha(min(1, (duration + 0.32 - elapsed) / 0.32))
        context.setLineCap(.round)
        context.setStrokeColor(red: 0.02, green: 0.24, blue: 0.52, alpha: 0.85)
        context.setLineWidth(radius * 0.4)
        if start != end {
            context.move(to: position(0))
            context.addLine(to: center)
            context.strokePath()
        }
        context.strokeEllipse(in: circle)
        context.setFillColor(red: 0, green: 0.65, blue: 1, alpha: 0.42)
        context.fillEllipse(in: circle)
        context.setStrokeColor(gray: 1, alpha: 1)
        context.setLineWidth(radius * 0.14)
        context.strokeEllipse(in: circle)
        context.restoreGState()
    }
}

final class DemoMovie {
    enum AudioSource { case microphone, playback, spoken }
    enum Failure: Error { case encoder, image, audio, timing }
    let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let audio: AVAssetWriterInput
    private let pixels: AVAssetWriterInputPixelBufferAdaptor
    private let context = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])
    private let bounds: CGRect
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: true)!
    private var nextSample = 0
    // One contiguous clock per source: the microphone, the service voice and the
    // spoken text each follow their own sample count, so jitter in one never
    // moves the others.
    private var ends: [AudioSource: Int] = [:]
    private var mix: [Float] = []
    private var lastFrame = CMTime.invalid
    let origin: Double

    init(url: URL, size: CGSize, origin: Double) throws {
        self.origin = origin
        let width = Int(size.width) & ~1, height = Int(size.height) & ~1
        guard width > 0, height > 0 else { throw Failure.image }
        bounds = CGRect(x: 0, y: 0, width: width, height: height)
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 10_000_000, AVVideoAllowFrameReorderingKey: false]
        ])
        audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 24000, AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64000
        ], sourceFormatHint: format.formatDescription)
        pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ])
        for input in [video, audio] {
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw Failure.encoder }
            writer.add(input)
        }
        guard writer.startWriting() else { throw writer.error ?? Failure.encoder }
        writer.startSession(atSourceTime: .zero)
    }

    func add(_ samples: [Float], from source: AudioSource, at time: Double) {
        guard !samples.isEmpty else { return }
        var start = Int(((time - origin) * format.sampleRate).rounded())
        var skip = 0
        if let end = ends[source] {
            // Each tap supplies continuous PCM, including silence. Follow the converted
            // sample count through timestamp jitter, but resync after a real interruption.
            let tolerance = Int(format.sampleRate * 0.04)
            if abs(start - end) <= tolerance {
                start = end
            } else if start < end {
                // A restarted tap can redeliver part of the previous time range.
                skip = end - start
            }
        }
        let offset = start - nextSample
        guard skip < samples.count, offset + samples.count > 0, offset + samples.count <= 24000 * 5 else { return }
        ends[source] = start + samples.count
        if mix.count < offset + samples.count {
            mix.append(contentsOf: repeatElement(0, count: offset + samples.count - mix.count))
        }
        for index in max(skip, -offset)..<samples.count { mix[index + offset] += samples[index] }
    }

    func flushAudio(until time: Double) throws {
        let target = Int(((time - origin) * 24000).rounded())
        while nextSample < target {
            guard audio.isReadyForMoreMediaData else {
                if writer.status != .writing || target - nextSample > 48000 { throw writer.error ?? Failure.audio }
                return
            }
            let count = min(2400, target - nextSample)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
                  let output = buffer.int16ChannelData?[0] else { throw Failure.audio }
            buffer.frameLength = AVAudioFrameCount(count)
            for i in 0..<count {
                let value = i < mix.count ? mix[i] : 0
                output[i] = Int16(max(-1, min(1, value * 0.85)) * 32767)
            }
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 24000),
                                            presentationTimeStamp: CMTime(value: Int64(nextSample), timescale: 24000),
                                            decodeTimeStamp: .invalid)
            var sample: CMSampleBuffer?
            var bytes = 2
            guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false,
                makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription, sampleCount: count,
                sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &bytes,
                sampleBufferOut: &sample) == noErr, let sample,
                CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: kCFAllocatorDefault,
                    blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: buffer.audioBufferList) == noErr,
                CMSampleBufferSetDataReady(sample) == noErr, audio.append(sample) else { throw writer.error ?? Failure.audio }
            mix.removeFirst(min(count, mix.count))
            nextSample += count
        }
    }

    @discardableResult
    func render(_ image: CIImage, gestures: [DemoGesture], at time: Double) throws -> Bool {
        let pts = CMTime(seconds: max(0, time - origin), preferredTimescale: 600)
        guard writer.status == .writing else { throw writer.error ?? Failure.encoder }
        guard video.isReadyForMoreMediaData, !lastFrame.isValid || pts > lastFrame else { return false }
        var result: CVPixelBuffer?
        guard let pool = pixels.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &result) == kCVReturnSuccess,
              let buffer = result else { throw Failure.image }
        let scale = min(bounds.width / image.extent.width, bounds.height / image.extent.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let centered = scaled.transformed(by: CGAffineTransform(translationX: bounds.midX - scaled.extent.midX,
                                                               y: bounds.midY - scaled.extent.midY))
        let canvas = centered.composited(over: CIImage(color: .black).cropped(to: bounds))
        context.render(canvas, to: buffer, bounds: bounds, colorSpace: CGColorSpaceCreateDeviceRGB())
        if !gestures.isEmpty {
            guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw Failure.image }
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let cg = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: Int(bounds.width), height: Int(bounds.height),
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) else {
                throw Failure.image
            }
            cg.translateBy(x: 0, y: bounds.height)
            cg.scaleBy(x: 1, y: -1)
            for gesture in gestures { gesture.draw(in: cg, rect: centered.extent, at: time) }
        }
        guard pixels.append(buffer, withPresentationTime: pts) else { throw writer.error ?? Failure.image }
        lastFrame = pts
        return true
    }

    func finish(at time: Double, completion: @escaping (Result<URL, Error>) -> Void) throws {
        guard lastFrame.isValid else { throw Failure.image }
        let end = max(time, origin + lastFrame.seconds + 1.0 / 600)
        try flushAudio(until: end)
        guard nextSample >= Int(((end - origin) * 24000).rounded()) else { throw Failure.audio }
        writer.endSession(atSourceTime: CMTime(seconds: end - origin, preferredTimescale: 24000))
        video.markAsFinished()
        audio.markAsFinished()
        writer.finishWriting { [writer] in
            if writer.status == .completed { completion(.success(writer.outputURL)) }
            else { completion(.failure(writer.error ?? Failure.encoder)) }
        }
    }
}
