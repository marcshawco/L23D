import Foundation
import ModelIO

/// A lighter copy of a Mac-built model for the iPhone.
///
/// An 8K texture takes about 256 MB once it is opened, and an Ultra model has four or more, which
/// can be too much for a phone. The copy has the same shape and materials with 4K textures: every
/// picture keeps its name inside the .usdz, so the model itself doesn't change. The full model
/// stays on the Mac.
///
/// A Raw model can also have millions of triangles and several color textures. For those, the Mac
/// builds a Full model from the same photos (the stand-in), and the copy is made from that.
enum PhoneCopy {
    static let maxTextureSide = 4096
    /// The displacement map. Nothing on the iPhone uses it, so it can be small.
    static let maxReliefSide = 1024
    /// More triangles than this are too many to view and export on a phone.
    static let maxTriangles = 500_000
    /// Progress text while the copy is made.
    static let stage = "Making a lighter copy for the iPhone"

    /// Where the copy of `model` goes: next to it. Doesn't start with "model-", so it is never
    /// mistaken for the full one.
    static func url(for model: URL) -> URL {
        model.deletingLastPathComponent().appending(path: "phone-" + model.lastPathComponent)
    }

    /// Where the builder puts the stand-in for a dense `model`. Doesn't start with "model-" either.
    static func standIn(for model: URL) -> URL {
        model.deletingLastPathComponent().appending(path: "standin-" + model.lastPathComponent)
    }

    /// Too many triangles for a phone, or more than one color texture (the phone's exports use one).
    static func isDense(_ model: URL, maxTriangles: Int = maxTriangles) -> Bool {
        // Object Capture names its color textures …_tex0, …_tex1, and so on.
        if let archive = try? Data(contentsOf: model, options: .mappedIfSafe) {
            let colors = ZipReader.storedEntries(in: archive).filter {
                $0.name.range(of: #"_tex\d+\.\w+$"#, options: .regularExpression) != nil
            }
            if colors.count > 1 { return true }
        }
        var triangles = 0
        for case let mesh as MDLMesh in MDLAsset(url: model).childObjects(of: MDLMesh.self) {
            for case let part as MDLSubmesh in mesh.submeshes ?? [] where part.geometryType == .triangles {
                triangles += part.indexCount / 3
            }
        }
        return triangles > maxTriangles
    }

    /// The copy made earlier, if there is one and the model wasn't built again since.
    static func existing(for model: URL) -> URL? {
        let copy = url(for: model)
        func date(_ url: URL) -> Date? {
            try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.modificationDate] as? Date
        }
        guard let made = date(copy), let built = date(model), made >= built else { return nil }
        return copy
    }

    /// Makes the copy. Returns nil when the model is already light enough to send as it is.
    static func make(from model: URL) throws -> URL? {
        let copy = url(for: model)
        try? FileManager.default.removeItem(at: copy)
        guard model.pathExtension.lowercased() == "usdz" else { return nil }
        let standIn = standIn(for: model)
        let hasStandIn = FileManager.default.fileExists(atPath: standIn.path(percentEncoded: false))
        let archive = try Data(contentsOf: hasStandIn ? standIn : model, options: .mappedIfSafe)
        let entries = ZipReader.storedEntries(in: archive)
        // Never drop a file we couldn't read.
        guard !entries.isEmpty, entries.count == ZipReader.entryCount(in: archive) else {
            throw MeshError.unreadable("can't make a lighter copy")
        }
        let isHeavy = entries.contains { entry in
            isTexture(entry.name) && !isRelief(entry.name)
                && TextureData(encoded: entry.data).map { max($0.width, $0.height) > maxTextureSide } == true
        }
        guard isHeavy else {
            guard hasStandIn else { return nil }
            try archive.write(to: copy, options: .atomic)
            try? FileManager.default.removeItem(at: standIn) // only needed for the copy
            return copy
        }

        var zip = ZipWriter(alignment: 64)
        for entry in entries {
            // One picture at a time: each needs hundreds of megabytes while it is open.
            let data = autoreleasepool { () -> Data in
                guard isTexture(entry.name) else { return entry.data }
                return ImageCoding.shrunk(entry.data, maxSide: isRelief(entry.name) ? maxReliefSide : maxTextureSide) ?? entry.data
            }
            zip.add(name: entry.name, data: data)
        }
        try zip.finish().write(to: copy, options: .atomic)
        try? FileManager.default.removeItem(at: standIn)
        return copy
    }

    private static func isTexture(_ name: String) -> Bool {
        name != LightMap.fileName && ["png", "jpg", "jpeg", "exr"].contains((name as NSString).pathExtension.lowercased())
    }

    private static func isRelief(_ name: String) -> Bool {
        (name as NSString).lastPathComponent.lowercased().contains("disp")
    }
}
