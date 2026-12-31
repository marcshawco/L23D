import CoreGraphics
import Foundation
import Testing
@testable import L23D

struct LightMapTests {
    private func srgb(_ v: Double) -> Double { v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055 }

    /// Builds an RGB PNG from a function of (x, y from the top) → 0...255.
    private func png(_ w: Int, _ h: Int, _ value: (Int, Int) -> [Double]) throws -> Data {
        var bytes = [UInt8]()
        for y in 0..<h { for x in 0..<w { bytes += value(x, y).map { UInt8(max(0, min(255, $0.rounded()))) } } }
        let image = try #require(CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: w * 3,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        return try #require(ImageCoding.png(image))
    }

    /// Light that is dim and warm at the top-left, bright and cool at the bottom-right.
    private func light(_ u: Double, _ v: Double) -> [Double] { [0.5 + 0.5 * u, 0.4 + 0.6 * v, 0.3 + 0.35 * (u + v)] }
    private func lightPNG(_ size: Int = 64) throws -> Data {
        try png(size, size) { x, y in
            light((Double(x) + 0.5) / Double(size), (Double(y) + 0.5) / Double(size)).map { ($0 / 4).squareRoot() * 255 }
        }
    }
    private let paint = [0.6, 0.3, 0.45]
    /// The paint above, seen under that light.
    private func scanned(_ w: Int, _ h: Int) throws -> TextureData {
        let data = try png(w, h) { x, y in
            zip(paint, light((Double(x) + 0.5) / Double(w), (Double(y) + 0.5) / Double(h))).map { srgb($0 * $1) * 255 }
        }
        return try #require(TextureData(encoded: data))
    }

    private func pixels(_ texture: TextureData) throws -> [UInt8] {
        let image = try #require(texture.cgImage())
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            .draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return bytes
    }

    /// Largest difference from the flat paint color, in 0–255 steps.
    private func error(_ texture: TextureData) throws -> Double {
        let bytes = try pixels(texture)
        return stride(from: 0, to: bytes.count, by: 4).reduce(0.0) { worst, i in
            (0..<3).reduce(worst) { max($0, abs(Double(bytes[i + $1]) - srgb(paint[$1]) * 255)) }
        }
    }

    @Test func dividesTheLightOut() throws {
        let encoded = try lightPNG()
        let map = try #require(LightMap(png: encoded))
        // Texture sizes differ from the map's on purpose, and aren't square.
        let before = try scanned(300, 170)
        #expect(try error(before) > 40)
        let after = try #require(map.removed(from: before))
        #expect(after.width == 300 && after.height == 170)
        let worst = try error(after)
        #expect(worst < 5)
    }

    private func modelWithLight() throws -> (model: URL, clean: Data) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "light-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var mesh = try SampleModel.meshData()
        mesh.material.baseColor = try scanned(256, 256)
        let model = folder.appending(path: "model.usdz")
        try USDZWriter.write(mesh, to: model, name: "Lit")
        return (model, try Data(contentsOf: model))
    }

    @Test func embeddingKeepsEveryOtherFile() throws {
        let (model, original) = try modelWithLight()
        defer { try? FileManager.default.removeItem(at: model.deletingLastPathComponent()) }
        #expect(!LightMap.exists(in: model))
        #expect(LightMap.load(from: model) == nil)
        try LightMap.embed(lightPNG(), in: model)
        try LightMap.embed(lightPNG(32), in: model) // again: replaces, doesn't pile up
        #expect(LightMap.exists(in: model))
        #expect(LightMap.load(from: model)?.width == 32)
        let old = ZipReader.storedEntries(in: original), new = ZipReader.storedEntries(in: try Data(contentsOf: model))
        #expect(new.map(\.name) == old.map(\.name) + [LightMap.fileName])
        #expect(zip(old, new).allSatisfy { $0.data == $1.data })
        #expect(try MeshLoader.load(url: model).material.baseColor != nil)
    }

    @Test func badMapsAreRefused() throws {
        let (model, original) = try modelWithLight()
        defer { try? FileManager.default.removeItem(at: model.deletingLastPathComponent()) }
        #expect(throws: (any Error).self) { try LightMap.embed(Data("not a picture".utf8), in: model) }
        #expect(try Data(contentsOf: model) == original, "a refused map leaves the model alone")
    }

    @Test(arguments: [ExportOptions.Format.glb, .unreal, .obj, .usdz]) func exportsFollowTheSwitch(format: ExportOptions.Format) throws {
        let (model, _) = try modelWithLight()
        let folder = model.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        try LightMap.embed(lightPNG(), in: model)
        for remove in [true, false] {
            var options = ExportOptions(format: format, pivot: .original)
            options.removeLighting = remove
            let file = try ExportService.exportNow(modelURL: model, realSize: nil, options: options, to: folder.appending(path: "out"))
            let found = try colorTexture(in: Data(contentsOf: file), format: format)
            let texture = try #require(found)
            let worst = try error(texture)
            #expect(remove ? worst < 5 : worst > 40)
        }
    }

    private func colorTexture(in file: Data, format: ExportOptions.Format) throws -> TextureData? {
        if format == .glb || format == .unreal {
            // The only picture in this model: from the PNG signature on.
            let start = try #require(file.range(of: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))?.lowerBound)
            return TextureData(encoded: Data(file[start...]))
        }
        return ZipReader.storedEntries(in: file)
            .first { $0.name.hasSuffix(".png") && $0.name != LightMap.fileName }
            .flatMap { TextureData(encoded: $0.data) }
    }
}
