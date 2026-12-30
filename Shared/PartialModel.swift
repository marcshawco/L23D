import Foundation

/// Remembers that some photos couldn't be joined to the rest (`stitchingIncomplete`), so parts of
/// the model may be missing or warped. Kept as a small file next to the model, so it survives a
/// restart on both the iPhone and the Mac.
enum PartialModel {
    static let warning = "Some photos didn't fit together, so parts of this model may be missing or warped. To fix it, scan again: move slower and keep the subject in view the whole way around."

    static func marker(for model: URL) -> URL {
        model.appendingPathExtension("partial")
    }

    static func isMarked(_ model: URL) -> Bool {
        FileManager.default.fileExists(atPath: marker(for: model).path(percentEncoded: false))
    }

    /// Call after every build, so a good rebuild clears an old mark.
    static func mark(_ isPartial: Bool, _ model: URL) {
        let marker = marker(for: model)
        if isPartial {
            try? Data().write(to: marker)
        } else {
            try? FileManager.default.removeItem(at: marker)
        }
    }
}
