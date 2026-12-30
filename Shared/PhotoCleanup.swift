import Foundation

/// Deletes the photos of finished jobs on the Mac. Models and Blender scenes always stay.
/// Person scans are photos of someone's whole body, so they shouldn't pile up forever.
enum PhotoCleanup {
    enum Keep: String, CaseIterable, Identifiable, Sendable {
        case untilBuilt, week, forever

        var id: String { rawValue }
        var title: String {
            switch self {
            case .untilBuilt: "Right after building"
            case .week: "After 7 days"
            case .forever: "Never"
            }
        }
        /// How old a job must be. Nil = keep its photos.
        var maxAge: TimeInterval? {
            switch self {
            case .untilBuilt: 0
            case .week: 7 * 86_400
            case .forever: nil
            }
        }
    }

    /// Jobs without a model (failed or interrupted) keep their photos at least this long.
    static let minimumAgeWithoutModel: TimeInterval = 86_400

    /// Cleans every job folder that is old enough. Returns the jobs it cleaned.
    /// - Parameter active: jobs that are receiving or building right now; never touched.
    @discardableResult
    static func sweep(jobs directory: URL, keep: Keep, active: Set<UUID>, now: Date = .now) -> [UUID] {
        guard let maxAge = keep.maxAge else { return [] }
        let items = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return items.compactMap { root in
            // Only folders this app made: they are all named by job ID.
            guard let id = UUID(uuidString: root.lastPathComponent), !active.contains(id) else { return nil }
            let folder = ScanFolder(root: root)
            guard folder.imageCount > 0, let changed = lastChange(in: folder) else { return nil }
            let wait = HQServer.finishedModel(in: folder) != nil ? maxAge : max(maxAge, minimumAgeWithoutModel)
            guard now.timeIntervalSince(changed) >= wait else { return nil }
            return (try? folder.deleteCaptureData()) != nil ? id : nil
        }
    }

    private static func lastChange(in folder: ScanFolder) -> Date? {
        [folder.root, folder.images, folder.modelDirectory].compactMap {
            try? FileManager.default.attributesOfItem(atPath: $0.path(percentEncoded: false))[.modificationDate] as? Date
        }.max()
    }
}
