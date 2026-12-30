import Foundation
import UniformTypeIdentifiers

/// Builds from a folder of photos on the Mac itself (any camera — DSLR photos give the
/// most photoreal results), then makes the Blender scene. Used by the window and by
/// the command line:
///
///     L23DHQ.app/Contents/MacOS/L23DHQ --build <photos-folder> [--detail full] [--out <folder>]
///     L23DHQ.app/Contents/MacOS/L23DHQ --scene <model or kit> [--out <folder>]
enum LocalBuild {
    static let photoExtensions: Set<String> = ["jpg", "jpeg", "heic", "heif", "png", "tif", "tiff"]

    struct Output: Sendable {
        var folder: ScanFolder
        var model: URL
        var scene: BlenderSceneMaker.Result?
        var sceneError: String?
    }

    /// Copies the photos into a new scan folder under `jobsDirectory`.
    static func prepare(photos source: URL, jobsDirectory: URL, jobID: UUID = UUID()) throws -> (ScanFolder, Int) {
        let folder = ScanFolder(root: jobsDirectory.appending(path: jobID.uuidString, directoryHint: .isDirectory))
        try folder.create()
        let items = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
            .filter { photoExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for item in items {
            try FileManager.default.copyItem(at: item, to: folder.images.appending(path: item.lastPathComponent))
        }
        return (folder, items.count)
    }

    static func run(
        photos source: URL, detail: HQDetail, jobsDirectory: URL, jobID: UUID = UUID(), name: String? = nil, blender: URL?,
        progress: @escaping @Sendable (HQProgress) -> Void
    ) async throws -> Output {
        let (folder, count) = try prepare(photos: source, jobsDirectory: jobsDirectory, jobID: jobID)
        guard count >= 10 else {
            throw HQErrorMessage(message: "Found \(count) photos in that folder. Use at least 20 (50–200 is best), all around the subject.")
        }
        let job = HQJobStart(
            jobID: jobID, scanName: name ?? source.lastPathComponent, mode: ScanMode.object.rawValue,
            detail: detail, fileCount: count, totalBytes: 0
        )
        let builder = PhotogrammetryBuilder(forPhone: false) { blender }
        let model = try await builder.build(job: job, folder: folder, progress: progress)
        let outcome = builder.takeSceneOutcome(for: model)
        return Output(folder: folder, model: model, scene: outcome.scene, sceneError: outcome.problem)
    }

    // MARK: - Command line

    /// Returns an exit code if the app was started with `--build` or `--scene`, else nil (normal app launch).
    static func runFromCommandLineIfRequested() -> Int32? {
        let args = CommandLine.arguments
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        let photos = value("--build").map { URL(fileURLWithPath: $0) }
        let model = value("--scene").map { URL(fileURLWithPath: $0) }
        guard photos != nil || model != nil else { return nil }
        let detail = value("--detail").flatMap(HQDetail.init(rawValue:)) ?? .full
        let jobs = value("--out").map { URL(fileURLWithPath: $0) } ?? HQServerModel.jobsDirectory

        // Look Blender up now, on the main thread: the lookup needs the main thread,
        // which is about to block while the build runs.
        let blender = BlenderSceneMaker.findBlender()
        let done = DispatchSemaphore(value: 0)
        let code = ExitCode()
        Task.detached {
            do {
                let report: @Sendable (HQProgress) -> Void = { progress in
                    print(String(format: "progress %3.0f%% %@", progress.fraction * 100, progress.stage))
                    fflush(stdout)
                }
                let output = if let photos {
                    try await run(photos: photos, detail: detail, jobsDirectory: jobs, blender: blender, progress: report)
                } else {
                    try await ModelScene.run(file: model!, jobsDirectory: jobs, blender: blender, progress: report)
                }
                var result: [String: Any] = ["model": output.model.path(percentEncoded: false)]
                if let scene = output.scene {
                    result["blend"] = scene.blend.path(percentEncoded: false)
                    result["preview"] = scene.preview?.path(percentEncoded: false) ?? NSNull()
                    result["triangles"] = scene.triangles ?? NSNull()
                    result["lightMap"] = scene.hasLightMap
                    result["device"] = scene.device ?? NSNull()
                }
                if PartialModel.isMarked(output.model) { result["partial"] = true }
                if let error = output.sceneError { result["blenderError"] = error }
                let json = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
                print("L23DHQ_RESULT " + String(decoding: json, as: UTF8.self))
            } catch {
                print("L23DHQ_ERROR " + ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
                code.value = 1
            }
            done.signal()
        }
        done.wait()
        return code.value
    }
}

private final class ExitCode: @unchecked Sendable {
    var value: Int32 = 0
}
