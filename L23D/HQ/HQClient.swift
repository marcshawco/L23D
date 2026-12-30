import Foundation
import Network
import Observation
import Security
import UIKit

/// A Mac running L23D HQ, found on the local network.
struct HQMac: Identifiable, Hashable, Sendable {
    let name: String
    let endpoint: NWEndpoint
    var id: String { name }

    /// Where the same Mac answers pairing requests.
    var pairingEndpoint: NWEndpoint {
        .service(name: name, type: HQ.pairingServiceType, domain: "local.", interface: nil)
    }
}

/// Finds L23D HQ Macs on the same Wi-Fi (Bonjour).
@MainActor
@Observable
final class HQBrowser {
    private(set) var macs: [HQMac] = []
    private(set) var problem: String?
    @ObservationIgnored private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        // Same Wi-Fi only: peer-to-peer stays off (see HQSecurity).
        let browser = NWBrowser(for: .bonjour(type: HQ.serviceType, domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.compactMap { result -> HQMac? in
                if case .service(let name, _, _, _) = result.endpoint {
                    return HQMac(name: name, endpoint: result.endpoint)
                }
                return nil
            }.sorted { $0.name < $1.name }
            Task { @MainActor in self?.macs = found }
        }
        browser.stateUpdateHandler = { [weak self] state in
            let message: String? = switch state {
            case .failed(let error), .waiting(let error):
                "Can't search the network: \(error.localizedDescription). Check Local Network access in Settings → Privacy."
            default:
                nil
            }
            Task { @MainActor in self?.problem = message }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }
}

/// Keeps each paired Mac's key in the Keychain (this device only, never in backups or iCloud).
enum HQPairing {
    private static func query(_ mac: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "com.marcshawco.L23D.hq", kSecAttrAccount: mac]
    }

    static func key(for mac: String) -> Data? {
        var query = query(mac)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let key = result as? Data, key.count == HQSecurity.keySize else { return nil }
        return key
    }

    @discardableResult
    static func save(_ key: Data, for mac: String) -> Bool {
        forget(mac)
        var item = query(mac)
        item[kSecValueData] = key
        item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func forget(_ mac: String) {
        SecItemDelete(query(mac) as CFDictionary)
        UserDefaults.standard.removeObject(forKey: "hq.pairing.\(mac)") // plain-text code from before v0.11
    }
}

/// A build sent to a Mac whose model never made it back (Wi-Fi dropped, app closed).
struct HQPendingJob: Codable, Equatable, Sendable {
    var jobID: UUID
    var macName: String
    var detail: HQDetail

    private static func key(_ scanID: UUID) -> String { "hq.pending.\(scanID.uuidString)" }

    static func load(for scanID: UUID) -> HQPendingJob? {
        UserDefaults.standard.data(forKey: key(scanID)).flatMap { try? JSONDecoder().decode(HQPendingJob.self, from: $0) }
    }

    static func save(_ job: HQPendingJob?, for scanID: UUID) {
        if let job, let data = try? JSONEncoder().encode(job) {
            UserDefaults.standard.set(data, forKey: key(scanID))
        } else {
            UserDefaults.standard.removeObject(forKey: key(scanID))
        }
    }
}

/// Sends one scan to a Mac, waits for the build, and saves the model.
@MainActor
@Observable
final class HQTransfer {
    enum Phase: Equatable {
        case idle
        case connecting
        case uploading(Double)
        case building(Double, String)
        case downloading(Double)
        case done(URL)
        case failed(String)

        var isActive: Bool {
            switch self {
            case .connecting, .uploading, .building, .downloading: true
            default: false
            }
        }
    }

    private(set) var phase: Phase = .idle
    /// Set once every photo reached the Mac. The Mac keeps building even if the
    /// connection drops, so this ID can fetch the model later.
    private(set) var sentJobID: UUID?
    /// The Mac refused our key (it was unpaired, or this isn't the Mac we paired with).
    private(set) var needsPairing = false
    /// The model that arrived is the lighter copy; the full one is on the Mac.
    private(set) var isPhoneCopy = false
    @ObservationIgnored private var connection: HQConnection?
    @ObservationIgnored private var stopReason: String?

    /// Runs the whole round trip. On success the model is at `destination`.
    /// `onSent` runs once the Mac has every photo: from then on, the model can be fetched later.
    func run(
        folder: ScanFolder, scanName: String, mode: ScanMode, detail: HQDetail,
        endpoint: NWEndpoint, key: Data, destination: URL, deviceName: String = UIDevice.current.name,
        onSent: @MainActor (UUID) -> Void = { _ in }
    ) async {
        sentJobID = nil
        await session(endpoint: endpoint, key: key, deviceName: deviceName) { connection in
            // Upload.
            let files = HQPackage.files(in: folder)
            guard !files.isEmpty else { throw HQErrorMessage(message: "This scan has no photos to send.") }
            let total = files.reduce(Int64(0)) { $0 + $1.size }
            let job = HQJobStart(jobID: UUID(), scanName: scanName, mode: mode.rawValue, detail: detail, fileCount: files.count, totalBytes: total)
            try await connection.send(.jobStart, json: job)
            var sent: Int64 = 0
            self.phase = .uploading(0)
            for file in files {
                try await connection.send(.fileHeader, json: HQFileHeader(path: file.path, size: file.size))
                let base = sent
                try await connection.sendFile(.fileData, url: file.url) { [weak self] bytes in
                    let fraction = Double(base + bytes) / Double(max(total, 1))
                    Task { @MainActor in self?.phase = .uploading(fraction) }
                }
                sent += file.size
            }
            try await connection.send(.jobEnd)
            self.sentJobID = job.jobID
            onSent(job.jobID)
            self.phase = .building(0, "Waiting for the Mac")
            try await self.receiveResult(on: connection, destination: destination)
        }
    }

    /// Picks up a job sent earlier whose connection dropped: waits for the build if it is
    /// still running, then downloads the model.
    func fetch(
        jobID: UUID, endpoint: NWEndpoint, key: Data, destination: URL,
        deviceName: String = UIDevice.current.name
    ) async {
        sentJobID = jobID
        await session(endpoint: endpoint, key: key, deviceName: deviceName) { connection in
            try await connection.send(.fetch, json: HQFetch(jobID: jobID))
            self.phase = .building(0, "Checking on the Mac")
            try await self.receiveResult(on: connection, destination: destination)
        }
    }

    /// Pairs with a Mac using the code on its screen. Returns the key to keep, or nil after `.failed`.
    func pair(endpoint: NWEndpoint, code: String, deviceName: String = UIDevice.current.name) async -> Data? {
        phase = .connecting
        sentJobID = nil
        needsPairing = false
        let connection = HQConnection(NWConnection(to: endpoint, using: HQSecurity.pairingParameters()))
        self.connection = connection
        let watchdog = Self.watchdog(for: connection)
        defer {
            watchdog.cancel()
            connection.cancel()
            self.connection = nil
        }
        do {
            try await connection.start()
            return try await HQPairingExchange.pairAsPhone(on: connection, code: code, deviceName: deviceName)
        } catch {
            phase = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            return nil
        }
    }

    /// Gives up on a Mac that doesn't answer.
    private static func watchdog(for connection: HQConnection) -> Task<Void, any Error> {
        Task {
            try await Task.sleep(for: .seconds(15))
            connection.cancel()
        }
    }

    /// Connects (encrypted), says hello, runs `body`, and turns errors into `.failed`.
    private func session(
        endpoint: NWEndpoint, key: Data, deviceName: String,
        _ body: (HQConnection) async throws -> Void
    ) async {
        phase = .connecting
        needsPairing = false
        stopReason = nil
        let connection = HQConnection(NWConnection(to: endpoint, using: HQSecurity.tlsParameters(key: key)))
        let watchdog = Self.watchdog(for: connection)
        self.connection = connection
        defer {
            watchdog.cancel()
            connection.cancel()
            self.connection = nil
        }
        do {
            try await connection.start()
            try await connection.send(.hello, json: HQHello(version: HQ.protocolVersion, deviceName: deviceName))
            let reply = try await connection.receiveMessage()
            guard reply.type == .helloOK else { throw HQTransferError.unexpected(reply.type, expected: .helloOK) }
            watchdog.cancel()
            try await body(connection)
        } catch NWError.tls {
            needsPairing = true
            phase = .failed("This Mac doesn't recognize this iPhone. Type the pairing code shown in L23D HQ to pair again.")
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            phase = .failed(stopReason ?? message)
        }
    }

    /// Progress until the model arrives, then saves it to `destination`.
    private func receiveResult(on connection: HQConnection, destination: URL) async throws {
        while true {
            let message = try await connection.receiveMessage()
            switch message.type {
            case .progress:
                let progress = try JSONDecoder().decode(HQProgress.self, from: message.payload)
                phase = .building(progress.fraction, progress.stage)
            case .resultHeader:
                let header = try JSONDecoder().decode(HQResultHeader.self, from: message.payload)
                // Don't let the other side fill the phone: cap the size and check free space first.
                guard header.size > 0, header.size <= HQ.maxResultSize else { throw HQTransferError.tooLarge }
                if let free = HQ.freeSpace(at: destination.deletingLastPathComponent()), header.size > free - HQ.diskReserve {
                    throw HQTransferError.notEnoughSpace
                }
                phase = .downloading(0)
                let temporary = destination.deletingLastPathComponent().appending(path: "incoming-hq.usdz")
                defer { try? FileManager.default.removeItem(at: temporary) }
                try await connection.receiveFile(.resultData, to: temporary, exactLength: header.size) { [weak self] bytes in
                    let fraction = Double(bytes) / Double(max(header.size, 1))
                    Task { @MainActor in self?.phase = .downloading(fraction) }
                }
                if FileManager.default.fileExists(atPath: destination.path(percentEncoded: false)) {
                    try FileManager.default.removeItem(at: destination)
                }
                try FileManager.default.moveItem(at: temporary, to: destination)
                isPhoneCopy = header.isPhoneCopy ?? false
                PartialModel.mark(header.isPartial ?? false, destination)
                phase = .done(destination)
                return
            default:
                throw HQTransferError.unexpected(message.type, expected: .resultHeader)
            }
        }
    }

    /// `reason` is shown instead of the connection error.
    func cancel(reason: String? = nil) {
        stopReason = reason
        connection?.cancel()
    }
}
