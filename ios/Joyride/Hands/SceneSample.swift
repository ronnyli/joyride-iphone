import CoreVideo
import Foundation

/// A cheap look at the live screen, used only at a click boundary.
///
/// It reads a fixed grid of pixels from the frame that was last pushed to WebRTC,
/// so nothing is written, nothing is kept beyond the current call, and it costs a
/// few hundred reads. The grid is small on purpose: it is meant to notice a whole
/// screen changing, not to describe what is on it.
struct SceneSample: Equatable {
    static let columns = 16
    static let rows = 18
    /// Above this fraction of changed cells, the scene is treated as different.
    static let broadChangeThreshold = 0.25
    /// Per-cell difference that counts as a change, out of 255.
    static let cellDelta = 24

    let cells: [UInt8]

    /// Fraction of cells that differ by more than `delta`. Different grid sizes
    /// count as a complete change, which is the safe answer.
    func changed(comparedTo other: SceneSample, delta: Int = SceneSample.cellDelta) -> Double {
        guard !cells.isEmpty, cells.count == other.cells.count else { return 1 }
        var changed = 0
        for index in cells.indices where abs(Int(cells[index]) - Int(other.cells[index])) > delta {
            changed += 1
        }
        return Double(changed) / Double(cells.count)
    }

    func isBroadChange(from other: SceneSample,
                       threshold: Double = SceneSample.broadChangeThreshold) -> Bool {
        changed(comparedTo: other) > threshold
    }

    /// What the capture is actually handing us. Recorded once per call so the
    /// format can be confirmed from the health file rather than assumed.
    static func format(of pixel: CVPixelBuffer) -> String {
        let code = CVPixelBufferGetPixelFormatType(pixel)
        let bytes = [UInt8((code >> 24) & 0xFF), UInt8((code >> 16) & 0xFF),
                     UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF)]
        let text = String(bytes: bytes.filter { $0 >= 32 && $0 < 127 }, encoding: .utf8) ?? ""
        return text.isEmpty ? String(code) : text
    }

    /// Reads the grid from a captured frame. Only the formats this app can meet
    /// are accepted, and the plane and stride are checked before any read. An
    /// unknown format returns nil, which disables the guard rather than guessing.
    static func read(_ pixel: CVPixelBuffer) -> SceneSample? {
        let type = CVPixelBufferGetPixelFormatType(pixel)
        let planar = type == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || type == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            || type == kCVPixelFormatType_420YpCbCr8Planar
            || type == kCVPixelFormatType_420YpCbCr8PlanarFullRange
        let packed = type == kCVPixelFormatType_32BGRA
        guard planar || packed else { return nil }

        guard CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }

        let width = CVPixelBufferGetWidth(pixel), height = CVPixelBufferGetHeight(pixel)
        guard width > 0, height > 0 else { return nil }

        let base: UnsafeMutableRawPointer?
        let bytesPerRow: Int
        let bytesPerPixel: Int
        if planar {
            // Luma plane only. It is stored at the frame's resolution.
            guard CVPixelBufferGetPlaneCount(pixel) > 0 else { return nil }
            base = CVPixelBufferGetBaseAddressOfPlane(pixel, 0)
            bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixel, 0)
            bytesPerPixel = 1
        } else {
            base = CVPixelBufferGetBaseAddress(pixel)
            bytesPerRow = CVPixelBufferGetBytesPerRow(pixel)
            bytesPerPixel = 4
        }
        guard let base, bytesPerRow >= width * bytesPerPixel else { return nil }

        var cells: [UInt8] = []
        cells.reserveCapacity(columns * rows)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        for row in 0..<rows {
            let y = min(height - 1, (row * height) / rows)
            for column in 0..<columns {
                let x = min(width - 1, (column * width) / columns)
                let offset = y * bytesPerRow + x * bytesPerPixel
                if planar {
                    cells.append(bytes[offset])                     // luma
                } else {
                    let blue = Int(bytes[offset]), green = Int(bytes[offset + 1])
                    let red = Int(bytes[offset + 2])
                    cells.append(UInt8((red + green + blue) / 3))
                }
            }
        }
        return SceneSample(cells: cells)
    }
}
