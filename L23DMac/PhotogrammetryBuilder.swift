import Foundation
import RealityKit

/// Builds received scans on the Mac with Apple's photogrammetry at Medium / Full / Raw / Ultra detail,
/// then makes the Blender scene. The scene comes first because Blender also finds the light in the
/// scan, which goes back to the iPhone inside the model.
/// One job at a time — each build already uses the whole GPU.
final class PhotogrammetryBuilder: HQBuilder {
    /// How the Blender scene of a finished model turned out.
    struct SceneOutcome: Sendable {
        var scene: BlenderSceneMaker.Result?
        var problem: String?
    }

    private let findBlender: @Sendable () async -> URL?
    private let outcomes = Outcomes()

    init(findBlender: @escaping @Sendable () async -> URL?) {
        self.findBlender = findBlender
    }

    /// Each outcome is handed out once, so the list doesn't grow.
    func takeSceneOutcome(for model: URL) -> SceneOutcome { outcomes.take(model) ?? SceneOutcome() }

    /// Shared by every builder (iPhone jobs and photo-folder jobs), so only one build runs at a time.
    private static let gate = SerialGate()
    private var gate: SerialGate { Self.gate }

    func build(job: HQJobStart, folder: ScanFolder, progress: @escaping @Sendable (HQProgress) -> Void) async throws -> URL {
        progress(HQProgress(fraction: 0, stage: "Waiting for the Mac to be free"))
        await gate.enter()
        do {
            let url = try await run(job: job, folder: folder, progress: progress)
            await makeScene(model: url, folder: folder, progress: progress)
            await gate.leave()
            return url
        } catch {
            await gate.leave()
            throw error
        }
    }

    /// For a model that already exists. Waits its turn like a build does.
    func makeSceneOnly(model: URL, folder: ScanFolder, progress: @Sendable (HQProgress) -> Void) async {
        progress(HQProgress(fraction: 0, stage: "Waiting for the Mac to be free"))
        await gate.enter()
        await makeScene(model: model, folder: folder, progress: progress)
        await gate.leave()
    }

    /// A failed scene never fails the build: the model is still good.
    private func makeScene(model: URL, folder: ScanFolder, progress: @Sendable (HQProgress) -> Void) async {
        guard let blender = await findBlender(), let script = BlenderSceneMaker.scriptURL else {
            outcomes[model] = SceneOutcome(problem: BlenderSceneMaker.Failure.noBlender.errorDescription)
            return
        }
        progress(HQProgress(fraction: 1, stage: BlenderSceneMaker.stage))
        do {
            let scene = try await BlenderSceneMaker.make(
                model: model, in: folder.root.appending(path: "Blender"), blender: blender, script: script
            )
            outcomes[model] = SceneOutcome(scene: scene)
        } catch {
            outcomes[model] = SceneOutcome(problem: error.localizedDescription)
        }
    }

    private func run(job: HQJobStart, folder: ScanFolder, progress: @escaping @Sendable (HQProgress) -> Void) async throws -> URL {
        guard PhotogrammetrySession.isSupported else {
            throw HQErrorMessage(message: "This Mac can't run Apple's photogrammetry (it needs Apple silicon or a strong GPU).")
        }
        try FileManager.default.createDirectory(at: folder.modelDirectory, withIntermediateDirectories: true)
        let output = folder.modelDirectory.appending(path: "model-\(job.detail.rawValue).usdz")
        try? FileManager.default.removeItem(at: output)

        let session = try ReconstructionSetup.makeSession(for: folder, detail: job.detail)
        try session.process(requests: [.modelFile(url: output, detail: job.detail.photogrammetryDetail)])

        var fraction = 0.0
        var stage = "Starting"
        var requestError: (any Error)?
        var isPartial = false
        // The output stream doesn't end by itself; stop at completion.
        outputLoop: for try await item in session.outputs {
            switch item {
            case .requestProgress(_, let value):
                fraction = value
                progress(HQProgress(fraction: fraction, stage: stage))
            case .requestProgressInfo(_, let info):
                if let s = info.processingStage {
                    stage = ReconstructionSetup.label(for: s)
                    progress(HQProgress(fraction: fraction, stage: stage))
                }
            case .requestError(_, let error):
                requestError = error
            case .stitchingIncomplete:
                isPartial = true
            case .processingCancelled:
                throw HQErrorMessage(message: "The build was cancelled on the Mac.")
            case .processingComplete:
                break outputLoop
            default:
                break
            }
        }
        if let requestError { throw requestError }
        guard FileManager.default.fileExists(atPath: output.path(percentEncoded: false)) else {
            throw HQErrorMessage(message: "The Mac didn't produce a model. The photos may not overlap enough.")
        }
        PartialModel.mark(isPartial, output)
        return output
    }
}

private final class Outcomes: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [URL: PhotogrammetryBuilder.SceneOutcome] = [:]
    func take(_ model: URL) -> PhotogrammetryBuilder.SceneOutcome? { lock.withLock { values.removeValue(forKey: model) } }
    subscript(model: URL) -> PhotogrammetryBuilder.SceneOutcome? {
        get { lock.withLock { values[model] } }
        set { lock.withLock { values[model] = newValue } }
    }
}

/// Lets one task in at a time (FIFO).
actor SerialGate {
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func leave() {
        if waiting.isEmpty {
            busy = false
        } else {
            waiting.removeFirst().resume()
        }
    }
}
