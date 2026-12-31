import CoreGraphics
import Foundation

/// What the user picked on the export screen.
struct ExportOptions: Sendable, Equatable {
    enum Format: String, CaseIterable, Identifiable, Sendable {
        case blender, unreal, glb, obj, usdz
        var id: String { rawValue }
        /// Made for one app: picking it also picks the best settings for that app.
        var isPreset: Bool { self == .blender || self == .unreal }
        var title: String { isPreset ? rawValue.capitalized : rawValue.uppercased() }
        var fileExtension: String {
            switch self {
            case .blender, .obj: "zip"
            case .unreal, .glb: "glb"
            case .usdz: "usdz"
            }
        }
        var help: String {
            switch self {
            case .blender: "Photoreal Blender kit (.zip): the model plus a script that sets up Cycles lighting, a shadow floor and a camera."
            case .unreal: "One .glb set up for Unreal Engine 5: every triangle kept for Nanite, room light removed when possible, and Unreal-style names."
            case .glb: "Best for Unity, Godot and the web. One file with the textures inside."
            case .obj: "Works almost everywhere. Comes as a .zip with the model, its material, and textures."
            case .usdz: "Apple's format. Best for AR Quick Look, Reality Composer, and Blender 4+."
            }
        }
        /// What to do with the file, for the apps with a preset.
        var steps: [String] {
            switch self {
            case .blender: [
                "Send the .zip to your Mac with AirDrop.",
                "Drop it onto the L23D HQ window.",
                "When it's done, click Open in Blender.",
            ]
            case .unreal: [
                "Send the .glb to your computer and drag it into Unreal's Content Browser.",
                "In the import window, turn on Build Nanite and make sure Recompute Normals is off.",
                "Click Import, then drag the model (SM_…) into your level.",
                "If dents look like bumps, open the texture ending in _Normal and turn on Flip Green Channel.",
            ]
            default: []
            }
        }
    }

    enum Pivot: String, CaseIterable, Identifiable, Sendable {
        case bottomCenter, center, original
        var id: String { rawValue }
        var title: String {
            switch self {
            case .bottomCenter: "Bottom center"
            case .center: "Center"
            case .original: "As scanned"
            }
        }
        var help: String {
            switch self {
            case .bottomCenter: "The model sits on the ground at 0,0,0. Best for game objects and characters."
            case .center: "The middle of the model is at 0,0,0. Good for spinning props."
            case .original: "Keeps the position from the scan."
            }
        }
    }

    enum Units: String, CaseIterable, Identifiable, Sendable {
        case meters, centimeters
        var id: String { rawValue }
        var title: String { self == .meters ? "Meters" : "Centimeters" }
        var scale: Float { self == .meters ? 1 : 100 }
    }

    enum TextureSize: Int, CaseIterable, Identifiable, Sendable {
        case original = 0, size4096 = 4096, size2048 = 2048, size1024 = 1024, size512 = 512
        var id: Int { rawValue }
        var title: String { self == .original ? "Original" : "\(rawValue) px" }
    }

    enum Detail: String, CaseIterable, Identifiable, Sendable {
        case full, high, medium, low
        var id: String { rawValue }
        /// Share of the original triangles to keep.
        var ratio: Double {
            switch self {
            case .full: 1
            case .high: 0.5
            case .medium: 0.25
            case .low: 0.1
            }
        }
        var title: String {
            switch self {
            case .full: "Full"
            case .high: "High (50%)"
            case .medium: "Low (25%)"
            case .low: "Very low (10%)"
            }
        }
    }

    var format: Format = .blender
    var detail: Detail = .full
    var pivot: Pivot = .bottomCenter
    /// Only used for OBJ, which has no unit of its own. GLB and USDZ are always meters.
    var units: Units = .meters
    var maxTextureSize: TextureSize = .original
    /// Divide the scan's own room light out of the colors, if the model came with a light map.
    var removeLighting = true
    var fileName: String = "Model"

    /// Goes back to the best settings for the chosen app. Keeps the file name.
    mutating func applyPreset() {
        guard format.isPreset else { return }
        self = ExportOptions(format: format, fileName: fileName)
    }

    /// True when the original USDZ can be shared untouched (unless its light gets removed).
    var isPassThrough: Bool {
        format == .usdz && pivot == .original && maxTextureSize == .original && detail == .full
    }
}

/// Turns a scan's `model.usdz` into a GLB, OBJ (.zip) or re-written USDZ.
enum ExportService {
    /// Runs the export off the main thread. Returns the file URL to share.
    static func export(
        modelURL: URL, realSize: SIMD3<Float>?, options: ExportOptions, to directory: URL, generator: String = "L23D"
    ) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            try exportNow(modelURL: modelURL, realSize: realSize, options: options, to: directory, generator: generator)
        }.value
    }

    static func exportNow(
        modelURL: URL, realSize: SIMD3<Float>?, options: ExportOptions, to directory: URL, generator: String = "L23D"
    ) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = options.format == .unreal ? "SM_" + unrealName(options.fileName) : safeFileName(options.fileName)
        let destination = directory.appending(path: "\(name).\(options.format.fileExtension)")
        if FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)) {
            try FileManager.default.removeItem(at: destination)
        }

        // The Blender kit's script removes the light itself, adjustably.
        let light = options.removeLighting && options.format != .blender ? LightMap.load(from: modelURL) : nil
        if options.isPassThrough, light == nil {
            try FileManager.default.copyItem(at: modelURL, to: destination)
            return destination
        }

        var mesh = try prepare(MeshLoader.load(url: modelURL), realSize: realSize, options: options)
        if let light, let color = mesh.material.baseColor {
            guard let clean = light.removed(from: color) else { throw MeshError.unreadable("couldn't remove the room light") }
            mesh.material.baseColor = clean
        }
        let data: Data = switch options.format {
        case .blender: try BlenderKit.zipData(glb: GLBWriter.data(for: mesh, name: name, generator: generator), name: name)
        case .glb: try GLBWriter.data(for: mesh, name: name, generator: generator)
        case .unreal: try GLBWriter.data(for: mesh, names: .unreal(unrealName(options.fileName)), packOcclusion: true, generator: generator)
        case .obj: try OBJWriter.zipData(for: mesh, name: name)
        case .usdz: try USDZWriter.data(for: mesh, name: name)
        }
        try data.write(to: destination, options: .atomic)
        return destination
    }

    /// Applies unit fix-up, pivot, export units and texture size.
    static func prepare(_ source: MeshData, realSize: SIMD3<Float>?, options: ExportOptions) -> MeshData {
        var mesh = source
        // 0. Fewer triangles if asked (game LODs).
        if options.detail != .full {
            let target = max(100, Int(Double(mesh.triangleCount) * options.detail.ratio))
            mesh = MeshSimplifier.simplify(mesh, targetTriangles: target)
        }
        // 1. Make sure the mesh is in meters (some USD files use centimeters).
        if let realSize {
            let unitScale = unitCorrection(meshSize: mesh.size, realSize: realSize)
            if unitScale != 1 {
                mesh = mesh.transformed(offset: .zero, scale: unitScale)
            }
        }
        // 2. Move the pivot, then 3. convert units (OBJ only).
        let offset = pivotOffset(for: mesh, pivot: options.pivot)
        let scale = options.format == .obj ? options.units.scale : 1
        if offset != .zero || scale != 1 {
            mesh = mesh.transformed(offset: offset, scale: scale)
        }
        // 4. Shrink textures if asked.
        if options.maxTextureSize != .original {
            mesh.material = resized(mesh.material, maxSide: options.maxTextureSize.rawValue)
        }
        return mesh
    }

    static func pivotOffset(for mesh: MeshData, pivot: ExportOptions.Pivot) -> SIMD3<Float> {
        let b = mesh.bounds
        let center = (b.min + b.max) / 2
        switch pivot {
        case .original: return .zero
        case .center: return -center
        case .bottomCenter: return -SIMD3(center.x, b.min.y, center.z)
        }
    }

    /// Scale that turns the mesh's raw numbers into meters, by comparing with the
    /// real size RealityKit measured. Snaps to a power of ten when close (cm, mm…).
    static func unitCorrection(meshSize: SIMD3<Float>, realSize: SIMD3<Float>) -> Float {
        let meshLargest = max(meshSize.x, meshSize.y, meshSize.z)
        let realLargest = max(realSize.x, realSize.y, realSize.z)
        guard meshLargest > 0, realLargest > 0 else { return 1 }
        let ratio = realLargest / meshLargest
        if abs(ratio - 1) < 0.02 { return 1 }
        let power = (log10(ratio)).rounded()
        let snapped = pow(10, power)
        return abs(ratio / snapped - 1) < 0.05 ? snapped : ratio
    }

    static func resized(_ material: MaterialData, maxSide: Int) -> MaterialData {
        var copy = material
        copy.baseColor = material.baseColor.map { downscaled($0, maxSide: maxSide) }
        copy.normal = material.normal.map { downscaled($0, maxSide: maxSide) }
        copy.occlusion = material.occlusion.map { downscaled($0, maxSide: maxSide) }
        copy.roughness = material.roughness.map { downscaled($0, maxSide: maxSide) }
        copy.metallic = material.metallic.map { downscaled($0, maxSide: maxSide) }
        return copy
    }

    /// Shrinks a texture so its longest side is at most `maxSide`. Never enlarges.
    static func downscaled(_ texture: TextureData, maxSide: Int) -> TextureData {
        guard let data = ImageCoding.shrunk(texture.data, maxSide: maxSide), let small = TextureData(encoded: data) else {
            return texture
        }
        return small
    }

    /// Epic's naming style: no spaces or dashes, so "Red shoe" becomes "Red_shoe".
    static func unrealName(_ name: String) -> String {
        safeFileName(name).split { $0 == " " || $0 == "-" || $0 == "_" }.joined(separator: "_")
    }

    /// Letters, digits, spaces, dashes and underscores only.
    static func safeFileName(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " -_"))
        let cleaned = String(name.unicodeScalars.filter { allowed.contains($0) })
            .trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "Model" : String(cleaned.prefix(80))
    }
}

/// "Blender kit": model.glb + the photoreal scene script. L23D HQ on the Mac turns it into a scene.
/// No double-click launcher: opening one means clicking past a macOS security warning, a bad habit.
enum BlenderKit {
    static func zipData(glb: Data, name: String) throws -> Data {
        guard let scriptURL = Bundle.main.url(forResource: "l23d_scene", withExtension: "py") else {
            throw MeshError.unreadable("the Blender script is missing from the app")
        }
        var zip = ZipWriter(alignment: 4)
        zip.add(name: "model.glb", data: glb)
        zip.add(name: "l23d_scene.py", data: try Data(contentsOf: scriptURL))
        zip.add(name: "README.txt", data: Data(readme(name: name).utf8))
        return zip.finish()
    }

    static func readme(name: String) -> String {
        """
        \(name) — exported by L23D

        On a Mac with Blender and L23D HQ:
          Drag this kit (the .zip, or model.glb) onto the L23D HQ window. It makes a photoreal scene
          (Cycles, HDRI lighting, soft key light, shadow floor, framed camera).
          Then click Open in Blender.

        Any computer, by hand (run this in the kit's folder):
          blender -b --factory-startup --python l23d_scene.py -- --model model.glb --out scene.blend
          or in Blender: File > Import > glTF 2.0 > model.glb

        l23d_scene.py is a program. Only run it from a kit you made yourself.

        Model: meters, Y-up glTF (Blender imports it Z-up), PBR textures inside the .glb.
        """
    }
}
