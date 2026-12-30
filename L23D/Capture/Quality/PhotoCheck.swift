import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import VideoToolbox

/// How one photo scores: blur, surface detail, and blown-out areas.
/// Only the middle of the photo counts, because that's where the subject is.
struct PhotoStats: Codable, Sendable, Equatable {
    /// 0 = crisp, 1 = very blurry: how wide the photo's sharpest edges are smeared.
    /// Nil when there are too few edges to tell.
    var blur: Double?
    /// Share of pixels next to a clear edge (0...1). Near zero = plain surface, or blurred away.
    var detail: Double
    /// Share of pixels that are pure white (0...1).
    var blownOut: Double

    /// Tested on photos blurred on purpose, with camera noise added: sharp ones score about 0.25,
    /// and 0.65 is a smear of roughly 4 pixels in a 12-megapixel photo.
    var isBlurry: Bool { (blur ?? 0) >= 0.65 }
    var isPlain: Bool { detail < 0.003 }
    var isTooBright: Bool { blownOut > 0.10 }
}

enum PhotoCheck {
    /// Photos are shrunk to this width first, so scores mean the same for every camera format.
    static let workingWidth = 2048
    /// An edge is a brightness change of at least `edgeContrast` across `2 * reach` pixels.
    private static let reach = 6
    private static let edgeContrast = 24
    /// Neighbor lines averaged on each side to hide camera noise.
    private static let smoothing = 3
    /// Fewer edges than this in one direction and its blur can't be judged.
    private static let minimumEdges = 200

    static func stats(gray: [UInt8], width: Int, height: Int) -> PhotoStats? {
        let x0 = width / 5, x1 = width - width / 5
        let y0 = height / 5, y1 = height - height / 5
        guard width >= 40, height >= 40, gray.count >= width * height, x0 > reach, y0 > reach else { return nil }

        return gray.withUnsafeBufferPointer { p in
            var white = 0, edges = 0, count = 0
            var blurs: [Double] = []

            for (axis, step) in [1, width].enumerated() {
                let lines = axis == 0 ? y0..<y1 : x0..<x1
                let along = axis == 0 ? x0..<x1 : y0..<y1
                let lineStep = axis == 0 ? width : 1
                // How much of each edge's contrast happens within 2 pixels, in 2.5% bins.
                var histogram = [Int](repeating: 0, count: 41)
                var found = 0
                // One line of pixels, averaged with its neighbor lines: hides camera noise, keeps edges.
                var row = [Int](repeating: 0, count: along.count + 2 * reach)
                // Every second line is plenty.
                for line in stride(from: lines.lowerBound, to: lines.upperBound, by: 2) {
                    for k in row.indices {
                        let at = line * lineStep + (along.lowerBound - reach + k) * step
                        var sum = 0
                        for side in -smoothing...smoothing { sum += Int(p[at + side * lineStep]) }
                        row[k] = sum
                    }
                    if axis == 0 {
                        for i in along {
                            if p[line * width + i] >= 252 { white += 1 }
                        }
                    }
                    count += along.count
                    for k in reach..<(row.count - reach) {
                        let contrast = abs(row[k + reach] - row[k - reach])
                        guard contrast >= edgeContrast * (2 * smoothing + 1) else { continue }
                        edges += 1
                        // Only count an edge at its center: the steepest spot nearby.
                        let slope = abs(row[k + 1] - row[k - 1])
                        guard slope > 0, slope >= abs(row[k + 2] - row[k]), slope >= abs(row[k] - row[k - 2]) else { continue }
                        histogram[min(40, slope * 40 / contrast)] += 1
                        found += 1
                    }
                }
                guard found >= minimumEdges else { continue }
                // Judge by the sharpest twentieth: soft shading and out-of-focus background don't count against a photo.
                var remaining = found / 20
                var bin = 40
                while bin > 0, histogram[bin] <= remaining {
                    remaining -= histogram[bin]
                    bin -= 1
                }
                blurs.append(1 - Double(bin) / 40)
            }
            let pixels = Double(max(count, 1))
            return PhotoStats(
                // The blurrier direction decides: motion blur only smears one way.
                blur: blurs.max(), detail: Double(edges) / pixels,
                blownOut: 2 * Double(white) / pixels // `pixels` counts both directions
            )
        }
    }

    static func stats(for image: CGImage) -> PhotoStats? {
        let scale = min(1, Double(workingWidth) / Double(max(image.width, image.height)))
        let width = Int(Double(image.width) * scale), height = Int(Double(image.height) * scale)
        guard width > 0, height > 0 else { return nil }
        var gray = [UInt8](repeating: 0, count: width * height)
        let drawn = gray.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? stats(gray: gray, width: width, height: height) : nil
    }

    static func stats(for url: URL) -> PhotoStats? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: workingWidth,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return stats(for: image)
    }

    static func stats(for buffer: CVPixelBuffer) -> PhotoStats? {
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
        return image.flatMap { stats(for: $0) }
    }
}

/// Checks the photos in a scan folder and remembers the results, so a second look is quick.
actor PhotoInspector {
    /// More than this and an even spread is checked instead, to keep the wait short.
    static let limit = 60
    private var known: [String: PhotoStats] = [:]

    func check(_ directory: URL) -> [PhotoStats] {
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["heic", "jpg", "jpeg", "png"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let step = max(1, Double(files.count) / Double(Self.limit))
        var results: [PhotoStats] = []
        var position = 0.0
        while Int(position) < files.count {
            let file = files[Int(position)]
            position += step
            // A photo that is still being written can't be read yet; it's picked up next time.
            guard let stats = known[file.lastPathComponent] ?? PhotoCheck.stats(for: file) else { continue }
            known[file.lastPathComponent] = stats
            results.append(stats)
        }
        return results
    }
}
