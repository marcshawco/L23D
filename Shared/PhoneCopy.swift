import Foundation

/// A lighter copy of a Mac-built model for the iPhone.
///
/// An 8K texture takes about 256 MB once it is opened, and an Ultra model has four or more, which
/// can be too much for a phone. The copy has the same shape and materials with 4K textures: every
/// picture keeps its name inside the .usdz, so the model itself doesn't change. The full model
/// stays on the Mac.
enum PhoneCopy {
    static let maxTextureSide = 4096
    /// The displacement map. Nothing on the iPhone uses it, so it can be small.
    static let maxReliefSide = 1024
    /// Progress text while the copy is made.
    static let stage = "Making a lighter copy for the iPhone"

    /// Where the copy of `model` goes: next to it. Doesn't start with "model-", so it is never
    /// mistaken for the full one.
    static func url(for model: URL) -> URL {
        model.deletingLastPathComponent().appending(path: "phone-" + model.lastPathComponent)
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
        let archive = try Data(contentsOf: model, options: .mappedIfSafe)
        let entries = ZipReader.storedEntries(in: archive)
        // Never drop a file we couldn't read.
        guard !entries.isEmpty, entries.count == ZipReader.entryCount(in: archive) else {
            throw MeshError.unreadable("can't make a lighter copy")
        }
        let isHeavy = entries.contains { entry in
            isTexture(entry.name) && !isRelief(entry.name)
                && TextureData(encoded: entry.data).map { max($0.width, $0.height) > maxTextureSide } == true
        }
        guard isHeavy else { return nil }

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
        return copy
    }

    private static func isTexture(_ name: String) -> Bool {
        name != LightMap.fileName && ["png", "jpg", "jpeg", "exr"].contains((name as NSString).pathExtension.lowercased())
    }

    private static func isRelief(_ name: String) -> Bool {
        (name as NSString).lastPathComponent.lowercased().contains("disp")
    }
}
