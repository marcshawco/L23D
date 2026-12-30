import Foundation
import Observation
import SwiftData

/// Opens the scan library. If the library file is damaged, the app still starts and can make a
/// new library from the scan folders, which hold the photos and models.
@MainActor
@Observable
final class ScanLibrary {
    enum State {
        case ready(ModelContainer, ReconstructionCenter)
        case failed(String)
        case rebuilding
    }

    private(set) var state: State = .rebuilding
    @ObservationIgnored private let configuration: ModelConfiguration
    @ObservationIgnored private let scans: URL

    init(configuration: ModelConfiguration = ModelConfiguration(), scans: URL = ScanStore.baseURL) {
        self.configuration = configuration
        self.scans = scans
        open()
    }

    func open() {
        do {
            use(try ModelContainer(for: Scan.self, configurations: configuration))
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func use(_ container: ModelContainer) {
        state = .ready(container, ReconstructionCenter(container: container))
    }

    /// Moves the damaged library aside (nothing is deleted) and makes a new one from the scan folders.
    func rebuild() async {
        state = .rebuilding
        do {
            try Self.setAside(configuration.url)
            let container = try ModelContainer(for: Scan.self, configurations: configuration)
            let found = Self.recoverScans(in: scans)
            for scan in found { container.mainContext.insert(scan) }
            try container.mainContext.save()
            for scan in found where scan.status == .ready && scan.triangleCount == nil {
                let folder = ScanStore.folder(for: scan.id, base: scans)
                guard let stats = try? await ModelInspector.stats(for: folder.activeModelFile) else { continue }
                scan.triangleCount = stats.triangleCount
                scan.size = SIMD3(Double(stats.size.x), Double(stats.size.y), Double(stats.size.z))
            }
            try? container.mainContext.save()
            use(container)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// Saves names and facts next to the scans, so a rebuilt library looks the same as the old one.
    func backUp() {
        guard case .ready(let container, _) = state,
              let all = try? container.mainContext.fetch(FetchDescriptor<Scan>()),
              let data = try? JSONEncoder().encode(all.map(ScanRecord.init)) else { return }
        try? data.write(to: Self.backupFile(in: scans), options: .atomic)
    }

    // MARK: - Files

    static func backupFile(in scans: URL) -> URL { scans.appending(path: "library.json") }

    /// The store is up to three files (`default.store`, `-shm`, `-wal`), plus a support folder.
    private static func setAside(_ store: URL) throws {
        let fm = FileManager.default
        let directory = store.deletingLastPathComponent()
        let name = store.lastPathComponent
        let support = ".\(store.deletingPathExtension().lastPathComponent)_SUPPORT"
        let files = [name, name + "-shm", name + "-wal", support]
            .map { directory.appending(path: $0) }
            .filter { fm.fileExists(atPath: $0.path(percentEncoded: false)) }
        guard !files.isEmpty else { return }
        let old = directory.appending(path: "Old Library \(UUID().uuidString)", directoryHint: .isDirectory)
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        for file in files {
            try fm.moveItem(at: file, to: old.appending(path: file.lastPathComponent))
        }
    }

    /// One scan for every folder that holds photos or a model.
    static func recoverScans(in scans: URL) -> [Scan] {
        let backup = (try? Data(contentsOf: backupFile(in: scans)))
            .flatMap { try? JSONDecoder().decode([ScanRecord].self, from: $0) } ?? []
        let records = Dictionary(backup.map { ($0.id, $0) }) { first, _ in first }
        let folders = (try? FileManager.default.contentsOfDirectory(at: scans, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return folders.compactMap { root in
            guard let id = UUID(uuidString: root.lastPathComponent) else { return nil }
            let folder = ScanStore.folder(for: id, base: scans)
            guard folder.hasModel || folder.imageCount > 0 else { return nil }
            let record = records[id]
            let created = record?.createdAt ?? (try? root.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .now
            let mode = record.flatMap { ScanMode(rawValue: $0.mode) } ?? savedMode(in: folder) ?? .object
            let scan = Scan(name: record?.name ?? Scan.defaultName(for: mode, date: created), mode: mode, id: id, createdAt: created)
            // What is on disk decides; the backup may be older than the last build.
            scan.status = folder.hasModel ? .ready : .captured
            scan.imageCount = folder.imageCount
            scan.triangleCount = record?.triangleCount
            scan.size = record?.size
            if folder.hasHQModel {
                scan.hqDetail = record?.hqDetail.flatMap(HQDetail.init(rawValue:)) ?? .full
                scan.isPhoneCopy = record?.isPhoneCopy
            }
            return scan
        }
    }

    /// Person scans write their mode into `frames.json`.
    private static func savedMode(in folder: ScanFolder) -> ScanMode? {
        (try? Data(contentsOf: folder.personManifest))
            .flatMap { try? JSONDecoder().decode(PersonCaptureManifest.self, from: $0) }
            .flatMap { ScanMode(rawValue: $0.mode) }
    }
}

/// The facts about a scan that can't be read back from its files.
struct ScanRecord: Codable {
    var id: UUID
    var name: String
    var mode: String
    var createdAt: Date
    var triangleCount: Int?
    var size: SIMD3<Double>?
    var hqDetail: String?
    var isPhoneCopy: Bool?

    init(_ scan: Scan) {
        id = scan.id
        name = scan.name
        mode = scan.modeRaw
        createdAt = scan.createdAt
        triangleCount = scan.triangleCount
        size = scan.size
        hqDetail = scan.hqDetailRaw
        isPhoneCopy = scan.isPhoneCopy
    }
}
