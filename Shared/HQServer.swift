import Foundation
import Network

/// Turns a received scan folder into a model file. The Mac app uses photogrammetry;
/// tests use a fake.
protocol HQBuilder: Sendable {
    func build(job: HQJobStart, folder: ScanFolder, progress: @escaping @Sendable (HQProgress) -> Void) async throws -> URL
}

/// What the server tells its UI.
enum HQServerEvent: Sendable {
    case listening(port: UInt16)
    case stopped(String?)
    case clientConnected(String)
    case rejected(String)
    /// The code to show; it changes after every use.
    case pairingCode(String)
    case paired(String)
    case jobReceiving(HQJobStart, fraction: Double)
    case jobBuilding(HQJobStart, HQProgress)
    case jobFinished(HQJobStart, model: URL)
    case jobFailed(HQJobStart, String)
}

/// Listens on the local network (Bonjour), receives scans, builds them, sends models back.
final class HQServer: @unchecked Sendable {
    /// The long random key that paired iPhones hold.
    private let key: Data
    let jobsDirectory: URL
    private let builder: any HQBuilder
    private let onEvent: @Sendable (HQServerEvent) -> Void
    private let queue = DispatchQueue(label: "l23d.hq.server")
    private var listener: NWListener?
    private let registry = HQJobRegistry()
    private let live = LiveConnections()

    private var pairingListener: NWListener?
    private(set) var pairingPort: UInt16 = 0
    private let desk: HQPairingDesk

    init(
        key: Data, jobsDirectory: URL, builder: any HQBuilder,
        maxWrongCodes: Int = HQ.maxWrongCodes, lockout: Duration = HQ.lockout,
        onEvent: @escaping @Sendable (HQServerEvent) -> Void
    ) {
        precondition(key.count == HQSecurity.keySize)
        self.desk = HQPairingDesk(maxWrongCodes: maxWrongCodes, lockout: lockout)
        self.key = key
        self.jobsDirectory = jobsDirectory
        self.builder = builder
        self.onEvent = onEvent
    }

    /// Starts listening: one encrypted port for paired iPhones, one for pairing.
    /// Returns the encrypted port. `serviceName` nil = don't advertise (tests).
    @discardableResult
    func start(serviceName: String?, port: NWEndpoint.Port = .any) async throws -> UInt16 {
        let listener = try NWListener(using: HQSecurity.tlsParameters(key: key), on: port)
        let pairing = try NWListener(using: HQSecurity.pairingParameters(), on: .any)
        if let serviceName {
            listener.service = NWListener.Service(name: serviceName, type: HQ.serviceType)
            pairing.service = NWListener.Service(name: serviceName, type: HQ.pairingServiceType)
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            Task {
                let connection = HQConnection(connection)
                self.live.add(connection)
                await self.session(connection)
                self.live.remove(connection)
            }
        }
        pairing.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            Task { await self.pair(HQConnection(connection)) }
        }
        self.listener = listener
        self.pairingListener = pairing
        do {
            pairingPort = try await run(pairing)
            let port = try await run(listener)
            onEvent(.listening(port: port))
            onEvent(.pairingCode(await desk.code))
            return port
        } catch {
            listener.cancel()
            pairing.cancel()
            throw error
        }
    }

    private func run(_ listener: NWListener) async throws -> UInt16 {
        let once = ResumeOnce()
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [onEvent] state in
                switch state {
                case .ready:
                    once.run { continuation.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let error):
                    once.run { continuation.resume(throwing: error) }
                    onEvent(.stopped(error.localizedDescription))
                case .cancelled:
                    once.run { continuation.resume(throwing: HQTransferError.closed) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        pairingListener?.cancel()
        pairingListener = nil
        live.cancelAll() // builds keep running; only the connections end
        onEvent(.stopped(nil))
    }

    // MARK: - Pairing

    var pairingCode: String { get async { await desk.code } }

    func newPairingCode() async {
        await desk.reset()
        onEvent(.pairingCode(await desk.code))
    }

    private func pair(_ connection: HQConnection) async {
        defer { connection.cancel() }
        guard await desk.beginUnpaired() else { return }
        let watchdog = Task {
            try await Task.sleep(for: HQ.helloTimeout)
            connection.cancel()
        }
        await exchange(on: connection)
        watchdog.cancel()
        await desk.endUnpaired()
    }

    private func exchange(on connection: HQConnection) async {
        func refuse(_ message: String) async {
            try? await connection.send(.error, json: HQErrorMessage(message: message))
            await connection.discardIncoming(for: .seconds(2))
        }
        guard (try? await connection.start()) != nil,
              let start = try? await connection.receiveJSON(.pairStart, as: HQPairStart.self, maxLength: HQ.maxHelloSize) else { return }
        guard start.version == HQ.protocolVersion else {
            return await refuse(HQTransferError.wrongVersion.errorDescription!)
        }
        let name = String(start.deviceName.prefix(60))
        let code: String
        switch await desk.begin() {
        case .ready(let current):
            code = current
        case .busy:
            return await refuse("Another device is pairing right now. Try again in a moment.")
        case .lockedOut(let seconds):
            let minutes = max(1, seconds / 60)
            onEvent(.rejected("\(name) (too many wrong codes, so pairing is paused for \(minutes) min)"))
            return await refuse("Too many wrong pairing codes. Wait \(minutes) min, or press New Code in L23D HQ on your Mac.")
        }
        var used = false
        do {
            try await HQPairingExchange.pairAsMac(on: connection, start: start, code: code, key: key) { used = true }
            await desk.finish(codeUsed: used, success: true)
            onEvent(.pairingCode(await desk.code))
            onEvent(.paired(name))
        } catch {
            await desk.finish(codeUsed: used, success: false)
            onEvent(.pairingCode(await desk.code))
            if used { onEvent(.rejected(name)) }
            await refuse((error as? HQPairingError)?.errorDescription ?? HQPairingError.badKey.errorDescription!)
        }
    }

    // MARK: - One client

    private func session(_ connection: HQConnection) async {
        // Only a few devices may be connected without having proved they are paired.
        guard await desk.beginUnpaired() else {
            connection.cancel()
            return
        }
        var unpaired = true
        do {
            // The TLS handshake and the hello must be quick, or the connection is dropped.
            let watchdog = Task {
                try await Task.sleep(for: HQ.helloTimeout)
                connection.cancel()
            }
            defer { watchdog.cancel() }
            try await connection.start() // fails for a device without the key
            let hello = try await connection.receiveJSON(.hello, as: HQHello.self, maxLength: HQ.maxHelloSize)
            watchdog.cancel()
            await desk.endUnpaired()
            unpaired = false
            guard hello.version == HQ.protocolVersion else {
                try? await connection.send(.error, json: HQErrorMessage(message: HQTransferError.wrongVersion.errorDescription!))
                connection.cancel()
                return
            }
            try await connection.send(.helloOK, json: HQEmpty())
            onEvent(.clientConnected(String(hello.deviceName.prefix(60))))

            while true {
                let message: (type: HQMessageType?, payload: Data)
                do {
                    message = try await connection.receiveMessage()
                } catch {
                    break // client finished and closed
                }
                switch message.type {
                case .jobStart:
                    try await handle(try JSONDecoder().decode(HQJobStart.self, from: message.payload), on: connection)
                case .fetch:
                    try await handleFetch(try JSONDecoder().decode(HQFetch.self, from: message.payload).jobID, on: connection)
                default:
                    throw HQTransferError.unexpected(message.type, expected: .jobStart)
                }
            }
        } catch {
            // Connection-level failure; nothing more to tell the client.
        }
        if unpaired { await desk.endUnpaired() }
        connection.cancel()
    }

    private func handle(_ job: HQJobStart, on connection: HQConnection) async throws {
        let folder = ScanFolder(root: jobsDirectory.appending(path: job.jobID.uuidString, directoryHint: .isDirectory))
        // A job ID may be used once: a second upload must not wipe a job that exists.
        guard await registry.entry(job.jobID) == nil,
              !FileManager.default.fileExists(atPath: folder.root.path(percentEncoded: false)) else {
            let error = HQErrorMessage(message: "That job was already sent to this Mac.")
            try? await connection.send(.error, json: error)
            await connection.discardIncoming(for: .seconds(3))
            throw error
        }
        do {
            // Refuse oversized jobs before taking a single byte.
            guard job.fileCount > 0, job.fileCount <= HQ.maxFilesPerJob else { throw HQTransferError.tooManyFiles }
            guard job.totalBytes >= 0, job.totalBytes <= HQ.maxJobSize else { throw HQTransferError.tooLarge }
            if let free = HQ.freeSpace(at: jobsDirectory), job.totalBytes > free - HQ.diskReserve {
                throw HQTransferError.notEnoughSpace
            }
            try folder.create()

            // 1. Receive files (only into the folders a scan uses, and never more than announced).
            var received: Int64 = 0
            for _ in 0..<job.fileCount {
                let header = try await connection.receiveJSON(.fileHeader, as: HQFileHeader.self)
                guard HQPackage.isAllowedUpload(header.path) else { throw HQTransferError.badPath(header.path) }
                guard header.size >= 0, header.size <= HQ.maxFileSize, received + header.size <= job.totalBytes else {
                    throw HQTransferError.tooLarge
                }
                let base = received
                let total = max(job.totalBytes, 1)
                try await connection.receiveFile(
                    .fileData, to: folder.root.appending(path: header.path), exactLength: header.size
                ) { [onEvent] bytes in
                    onEvent(.jobReceiving(job, fraction: Double(base + bytes) / Double(total)))
                }
                received += header.size
            }
            let end = try await connection.receiveMessage()
            guard end.type == .jobEnd else { throw HQTransferError.unexpected(end.type, expected: .jobEnd) }
        } catch {
            // A half-received job is useless: don't leave its files on the disk.
            try? FileManager.default.removeItem(at: folder.root)
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            onEvent(.jobFailed(job, message))
            try? await connection.send(.error, json: HQErrorMessage(message: message))
            await connection.discardIncoming(for: .seconds(3))
            throw error
        }

        // 2. Build in its own task, so it finishes (and the Mac keeps the model)
        //    even if the iPhone drops off the Wi-Fi. The iPhone can fetch it later.
        let latest = LatestProgress()
        let build = Task { [builder, onEvent] () throws -> URL in
            do {
                let model = try await builder.build(job: job, folder: folder) { progress in
                    latest.value = progress
                    onEvent(.jobBuilding(job, progress))
                }
                Self.makePhoneCopy(of: model) { progress in
                    latest.value = progress
                    onEvent(.jobBuilding(job, progress))
                }
                onEvent(.jobFinished(job, model: model))
                return model
            } catch {
                onEvent(.jobFailed(job, (error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
                throw error
            }
        }
        await registry.add(job.jobID, HQJobRegistry.Entry(build: build, progress: latest))

        // 3. Send progress, then the model.
        try await deliver(build: build, progress: latest, on: connection)
    }

    /// The iPhone asks again for a job it sent before (its connection dropped).
    private func handleFetch(_ jobID: UUID, on connection: HQConnection) async throws {
        if let entry = await registry.entry(jobID) {
            try await deliver(build: entry.build, progress: entry.progress, on: connection)
            return
        }
        // Built before the Mac app restarted: the model is still on disk.
        let folder = ScanFolder(root: jobsDirectory.appending(path: jobID.uuidString, directoryHint: .isDirectory))
        if let model = Self.finishedModel(in: folder) {
            try await sendResult(model, on: connection)
        } else {
            try await connection.send(.error, json: HQErrorMessage(
                message: "This Mac doesn't have that build anymore (it may have been stopped). Send the photos again."
            ))
        }
    }

    /// If the copy can't be made, the iPhone gets the full model.
    private static func makePhoneCopy(of model: URL, progress: (HQProgress) -> Void) {
        progress(HQProgress(fraction: 1, stage: PhoneCopy.stage))
        _ = try? PhoneCopy.make(from: model)
    }

    /// Newest built model in a job folder, if any.
    static func finishedModel(in folder: ScanFolder) -> URL? {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: folder.modelDirectory, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        return items
            .filter { $0.lastPathComponent.hasPrefix("model-") && $0.pathExtension.lowercased() == "usdz" }
            .max {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a < b
            }
    }

    private func deliver(build: Task<URL, any Error>, progress latest: LatestProgress, on connection: HQConnection) async throws {
        let ticker = Task {
            var last: HQProgress?
            while !Task.isCancelled {
                if let now = latest.value, now != last {
                    last = now
                    try? await connection.send(.progress, json: now)
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        let model: URL
        do {
            model = try await build.value
        } catch {
            ticker.cancel()
            _ = await ticker.result
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            try? await connection.send(.error, json: HQErrorMessage(message: message))
            throw error
        }
        ticker.cancel()
        _ = await ticker.result
        try await sendResult(model, on: connection)
    }

    private func sendResult(_ model: URL, on connection: HQConnection) async throws {
        let copy = PhoneCopy.existing(for: model)
        let file = copy ?? model
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0
        try await connection.send(.resultHeader, json: HQResultHeader(size: Int64(size), isPhoneCopy: copy != nil, isPartial: PartialModel.isMarked(model)))
        try await connection.sendFile(.resultData, url: file)
    }
}

/// Open connections, so stopping the server (or unpairing) really ends them.
final class LiveConnections: @unchecked Sendable {
    private let lock = NSLock()
    private var open: [ObjectIdentifier: HQConnection] = [:]

    func add(_ connection: HQConnection) { lock.withLock { open[ObjectIdentifier(connection)] = connection } }
    func remove(_ connection: HQConnection) { lock.withLock { open[ObjectIdentifier(connection)] = nil } }
    func cancelAll() {
        let all = lock.withLock { Array(open.values) }
        all.forEach { $0.cancel() }
    }
}

/// Builds the server knows about (running or finished) since it started.
actor HQJobRegistry {
    struct Entry: Sendable {
        var build: Task<URL, any Error>
        var progress: LatestProgress
    }

    private var entries: [UUID: Entry] = [:]
    private var finished: [UUID] = []
    private let maxFinished: Int

    init(maxFinished: Int = 20) { self.maxFinished = maxFinished }

    func add(_ id: UUID, _ entry: Entry) {
        entries[id] = entry
        Task {
            _ = await entry.build.result
            finish(id)
        }
    }

    /// Keeps only the newest finished builds. Older models are still found on disk.
    private func finish(_ id: UUID) {
        finished.append(id)
        while finished.count > maxFinished { entries[finished.removeFirst()] = nil }
    }

    func entry(_ id: UUID) -> Entry? { entries[id] }
}

/// Thread-safe "latest value" box.
final class LatestProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: HQProgress?

    var value: HQProgress? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
