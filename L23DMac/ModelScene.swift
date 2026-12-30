import Foundation

/// Makes a Blender scene from a finished model file: a .usdz, a .glb, or the iPhone's Blender kit (.zip).
/// Only the model is taken from a kit. The script always comes from this app, so a kit from
/// someone else can't run anything.
enum ModelScene {
    static let fileExtensions = ["usdz", "glb", "zip"]
    static let maxSize: Int64 = 4_000_000_000 // zip files can't be bigger

    static func run(
        file: URL, jobsDirectory: URL, jobID: UUID = UUID(), blender: URL?,
        progress: @escaping @Sendable (HQProgress) -> Void
    ) async throws -> LocalBuild.Output {
        let folder = ScanFolder(root: jobsDirectory.appending(path: jobID.uuidString, directoryHint: .isDirectory))
        do {
            let model = try importModel(file, into: folder)
            let builder = PhotogrammetryBuilder { blender }
            await builder.makeSceneOnly(model: model, folder: folder, progress: progress)
            let outcome = builder.takeSceneOutcome(for: model)
            guard let scene = outcome.scene else {
                throw HQErrorMessage(message: outcome.problem ?? "Blender couldn't make the scene.")
            }
            return LocalBuild.Output(folder: folder, model: model, scene: scene)
        } catch {
            try? FileManager.default.removeItem(at: folder.root) // the user still has the file
            throw error
        }
    }

    /// Copies the model into the job folder.
    static func importModel(_ file: URL, into folder: ScanFolder) throws -> URL {
        let kind = file.pathExtension.lowercased()
        guard fileExtensions.contains(kind) else {
            throw HQErrorMessage(message: "Choose a .usdz or .glb model, or a Blender kit (.zip) from L23D.")
        }
        let size = (try file.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        guard size <= maxSize else { throw HQTransferError.tooLarge }
        try folder.create()
        guard kind == "zip" else {
            let model = folder.modelDirectory.appending(path: "imported.\(kind)")
            try FileManager.default.copyItem(at: file, to: model)
            return model
        }
        let archive = try Data(contentsOf: file, options: .mappedIfSafe)
        guard let glb = ZipReader.storedEntries(in: archive).first(where: { $0.name == "model.glb" }) else {
            throw HQErrorMessage(message: "That .zip isn't a Blender kit from L23D (it has no model.glb).")
        }
        let model = folder.modelDirectory.appending(path: "imported.glb")
        try glb.data.write(to: model)
        return model
    }
}
