import AppKit
import SwiftUI

@main
struct L23DHQApp: App {
    @State private var model = HQServerModel()

    init() {
        // Command-line mode: build from a photos folder and exit (no window).
        if let code = LocalBuild.runFromCommandLineIfRequested() {
            exit(code)
        }
    }

    var body: some Scene {
        WindowGroup("L23D HQ") {
            HQWindow()
                .environment(model)
                .frame(minWidth: 620, minHeight: 460)
                .task { await model.start() }
        }
        .windowResizability(.contentMinSize)
    }
}

/// One job as shown in the window.
struct HQJobRow: Identifiable, Equatable {
    enum Status: Equatable {
        case receiving(Double)
        case building(Double, String)
        case makingScene
        case done(model: URL, scene: BlenderSceneMaker.Result?, note: String?)
        case failed(String)

        var isActive: Bool {
            switch self {
            case .receiving, .building, .makingScene: true
            case .done, .failed: false
            }
        }
    }

    enum Source: Equatable {
        case iPhone
        case folder
        /// A finished model that only needed a Blender scene.
        case model
    }

    /// Also the name of the job's folder.
    let id: UUID
    let name: String
    let detail: HQDetail?
    let source: Source
    let started: Date
    var status: Status
}

/// Runs the server, local builds and Blender scenes, and keeps the window's state.
@MainActor
@Observable
final class HQServerModel {
    /// Changes after every pairing attempt; empty until the server is up.
    private(set) var pairingCode = ""
    private(set) var pairedMessage: String?
    private(set) var listeningPort: UInt16?
    private(set) var problem: String?
    private(set) var lastClient: String?
    private(set) var jobs: [HQJobRow] = []
    private(set) var blenderURL: URL? = BlenderSceneMaker.findBlender()
    /// How long photos stay on this Mac after a build.
    var keepPhotos: PhotoCleanup.Keep {
        didSet {
            UserDefaults.standard.set(keepPhotos.rawValue, forKey: "keepPhotos")
            cleanUp()
        }
    }
    @ObservationIgnored private var server: HQServer?
    /// Looks Blender up for every build, so installing it doesn't need a restart.
    @ObservationIgnored private let builder = PhotogrammetryBuilder {
        await MainActor.run { BlenderSceneMaker.findBlender() }
    }

    private static let maxRows = 50

    nonisolated static let jobsDirectory: URL = {
        let url = URL.applicationSupportDirectory.appending(path: "L23D HQ/Jobs", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// What iPhones on the network see. Not the Mac's own name, which often has a person's name in it.
    /// The letters at the end tell two Macs apart and stay the same, because iPhones pair by name.
    let serviceName: String

    init() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "pairingCode") // plain-text code from before v0.11
        keepPhotos = defaults.string(forKey: "keepPhotos").flatMap(PhotoCleanup.Keep.init) ?? .week
        let tag = defaults.string(forKey: "macTag") ?? String((0..<4).map { _ in "ABCDEFGHJKLMNPQRSTUVWXYZ23456789".randomElement()! })
        defaults.set(tag, forKey: "macTag")
        serviceName = "L23D HQ \(tag)"
        Task { [weak self] in
            while let self {
                self.cleanUp()
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    /// Deletes photos that are past their time. Models and Blender scenes stay.
    private func cleanUp() {
        let active = Set(jobs.filter(\.status.isActive).map(\.id))
        let keep = keepPhotos
        Task.detached(priority: .utility) {
            PhotoCleanup.sweep(jobs: Self.jobsDirectory, keep: keep, active: active)
        }
    }

    func start() async {
        guard server == nil else { return }
        let key: Data
        do {
            key = try HQKeyFile.loadOrCreate()
        } catch {
            problem = "Couldn't open the pairing key: \(error.localizedDescription)"
            return
        }
        let server = HQServer(key: key, jobsDirectory: Self.jobsDirectory, builder: builder) { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        self.server = server
        do {
            try await server.start(serviceName: serviceName)
        } catch {
            problem = "Couldn't start listening: \(error.localizedDescription)"
        }
    }

    /// Shows a new pairing code. iPhones that are already paired are not affected.
    func newCode() async {
        problem = nil
        await server?.newPairingCode()
    }

    /// Replaces the key, so every iPhone has to pair again.
    func unpairAll() async {
        server?.stop()
        server = nil
        listeningPort = nil
        pairingCode = ""
        pairedMessage = nil
        do {
            try HQKeyFile.delete()
        } catch {
            problem = "Couldn't remove the pairing key: \(error.localizedDescription)"
            return
        }
        await start()
    }

    /// Build from a folder of photos taken with any camera.
    func buildFromFolder(_ folder: URL, detail: HQDetail) {
        let id = UUID()
        jobs.insert(HQJobRow(id: id, name: folder.lastPathComponent, detail: detail, source: .folder, started: .now, status: .building(0, "Copying photos")), at: 0)
        Task {
            do {
                let output = try await LocalBuild.run(photos: folder, detail: detail, jobsDirectory: Self.jobsDirectory, jobID: id, blender: blenderURL) { progress in
                    Task { @MainActor in
                        self.update(id, status: Self.status(for: progress))
                    }
                }
                update(id, status: .done(model: output.model, scene: output.scene, note: Self.note(output.model, output.sceneError)))
            } catch {
                update(id, status: .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
            }
        }
    }

    /// Makes a Blender scene from a model or Blender kit the user already has.
    func makeScene(from file: URL) {
        let id = UUID()
        jobs.insert(HQJobRow(id: id, name: file.deletingPathExtension().lastPathComponent, detail: nil, source: .model, started: .now, status: .building(0, "Opening the model")), at: 0)
        Task.detached { [blenderURL] in
            do {
                let output = try await ModelScene.run(file: file, jobsDirectory: Self.jobsDirectory, jobID: id, blender: blenderURL) { progress in
                    Task { @MainActor in self.update(id, status: Self.status(for: progress)) }
                }
                await self.update(id, status: .done(model: output.model, scene: output.scene, note: nil))
            } catch {
                await self.update(id, status: .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
            }
        }
    }

    private static func note(_ model: URL, _ problem: String?) -> String? {
        let notes = [PartialModel.isMarked(model) ? PartialModel.warning : nil, problem].compactMap { $0 }
        return notes.isEmpty ? nil : notes.joined(separator: "\n")
    }

    func refreshBlender() {
        blenderURL = BlenderSceneMaker.findBlender()
    }

    func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openInBlender(_ blend: URL) {
        if let app = blenderURL?.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() {
            NSWorkspace.shared.open([blend], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(blend)
        }
    }

    func revealJobsFolder() {
        NSWorkspace.shared.open(Self.jobsDirectory)
    }

    // MARK: - Events

    private func handle(_ event: HQServerEvent) {
        switch event {
        case .listening(let port):
            listeningPort = port
            problem = nil
        case .stopped(let message):
            listeningPort = nil
            if let message { problem = message }
        case .clientConnected(let name):
            lastClient = name
        case .pairingCode(let code):
            pairingCode = code
        case .paired(let name):
            problem = nil
            pairedMessage = "Paired with \(name)."
        case .rejected(let name):
            problem = "\(name) tried to connect with the wrong pairing code."
        case .jobReceiving(let job, let fraction):
            upsert(job, status: .receiving(fraction))
        case .jobBuilding(let job, let progress):
            upsert(job, status: Self.status(for: progress))
        case .jobFinished(let job, let model):
            let outcome = builder.takeSceneOutcome(for: model)
            update(job.jobID, status: .done(model: model, scene: outcome.scene, note: Self.note(model, outcome.problem)))
        case .jobFailed(let job, let message):
            upsert(job, status: .failed(message))
        }
    }

    private static func status(for progress: HQProgress) -> HQJobRow.Status {
        progress.stage == BlenderSceneMaker.stage ? .makingScene : .building(progress.fraction, progress.stage)
    }

    private func upsert(_ job: HQJobStart, status: HQJobRow.Status) {
        if jobs.contains(where: { $0.id == job.jobID }) {
            update(job.jobID, status: status)
        } else {
            jobs.insert(HQJobRow(id: job.jobID, name: job.scanName, detail: job.detail, source: .iPhone, started: .now, status: status), at: 0)
        }
    }

    private func update(_ id: UUID, status: HQJobRow.Status) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        // Progress can arrive just after the end; a finished job stays finished.
        guard jobs[index].status.isActive || !status.isActive else { return }
        jobs[index].status = status
        guard !status.isActive else { return }
        // Keep the list short: drop the oldest finished jobs (their files stay in the jobs folder).
        while jobs.count > Self.maxRows, let oldest = jobs.lastIndex(where: { !$0.status.isActive }) {
            jobs.remove(at: oldest)
        }
        cleanUp()
    }
}

/// The Mac's long random key, in a file only this user can read.
/// Not the Keychain: the app is signed ad hoc, so macOS would ask for a password after every update.
enum HQKeyFile {
    static let defaultURL = URL.applicationSupportDirectory.appending(path: "L23D HQ/pairing.key")

    static func loadOrCreate(at url: URL = defaultURL) throws -> Data {
        if let key = try? Data(contentsOf: url), key.count == HQSecurity.keySize { return key }
        let key = HQSecurity.randomBytes(HQSecurity.keySize)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: url)
        // Created private from the start, never readable by others even for a moment.
        guard FileManager.default.createFile(
            atPath: url.path(percentEncoded: false), contents: key, attributes: [.posixPermissions: 0o600]
        ) else { throw CocoaError(.fileWriteUnknown) }
        return key
    }

    static func delete(at url: URL = defaultURL) throws {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return }
        try FileManager.default.removeItem(at: url)
    }
}
