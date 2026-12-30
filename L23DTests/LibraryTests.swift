import Foundation
import SwiftData
import Testing
@testable import L23D

@MainActor
struct ScanLibraryTests {
    private let base = FileManager.default.temporaryDirectory.appending(path: "library-\(UUID().uuidString)", directoryHint: .isDirectory)
    private var store: URL { base.appending(path: "default.store") }
    private var scans: URL { base.appending(path: "Scans", directoryHint: .isDirectory) }

    private func library() throws -> ScanLibrary {
        try FileManager.default.createDirectory(at: scans, withIntermediateDirectories: true)
        return ScanLibrary(configuration: ModelConfiguration(url: store), scans: scans)
    }

    @Test func damagedLibraryIsRebuiltFromTheScanFolders() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        // A model with a backup, photos with no backup, and an empty folder.
        let named = Scan(name: "Red shoe", mode: .object, createdAt: Date(timeIntervalSince1970: 1_000_000))
        named.size = SIMD3(0.1, 0.2, 0.3)
        let first = ScanStore.folder(for: named.id, base: scans)
        try first.create()
        try SampleModel.write(to: first.modelFile)
        try JSONEncoder().encode([ScanRecord(named)]).write(to: ScanLibrary.backupFile(in: scans))
        let personID = UUID()
        let person = ScanStore.folder(for: personID, base: scans)
        try person.create()
        try Data([1]).write(to: person.images.appending(path: "0001.jpg"))
        try Data("{\"mode\":\"personSpin\",\"frames\":[]}".utf8).write(to: person.personManifest)
        try ScanStore.folder(for: UUID(), base: scans).create()
        try Data(repeating: 0x41, count: 8192).write(to: store)

        let library = try library()
        guard case .failed = library.state else {
            Issue.record("a damaged library should not open")
            return
        }
        await library.rebuild()
        guard case .ready(let container, _) = library.state else {
            Issue.record("the rebuild failed: \(library.state)")
            return
        }
        let all = try container.mainContext.fetch(FetchDescriptor<Scan>())
        #expect(all.count == 2)
        let shoe = try #require(all.first { $0.id == named.id })
        #expect(shoe.name == "Red shoe")
        #expect(shoe.status == .ready)
        #expect(shoe.createdAt == named.createdAt)
        #expect(shoe.triangleCount == 12) // read back from the model
        let spin = try #require(all.first { $0.id == personID })
        #expect(spin.mode == .personSpin)
        #expect(spin.status == .captured)
        #expect(spin.imageCount == 1)
        #expect(first.hasModel)
        // The damaged file was moved, not deleted.
        let old = try FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("Old Library") }
        #expect(try Data(contentsOf: #require(old).appending(path: "default.store")).first == 0x41)
    }

    @Test func backupHoldsTheNames() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let library = try library()
        guard case .ready(let container, _) = library.state else {
            Issue.record("a new library should open")
            return
        }
        container.mainContext.insert(Scan(name: "Vase", mode: .object))
        library.backUp()
        let saved = try JSONDecoder().decode([ScanRecord].self, from: Data(contentsOf: ScanLibrary.backupFile(in: scans)))
        #expect(saved.map(\.name) == ["Vase"])
    }
}

struct PhotoCleanupTests {
    private let jobs = FileManager.default.temporaryDirectory.appending(path: "jobs-\(UUID().uuidString)", directoryHint: .isDirectory)

    private func job(model: Bool, name: String = UUID().uuidString) throws -> ScanFolder {
        let folder = ScanFolder(root: jobs.appending(path: name, directoryHint: .isDirectory))
        try folder.create()
        try Data([1]).write(to: folder.images.appending(path: "0001.jpg"))
        try FileManager.default.createDirectory(at: folder.root.appending(path: "Blender"), withIntermediateDirectories: true)
        try Data([1]).write(to: folder.root.appending(path: "Blender/scene.blend"))
        if model { try Data([1]).write(to: folder.modelDirectory.appending(path: "model-full.usdz")) }
        return folder
    }

    @Test func oldPhotosGoAndModelsStay() throws {
        defer { try? FileManager.default.removeItem(at: jobs) }
        let done = try job(model: true)
        #expect(PhotoCleanup.sweep(jobs: jobs, keep: .week, active: [], now: .now + 6 * 86_400).isEmpty)
        #expect(PhotoCleanup.sweep(jobs: jobs, keep: .forever, active: [], now: .now + 900 * 86_400).isEmpty)
        #expect(done.imageCount == 1)
        #expect(PhotoCleanup.sweep(jobs: jobs, keep: .week, active: [], now: .now + 8 * 86_400).count == 1)
        #expect(done.imageCount == 0)
        #expect(HQServer.finishedModel(in: done) != nil)
        #expect(FileManager.default.fileExists(atPath: done.root.appending(path: "Blender/scene.blend").path(percentEncoded: false)))
    }

    @Test func runningJobsAndOtherFoldersAreLeftAlone() throws {
        defer { try? FileManager.default.removeItem(at: jobs) }
        let running = try job(model: true)
        let other = try job(model: true, name: "My Photos")
        let id = try #require(UUID(uuidString: running.root.lastPathComponent))
        #expect(PhotoCleanup.sweep(jobs: jobs, keep: .untilBuilt, active: [id], now: .now + 60).isEmpty)
        #expect(running.imageCount == 1)
        #expect(other.imageCount == 1)
    }

    @Test func rightAwayStillWaitsForAModel() throws {
        defer { try? FileManager.default.removeItem(at: jobs) }
        let built = try job(model: true)
        let failed = try job(model: false)
        PhotoCleanup.sweep(jobs: jobs, keep: .untilBuilt, active: [], now: .now + 60)
        #expect(built.imageCount == 0)
        #expect(failed.imageCount == 1)
        PhotoCleanup.sweep(jobs: jobs, keep: .untilBuilt, active: [], now: .now + 2 * 86_400)
        #expect(failed.imageCount == 0)
    }
}

struct JobRegistryTests {
    @Test func finishedBuildsAreForgottenButRunningOnesStay() async throws {
        let registry = HQJobRegistry(maxFinished: 2)
        let running = UUID()
        let slow = Task { () throws -> URL in try await Task.sleep(for: .seconds(60)); return URL(filePath: "/") }
        defer { slow.cancel() }
        await registry.add(running, .init(build: slow, progress: LatestProgress()))
        var ids: [UUID] = []
        for _ in 0..<4 {
            let id = UUID()
            ids.append(id)
            await registry.add(id, .init(build: Task { URL(filePath: "/") }, progress: LatestProgress()))
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(await registry.entry(running) != nil)
        #expect(await registry.entry(ids[0]) == nil)
        #expect(await registry.entry(ids[1]) == nil)
        #expect(await registry.entry(ids[3]) != nil)
    }
}
