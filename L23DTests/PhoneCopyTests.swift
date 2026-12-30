import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import L23D

struct PhoneCopyTests {
    /// Left half dark, right half light, in any pixel format.
    private func picture(_ side: Int, gray: Bool, bits: Int = 8) throws -> CGImage {
        let space = gray ? CGColorSpace(name: CGColorSpace.linearGray)! : CGColorSpace(name: CGColorSpace.sRGB)!
        var info = (gray ? CGImageAlphaInfo.none : .noneSkipLast).rawValue
        if bits == 16 { info |= CGBitmapInfo.byteOrder16Little.rawValue }
        let context = try #require(CGContext(
            data: nil, width: side, height: side, bitsPerComponent: bits, bytesPerRow: 0, space: space, bitmapInfo: info
        ))
        func fill(_ value: CGFloat, _ rect: CGRect) {
            let parts = gray ? [value, 1] : [value, value / 2, 1 - value, 1]
            context.setFillColor(CGColor(colorSpace: space, components: parts)!)
            context.fill(rect)
        }
        fill(0.2, CGRect(x: 0, y: 0, width: side / 2, height: side))
        fill(0.8, CGRect(x: side / 2, y: 0, width: side - side / 2, height: side))
        return try #require(context.makeImage())
    }

    private func image(_ data: Data) throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    /// First channel at (x, y) as 0...1, straight from the file's numbers.
    private func value(_ image: CGImage, _ x: Int, _ y: Int) throws -> Double {
        let bytes = try #require(image.dataProvider?.data as Data?)
        let i = y * image.bytesPerRow + x * image.bitsPerPixel / 8
        guard image.bitsPerComponent == 16 else { return Double(bytes[i]) / 255 }
        let little = image.bitmapInfo.contains(.byteOrder16Little)
        let (low, high) = little ? (bytes[i], bytes[i + 1]) : (bytes[i + 1], bytes[i])
        return Double(UInt16(high) << 8 | UInt16(low)) / 65535
    }

    @Test(arguments: [(true, 8), (false, 8), (true, 16), (false, 16)])
    func shrinkingKeepsNumbersAndFormat(gray: Bool, bits: Int) throws {
        let png = try #require(ImageCoding.png(picture(512, gray: gray, bits: bits)))
        let data = try #require(ImageCoding.shrunk(png, maxSide: 128))
        let small = try image(data)
        #expect(small.width == 128 && small.height == 128)
        #expect(small.bitsPerComponent == bits)
        #expect((small.colorSpace?.model == .monochrome) == gray)
        let left = try value(small, 20, 64), right = try value(small, 108, 64)
        #expect(abs(left - 0.2) < 0.01)
        #expect(abs(right - 0.8) < 0.01)
        #expect(ImageCoding.shrunk(data, maxSide: 128) == nil, "already small enough")
    }

    /// "Max texture size" covers gray textures (roughness, occlusion) as well as color ones.
    @Test func exportShrinksGrayTexturesToo() throws {
        let gray = try #require(TextureData(image: picture(512, gray: true)))
        #expect(ExportService.downscaled(gray, maxSide: 128).width == 128)
    }

    private func model(side: Int) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "copy-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var mesh = try SampleModel.meshData()
        mesh.material.baseColor = TextureData(image: try picture(side, gray: false))
        mesh.material.roughness = TextureData(image: try picture(side, gray: true))
        let model = folder.appending(path: "model-ultra.usdz")
        try USDZWriter.write(mesh, to: model, name: "Big")
        return model
    }

    @Test func heavyModelGetsALighterCopy() throws {
        let model = try model(side: PhoneCopy.maxTextureSide + 512)
        defer { try? FileManager.default.removeItem(at: model.deletingLastPathComponent()) }
        let original = try Data(contentsOf: model)
        let made = try PhoneCopy.make(from: model)
        let copy = try #require(made)
        #expect(PhoneCopy.existing(for: model) == copy)
        #expect(try Data(contentsOf: model) == original, "the full model isn't touched")

        let old = ZipReader.storedEntries(in: original), new = ZipReader.storedEntries(in: try Data(contentsOf: copy))
        #expect(old.map(\.name) == new.map(\.name))
        #expect(old.first?.data == new.first?.data, "same geometry and materials")
        let before = try MeshLoader.load(url: model), after = try MeshLoader.load(url: copy)
        #expect(after.triangleCount == before.triangleCount)
        #expect(after.material.baseColor?.width == PhoneCopy.maxTextureSide)
        #expect(after.material.roughness?.width == PhoneCopy.maxTextureSide)

        // Built again: the old copy doesn't count anymore.
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(60)], ofItemAtPath: model.path(percentEncoded: false))
        #expect(PhoneCopy.existing(for: model) == nil)
    }

    @Test func lightModelIsSentAsItIs() throws {
        let model = try model(side: 256)
        defer { try? FileManager.default.removeItem(at: model.deletingLastPathComponent()) }
        #expect(try PhoneCopy.make(from: model) == nil)
        #expect(PhoneCopy.existing(for: model) == nil)
    }
}
