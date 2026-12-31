import CoreGraphics
import Foundation
import ImageIO

/// Tells whether someone on a swivel chair really turned all the way around.
/// The spin is timed, so the app only knows how long it took, not how far the person turned.
///
/// It compares every photo with the first one. During a turn the difference goes up to the side
/// view, down a bit at the back (a similar outline), up again at the other side, and then down
/// toward the front. A turn that stopped early never gets to the last part.
///
/// Tuned on computer-made people, not real ones yet. Someone whose back looks just like their front
/// passes after half a turn: a missed warning is better than a false one.
enum SpinTurn {
    /// A tiny color picture of the person, with everything else black.
    struct Look: Sendable, Equatable {
        static let side = 12
        /// Red, green, blue (0...1) for each pixel, already dimmed where the person covers only part of it.
        var color: [Float]
        /// How much of each pixel the person fills (0...1).
        var cover: [Float]
    }

    /// Photos needed for an answer.
    static let minimumPhotos = 15

    /// 0 = the same view; around 1 = nothing in common. A shift of one pixel (8% of the photo) is
    /// forgiven, since people sway on a chair.
    static func difference(_ a: Look, _ b: Look) -> Double {
        let side = Look.side
        var best = Float.infinity
        for dy in -1...1 {
            for dx in -1...1 {
                var apart: Float = 0, area: Float = 0
                for y in 0..<side {
                    for x in 0..<side {
                        let i = y * side + x
                        let inside = (0..<side).contains(y + dy) && (0..<side).contains(x + dx)
                        let j = (y + dy) * side + x + dx
                        area += max(a.cover[i], inside ? b.cover[j] : 0)
                        for c in 0..<3 { apart += abs(a.color[i * 3 + c] - (inside ? b.color[j * 3 + c] : 0)) }
                        apart += abs(a.cover[i] - (inside ? b.cover[j] : 0))
                    }
                }
                if area > 0 { best = min(best, apart / area) }
            }
        }
        return best.isFinite ? Double(best) : 1
    }

    /// False = the person stopped early. Nil = can't tell.
    static func isFull(_ looks: [Look]) -> Bool? {
        guard looks.count >= minimumPhotos else { return nil }
        return isFull(differences: looks.map { difference(looks[0], $0) })
    }

    /// Checks every spin at chest height; one full turn is enough. Nil = can't tell.
    /// Reads the saved photos, so call it off the main thread.
    static func isFull(_ frames: [PersonCaptureManifest.Frame], in folder: ScanFolder) -> Bool? {
        var answer: Bool?
        for spin in spins(in: frames) {
            // An even spread of 40 is plenty and keeps the wait short.
            let step = max(1, Double(spin.count) / 40)
            let looks = stride(from: 0, to: Double(spin.count), by: step).compactMap { position in
                let frame = spin[Int(position)]
                return frame.mask.flatMap {
                    Look(image: folder.root.appending(path: frame.image), mask: folder.root.appending(path: $0))
                }
            }
            guard let full = isFull(looks) else { continue }
            if full { return true }
            answer = false
        }
        return answer
    }

    /// Splits the photos into separate spins. The timer starts over with each one, so its slice drops.
    static func spins(in frames: [PersonCaptureManifest.Frame]) -> [[PersonCaptureManifest.Frame]] {
        var spins: [[PersonCaptureManifest.Frame]] = []
        for frame in frames where frame.ring == 1 {
            if let last = spins.last?.last, frame.slice >= last.slice {
                spins[spins.count - 1].append(frame)
            } else {
                spins.append([frame])
            }
        }
        return spins
    }

    /// `differences` = how much each photo differs from the first one, in the order they were taken.
    static func isFull(differences raw: [Double]) -> Bool? {
        guard raw.count >= minimumPhotos else { return nil }
        // The middle value of three hides single odd photos.
        let curve = raw.indices.map { i in
            i == 0 || i == raw.count - 1 ? raw[i] : [raw[i - 1], raw[i], raw[i + 1]].sorted()[1]
        }
        guard let top = curve.max(), top > 0.15 else { return nil } // looks the same from every side

        // Back to nearly the first view.
        let away = curve.firstIndex { $0 >= 0.7 * top } ?? 0
        if curve[away...].contains(where: { $0 <= 0.35 * top }) { return true }

        // Side view, back view, other side, and at least halfway down again.
        let step = 0.12 * top
        var peak = curve[0], dip = Double.infinity, second = 0.0
        for value in curve {
            if dip.isInfinite {
                peak = max(peak, value)
                if peak >= 0.7 * top, value <= peak - step { dip = value }
            } else if second == 0 {
                dip = min(dip, value)
                if value >= dip + step { second = value }
            } else {
                second = max(second, value)
                if value <= second - max(step, 0.5 * (second - dip)) { return true }
            }
        }
        return false
    }
}

extension SpinTurn.Look {
    init?(image: URL, mask: URL) {
        guard let photo = Self.pixels(image), let cutout = Self.pixels(mask) else { return nil }
        let side = Self.side, block = Self.block, full = side * block
        color = [Float](repeating: 0, count: side * side * 3)
        cover = [Float](repeating: 0, count: side * side)
        for y in 0..<full {
            for x in 0..<full where cutout[(y * full + x) * 4] > 127 {
                let small = y / block * side + x / block
                cover[small] += 1
                for c in 0..<3 { color[small * 3 + c] += Float(photo[(y * full + x) * 4 + c]) / 255 }
            }
        }
        guard cover.contains(where: { $0 > 0 }) else { return nil }
        let scale = 1 / Float(block * block)
        color = color.map { $0 * scale }
        cover = cover.map { $0 * scale }
    }

    /// Each small pixel is the average of this many photo pixels in both directions.
    private static let block = 8

    private static func pixels(_ url: URL) -> [UInt8]? {
        let side = side * block
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: side * 2,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return drawn ? pixels : nil
    }
}
