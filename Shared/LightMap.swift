import CoreGraphics
import Foundation

/// The light that fell on a subject while it was scanned, as a small picture in the model's own
/// texture layout. L23D HQ works it out in Blender and tucks it inside the .usdz as an extra
/// file. Dividing the color texture by it gives the subject's true colors.
///
/// Encoding (see `write_light_map` in l23d_scene.py): 8-bit RGB, light = (value / 255)² × 4.
struct LightMap: Sendable {
    static let fileName = "l23d_light.png"
    static let maxLight: Float = 4
    private static let sizeLimit = 4096

    let width: Int
    let height: Int
    /// Linear light, 3 values per pixel, top row first.
    private let values: [Float]

    init?(png: Data) {
        guard let image = TextureData(encoded: png)?.cgImage(),
              image.width > 0, image.height > 0, image.width <= Self.sizeLimit, image.height <= Self.sizeLimit,
              image.bitsPerComponent == 8, image.bitsPerPixel == 24 || image.bitsPerPixel == 32,
              let bytes = image.dataProvider?.data as Data? else { return nil }
        // Raw bytes on purpose: these are numbers, not colors, so no color management.
        let step = image.bitsPerPixel / 8, rowBytes = image.bytesPerRow
        guard bytes.count >= rowBytes * (image.height - 1) + image.width * step else { return nil }
        let width = image.width, height = image.height
        let decode = (0..<256).map { value -> Float in
            let v = Float(value) / 255
            return max(v * v * Self.maxLight, 0.01)
        }
        var values = [Float]()
        values.reserveCapacity(width * height * 3)
        bytes.withUnsafeBytes { raw in
            for y in 0..<height {
                for x in 0..<width {
                    for c in 0..<3 { values.append(decode[Int(raw[y * rowBytes + x * step + c])]) }
                }
            }
        }
        self.width = width
        self.height = height
        self.values = values
    }

    // MARK: - Inside a .usdz

    /// Quick look at the file list at the end of the package, without reading the whole model.
    static func exists(in model: URL) -> Bool {
        guard let file = try? Data(contentsOf: model, options: .mappedIfSafe) else { return false }
        return file.suffix(8192).range(of: Data(fileName.utf8)) != nil
    }

    static func load(from model: URL) -> LightMap? {
        guard exists(in: model), let archive = try? Data(contentsOf: model, options: .mappedIfSafe) else { return nil }
        return ZipReader.storedEntries(in: archive).first { $0.name == fileName }.flatMap { LightMap(png: $0.data) }
    }

    /// Adds the map to a .usdz (replacing an older one). Everything else stays byte for byte.
    static func embed(_ png: Data, in model: URL) throws {
        let archive = try Data(contentsOf: model)
        let entries = ZipReader.storedEntries(in: archive)
        // Never drop a file we couldn't read.
        guard !entries.isEmpty, entries.count == ZipReader.entryCount(in: archive), LightMap(png: png) != nil else {
            throw MeshError.unreadable("can't add the light map")
        }
        var zip = ZipWriter(alignment: 64)
        for entry in entries where entry.name != fileName { zip.add(name: entry.name, data: entry.data) }
        zip.add(name: fileName, data: png)
        try zip.finish().write(to: model, options: .atomic)
    }

    // MARK: - Removing the light

    /// The color texture with the light divided out. Works at any texture size.
    func removed(from texture: TextureData) -> TextureData? {
        guard let image = texture.cgImage() else { return nil }
        let w = image.width, h = image.height
        // Stay in the texture's own color space, so the numbers are the ones Blender saw.
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let context = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ), let base = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        let toLinear = (0..<256).map { value -> Float in
            let v = Float(value) / 255
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        let steps = 16383
        let toSRGB = (0...steps).map { value -> UInt8 in
            let v = Float(value) / Float(steps)
            return UInt8((v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055) * 255 + 0.5)
        }
        let columns = Self.samples(count: w, over: width)
        let rows = Self.samples(count: h, over: height)
        let pixels = Pixels(base: base.assumingMemoryBound(to: UInt8.self))
        values.withUnsafeBufferPointer { light in
            let light = Light(base: light.baseAddress!)
            DispatchQueue.concurrentPerform(iterations: h) { y in
                let row = rows[y]
                let line = pixels.base + y * w * 4
                let top = light.base + row.low * width * 3, bottom = light.base + row.high * width * 3
                for x in 0..<w {
                    let column = columns[x]
                    for c in 0..<3 {
                        let left = column.low * 3 + c, right = column.high * 3 + c
                        let a = top[left] + (top[right] - top[left]) * column.part
                        let b = bottom[left] + (bottom[right] - bottom[left]) * column.part
                        let color = toLinear[Int(line[x * 4 + c])] / (a + (b - a) * row.part)
                        line[x * 4 + c] = toSRGB[Int(min(color, 1) * Float(steps) + 0.5)]
                    }
                }
            }
        }
        guard let result = context.makeImage(),
              let data = texture.isJPEG ? ImageCoding.jpeg(result, quality: 0.95) : ImageCoding.png(result) else { return nil }
        return TextureData(data: data, width: w, height: h, isJPEG: texture.isJPEG)
    }

    /// For each of `count` pixels: the two map pixels it falls between, and how far along.
    private static func samples(count: Int, over size: Int) -> [(low: Int, high: Int, part: Float)] {
        (0..<count).map { i in
            let position = max(0, min(Float(size - 1), (Float(i) + 0.5) / Float(count) * Float(size) - 0.5))
            let low = Int(position)
            return (low, min(low + 1, size - 1), position - Float(low))
        }
    }

    // Each row is only touched by one thread.
    private struct Pixels: @unchecked Sendable { let base: UnsafeMutablePointer<UInt8> }
    private struct Light: @unchecked Sendable { let base: UnsafePointer<Float> }
}
