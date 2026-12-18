import AVFoundation
import CoreGraphics
import CoreVideo
@preconcurrency import LiveKitWebRTC

/// The picture timestamp the model reads back.
///
/// A user-data-unregistered SEI carrying the capture time in three parts: NTP
/// seconds and fraction, a monotonic microsecond count, and a sentinel. The same
/// value is what this client reports as `input_video_capture_ntp_ms`, which is
/// what every command update names when it refers to a picture.
enum SkydiveTiming {
    static func insert(in data: Data, stamp: Int64, micros: Int64) -> Data? {
        guard data.count >= 4, stamp > 0, micros >= 0 else { return nil }
        let slice = data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int? in
            for i in 0...(bytes.count - 4) where bytes[i] == 0 && bytes[i + 1] == 0 &&
                bytes[i + 2] == 1 && (1...5).contains(bytes[i + 3] & 31) {
                return i > 0 && bytes[i - 1] == 0 ? i - 1 : i
            }
            return nil
        }
        guard let slice else { return nil }
        var fields: [UInt8] = [5, 40, 0x76, 0x8b, 0xb5, 0x8b, 0x6d, 0x65, 0x47, 0x3f, 0xa6, 0x8d,
                               83, 84, 73, 77, 69, 3]
        let fraction = (((stamp % 1000) << 32) + 999) / 1000
        withUnsafeBytes(of: UInt32(truncatingIfNeeded: stamp / 1000).bigEndian) { fields += $0 }
        withUnsafeBytes(of: UInt32(fraction).bigEndian) { fields += $0 }
        withUnsafeBytes(of: micros.bigEndian) { fields += $0 }
        withUnsafeBytes(of: Int64.min.bigEndian) { fields += $0 }
        var nal = Data([0, 0, 0, 1, 6])
        var zeros = 0
        for byte in fields {
            if zeros == 2 && byte <= 3 { nal.append(3); zeros = 0 }
            nal.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        nal.append(0x80)
        var output = data
        output.insert(contentsOf: nal, at: data.startIndex + slice)
        return output
    }
}

/// Wall-clock milliseconds in the NTP era, the value the peer compares against.
enum PictureClock {
    static let epoch = Int64(Date().timeIntervalSince1970 * 1000) + 2_208_988_800_000
    static let start = ProcessInfo.processInfo.systemUptime

    static var micros: Int64 { Int64((ProcessInfo.processInfo.systemUptime - start) * 1_000_000) }
    static var stamp: Int64 { epoch + micros / 1000 }
}

/// Pairs each encoded picture with the capture stamp the source frame carried,
/// then rewrites the bitstream so the peer can name that picture back to us.
/// One encoded picture: the capture stamp and the input window it belongs to.
struct H264Picture {
    let stamp: Int64
    let window: Int
}

private final class TimedEncoder: NSObject, LKRTCVideoEncoder {
    let base: LKRTCVideoEncoder
    let encoded: (H264Picture, Int, Int) -> Void
    /// The capture generation to name a frame whose buffer arrived without the
    /// attachment. Never a made-up value: an unknown window would retire the
    /// picture the kernel is working on.
    let window: () -> Int
    private let lock = NSLock()
    private var pending: [Int32: H264Picture] = [:]
    private var last: Int64 = 0

    init(_ base: LKRTCVideoEncoder, window: @escaping () -> Int,
         encoded: @escaping (H264Picture, Int, Int) -> Void) {
        self.base = base
        self.window = window
        self.encoded = encoded
    }

    func setCallback(_ callback: RTCVideoEncoderCallback?) {
        guard let callback else { base.setCallback(nil); return }
        base.setCallback { [weak self] image, info in
            guard let self else { return false }
            let mapped = self.lock.withLock {
                self.pending.removeValue(forKey: Int32(bitPattern: image.timeStamp))
            }
            // A dropped capture still has to name a fresh picture: never repeat
            // or go backwards, and keep the SEI and the report identical.
            let stamp = max(mapped?.stamp ?? PictureClock.stamp, self.lock.withLock { self.last } + 1)
            self.lock.withLock { self.last = stamp }
            guard let timed = SkydiveTiming.insert(in: image.buffer, stamp: stamp, micros: PictureClock.micros)
            else { return false }
            image.buffer = timed
            // A resized or converted buffer can lose its CV attachment. Keep the
            // live generation rather than inventing one.
            let picture = H264Picture(stamp: stamp, window: mapped?.window ?? self.window())
            self.encoded(picture, Int(image.encodedWidth), Int(image.encodedHeight))
            return callback(image, info)
        }
    }

    func encode(_ frame: LKRTCVideoFrame, codecSpecificInfo info: LKRTCCodecSpecificInfo?,
                frameTypes: [NSNumber]) -> Int {
        if let pixel = (frame.buffer as? LKRTCCVPixelBuffer)?.pixelBuffer,
           let stamp = CVBufferCopyAttachment(pixel, JoyridePictureStamp.stampKey, nil) as? NSNumber,
           let window = CVBufferCopyAttachment(pixel, JoyridePictureStamp.windowKey, nil) as? NSNumber {
            lock.withLock {
                if pending.count >= 64 { pending.removeAll() }
                pending[frame.timeStamp] = H264Picture(stamp: stamp.int64Value, window: window.intValue)
            }
        }
        return base.encode(frame, codecSpecificInfo: info, frameTypes: frameTypes)
    }

    func startEncode(with settings: LKRTCVideoEncoderSettings, numberOfCores: Int32) -> Int {
        base.startEncode(with: settings, numberOfCores: numberOfCores)
    }
    func release() -> Int { base.release() }
    func setBitrate(_ bitrate: UInt32, framerate: UInt32) -> Int32 {
        base.setBitrate(bitrate, framerate: framerate)
    }
    func implementationName() -> String { base.implementationName() }
    func scalingSettings() -> LKRTCVideoEncoderQpThresholds? { base.scalingSettings() }
    var resolutionAlignment: Int { base.resolutionAlignment }
    var applyAlignmentToAllSimulcastLayers: Bool { base.applyAlignmentToAllSimulcastLayers }
    var supportsNativeHandle: Bool { base.supportsNativeHandle }
}

enum JoyridePictureStamp {
    static let stampKey = "JoyridePicture" as CFString
    static let windowKey = "JoyrideWindow" as CFString

    static func mark(_ pixel: CVPixelBuffer, stamp: Int64, window: Int) {
        CVBufferSetAttachment(pixel, stampKey, NSNumber(value: stamp), .shouldPropagate)
        CVBufferSetAttachment(pixel, windowKey, NSNumber(value: window), .shouldPropagate)
    }
}

/// H.264 only: the endpoint refuses anything else and a default factory offers VP8.
final class H264Encoders: LKRTCDefaultVideoEncoderFactory {
    var encoded: ((H264Picture, Int, Int) -> Void)?
    var window: () -> Int = { 0 }
    override func createEncoder(_ info: LKRTCVideoCodecInfo) -> LKRTCVideoEncoder? {
        guard let base = super.createEncoder(info) else { return nil }
        guard let encoded else { return base }
        return TimedEncoder(base, window: window, encoded: encoded)
    }
    override func supportedCodecs() -> [LKRTCVideoCodecInfo] {
        super.supportedCodecs().filter { $0.name == kLKRTCVideoCodecH264Name }
    }
}

final class H264Decoders: LKRTCDefaultVideoDecoderFactory {
    override func supportedCodecs() -> [LKRTCVideoCodecInfo] {
        super.supportedCodecs().filter { $0.name == kLKRTCVideoCodecH264Name }
    }
}

/// Pushes a captured screen frame into the video source.
final class PushCapturer: LKRTCVideoCapturer {
    func push(_ pixel: CVPixelBuffer, timestampNs: Int64) {
        let frame = LKRTCVideoFrame(buffer: LKRTCCVPixelBuffer(pixelBuffer: pixel),
                                    rotation: ._0, timeStampNs: timestampNs)
        delegate?.capturer(self, didCapture: frame)
    }
}
