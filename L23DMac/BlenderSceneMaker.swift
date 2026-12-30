import AppKit
import Foundation

/// Runs Blender in the background to turn a model into a ready-to-render, photoreal .blend
/// (plus a preview render), using the bundled `l23d_scene.py`.
enum BlenderSceneMaker {
    struct Result: Sendable, Equatable {
        var blend: URL
        var preview: URL?
        var triangles: Int?
        var device: String?
        /// The light in the scan was found and stored in the model, so exports can remove it.
        var hasLightMap = false
    }

    enum Failure: LocalizedError {
        case noBlender
        case noScript
        case blenderFailed(String)
        case tooSlow

        var errorDescription: String? {
            switch self {
            case .noBlender: "Blender isn't installed. Install it from blender.org to get ready-made .blend files."
            case .noScript: "The Blender scene script is missing from the app."
            case .tooSlow: "Blender took too long, so it was stopped. The model itself is fine."
            case .blenderFailed(let detail): "Blender couldn't make the scene: \(detail)"
            }
        }
    }

    /// The Blender executable, if Blender is installed.
    static func findBlender() -> URL? {
        var candidates = [
            URL(fileURLWithPath: "/Applications/Blender.app"),
            FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications/Blender.app"),
        ]
        if let found = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "org.blenderfoundation.blender") {
            candidates.insert(found, at: 0)
        }
        for app in candidates {
            let binary = app.appending(path: "Contents/MacOS/Blender")
            if FileManager.default.isExecutableFile(atPath: binary.path(percentEncoded: false)) {
                return binary
            }
        }
        return nil
    }

    static var scriptURL: URL? {
        Bundle.main.url(forResource: "l23d_scene", withExtension: "py")
    }

    /// Progress text while Blender works.
    static let stage = "Making Blender scene"
    static let timeLimit: TimeInterval = 15 * 60

    /// Makes `scene.blend` and `preview.png` in `directory`, and adds the scan's light map to the model.
    static func make(model: URL, in directory: URL, blender: URL, script: URL, previewSamples: Int = 64) async throws -> Result {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blend = directory.appending(path: "scene.blend")
        let preview = directory.appending(path: "preview.png")
        let lightMap = directory.appending(path: "light.png")
        try? FileManager.default.removeItem(at: lightMap)
        let arguments = [
            "-b", "--factory-startup", "--python", script.path(percentEncoded: false), "--",
            "--model", model.path(percentEncoded: false),
            "--out", blend.path(percentEncoded: false),
            "--light-map", lightMap.path(percentEncoded: false),
            "--render", preview.path(percentEncoded: false),
            "--preview-samples", String(previewSamples),
        ]
        let output = try await run(blender, arguments: arguments)
        guard let line = output.split(separator: "\n").last(where: { $0.hasPrefix("L23D_RESULT ") }),
              let json = try? JSONSerialization.jsonObject(with: Data(line.dropFirst("L23D_RESULT ".count).utf8)) as? [String: Any] else {
            let tail = output.split(separator: "\n").suffix(5).joined(separator: " ")
            throw Failure.blenderFailed(tail.isEmpty ? "no output" : tail)
        }
        // Without a light map the model is still complete; only the export switch is missing.
        let embedded = (try? LightMap.embed(Data(contentsOf: lightMap), in: model)) != nil
        return Result(
            blend: blend,
            preview: FileManager.default.fileExists(atPath: preview.path(percentEncoded: false)) ? preview : nil,
            triangles: json["triangles"] as? Int,
            device: json["device"] as? String,
            hasLightMap: embedded
        )
    }

    /// Finds the light in a model and stores it inside, without making a scene.
    static func addLightMap(to model: URL, in directory: URL, blender: URL, script: URL) async throws {
        let lightMap = directory.appending(path: "light-phone.png")
        defer { try? FileManager.default.removeItem(at: lightMap) }
        _ = try await run(blender, arguments: [
            "-b", "--factory-startup", "--python", script.path(percentEncoded: false), "--",
            "--model", model.path(percentEncoded: false), "--light-map", lightMap.path(percentEncoded: false),
        ])
        try LightMap.embed(Data(contentsOf: lightMap), in: model)
    }

    /// Runs a process and returns its combined output. Stops it after `timeLimit`.
    static func run(_ executable: URL, arguments: [String], timeLimit: TimeInterval = timeLimit) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            // A thread of its own: reading to the end waits until the process is done.
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                let expired = Flag()
                let id = process.processIdentifier
                let deadline = DispatchWorkItem {
                    expired.set()
                    kill(id, SIGKILL)
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeLimit, execute: deadline)
                let output = pipe.fileHandleForReading.readDataToEndOfFile()
                deadline.cancel()
                process.waitUntilExit()

                let text = String(decoding: output, as: UTF8.self)
                if expired.isSet {
                    continuation.resume(throwing: Failure.tooSlow)
                } else if process.terminationStatus == 0 {
                    continuation.resume(returning: text)
                } else {
                    let tail = text.split(separator: "\n").suffix(5).joined(separator: " ")
                    continuation.resume(throwing: Failure.blenderFailed("exit \(process.terminationStatus): \(tail)"))
                }
            }
        }
    }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}
