import CoreGraphics
import CryptoKit
import Foundation
import Network
import Testing
@testable import L23D

private let testKey = Data(repeating: 0x5A, count: HQSecurity.keySize)

/// Stands in for the Mac's photogrammetry: checks what arrived and returns the sample model.
final class FakeBuilder: HQBuilder, @unchecked Sendable {
    private let lock = NSLock()
    private var _received: [String] = []
    private var _job: HQJobStart?
    var received: [String] { lock.withLock { _received } }
    var job: HQJobStart? { lock.withLock { _job } }

    func build(job: HQJobStart, folder: ScanFolder, progress: @escaping @Sendable (HQProgress) -> Void) async throws -> URL {
        let files = HQPackage.files(in: folder).map(\.path)
        lock.withLock {
            _received = files
            _job = job
        }
        progress(HQProgress(fraction: 0.5, stage: "Building mesh"))
        try await Task.sleep(for: .milliseconds(1200)) // let a progress message go out
        try folder.create()
        let output = folder.modelDirectory.appending(path: "model-\(job.detail.rawValue).usdz")
        try SampleModel.write(to: output)
        if job.detail == .ultra { // 8K-class texture
            var mesh = try SampleModel.meshData()
            let side = PhoneCopy.maxTextureSide + 256
            let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            mesh.material.baseColor = TextureData(image: context.makeImage()!)
            try USDZWriter.write(mesh, to: output, name: "Big")
        }
        PartialModel.mark(job.scanName == "Partial", output)
        progress(HQProgress(fraction: 1, stage: "Done"))
        return output
    }
}

@MainActor
struct HQLoopbackTests {
    private func makeScanFolder() throws -> ScanFolder {
        let base = FileManager.default.temporaryDirectory.appending(path: "hq-client-\(UUID().uuidString)")
        let folder = ScanStore.folder(for: UUID(), base: base)
        try folder.create()
        try Data(repeating: 7, count: 3 * HQ.chunkSize + 123).write(to: folder.images.appending(path: "0001.jpg")) // multi-chunk file
        try Data([1, 2, 3]).write(to: folder.images.appending(path: "0002.jpg"))
        try FileManager.default.createDirectory(at: folder.masks, withIntermediateDirectories: true)
        try Data([9]).write(to: folder.masks.appending(path: "0001.png"))
        try Data("{\"mode\":\"personHelper\",\"frames\":[]}".utf8).write(to: folder.personManifest)
        return folder
    }

    private func startServer(builder: FakeBuilder, jobs existing: URL? = nil) async throws -> (HQServer, UInt16, URL) {
        let jobs = existing ?? FileManager.default.temporaryDirectory.appending(path: "hq-server-\(UUID().uuidString)")
        let server = HQServer(key: testKey, jobsDirectory: jobs, builder: builder) { _ in }
        let port = try await server.start(serviceName: nil)
        return (server, port, jobs)
    }

    @Test func roundTripSendsPhotosAndReturnsModel() async throws {
        let builder = FakeBuilder()
        let (server, port, jobs) = try await startServer(builder: builder)
        defer { server.stop(); try? FileManager.default.removeItem(at: jobs) }
        let folder = try makeScanFolder()
        defer { try? FileManager.default.removeItem(at: folder.root.deletingLastPathComponent()) }

        let transfer = HQTransfer()
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        await transfer.run(
            folder: folder, scanName: "Test", mode: .personHelper, detail: .full,
            endpoint: endpoint, key: testKey, destination: folder.hqModelFile, deviceName: "Test iPhone"
        )

        #expect(transfer.phase == .done(folder.hqModelFile))
        #expect(folder.hasHQModel)
        #expect(folder.activeModelFile == folder.hqModelFile)
        #expect(builder.received == ["Images/0001.jpg", "Images/0002.jpg", "Masks/0001.png", "frames.json"])
        #expect(builder.job?.detail == .full)
        #expect(builder.job?.scanName == "Test")

        // The big file arrived intact.
        let serverCopy = jobs.appending(path: builder.job!.jobID.uuidString).appending(path: "Images/0001.jpg")
        #expect(try Data(contentsOf: serverCopy) == Data(repeating: 7, count: 3 * HQ.chunkSize + 123))
        // The model that came back loads.
        let stats = try await ModelInspector.stats(for: folder.hqModelFile)
        #expect(stats.triangleCount == 12)
    }

    @Test func modelWithMissingPartsIsMarkedOnThePhone() async throws {
        let (server, port, jobs) = try await startServer(builder: FakeBuilder())
        defer { server.stop(); try? FileManager.default.removeItem(at: jobs) }
        let folder = try makeScanFolder()
        defer { try? FileManager.default.removeItem(at: folder.root.deletingLastPathComponent()) }
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        var sent: UUID?
        // A good build afterwards clears the mark.
        for (name, isPartial) in [("Partial", true), ("Good", false)] {
            let transfer = HQTransfer()
            await transfer.run(
                folder: folder, scanName: name, mode: .object, detail: .full,
                endpoint: endpoint, key: testKey, destination: folder.hqModelFile, deviceName: "Test iPhone"
            ) { sent = $0 }
            #expect(transfer.phase == .done(folder.hqModelFile))
            #expect(sent == transfer.sentJobID)
            #expect(PartialModel.isMarked(folder.hqModelFile) == isPartial)
        }
    }

    @Test func onlyTheSameNetworkCanConnect() {
        #expect(!HQSecurity.tlsParameters(key: testKey).includePeerToPeer)
        #expect(!HQSecurity.pairingParameters().includePeerToPeer)
    }

    @Test func ultraModelArrivesAsALighterCopy() async throws {
        let builder = FakeBuilder()
        let (server, port, jobs) = try await startServer(builder: builder)
        defer { server.stop(); try? FileManager.default.removeItem(at: jobs) }
        let folder = try makeScanFolder()
        defer { try? FileManager.default.removeItem(at: folder.root.deletingLastPathComponent()) }
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)

        let transfer = HQTransfer()
        await transfer.run(
            folder: folder, scanName: "Test", mode: .object, detail: .ultra,
            endpoint: endpoint, key: testKey, destination: folder.hqModelFile, deviceName: "Test iPhone"
        )
        #expect(transfer.phase == .done(folder.hqModelFile))
        #expect(transfer.isPhoneCopy)
        let received = try MeshLoader.load(url: folder.hqModelFile)
        #expect(received.material.baseColor?.width == PhoneCopy.maxTextureSide)

        // The Mac still has the full one, and doesn't confuse the two.
        let onMac = ScanFolder(root: jobs.appending(path: builder.job!.jobID.uuidString))
        let full = try #require(HQServer.finishedModel(in: onMac))
        #expect(full.lastPathComponent == "model-ultra.usdz")
        #expect(try MeshLoader.load(url: full).material.baseColor?.width == PhoneCopy.maxTextureSide + 256)

        // Asking again gives the lighter copy too.
        let again = HQTransfer()
        await again.fetch(jobID: builder.job!.jobID, endpoint: endpoint, key: testKey, destination: folder.hqModelFile, deviceName: "Test iPhone")
        #expect(again.isPhoneCopy)
    }

    @Test func unpairedDeviceCannotConnect() async throws {
        let builder = FakeBuilder()
        let (server, port, jobs) = try await startServer(builder: builder)
        defer { server.stop(); try? FileManager.default.removeItem(at: jobs) }
        let folder = try makeScanFolder()
        defer { try? FileManager.default.removeItem(at: folder.root.deletingLastPathComponent()) }

        let transfer = HQTransfer()
        await transfer.run(
            folder: folder, scanName: "Test", mode: .object, detail: .medium,
            endpoint: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!),
            key: Data(repeating: 1, count: 32), destination: folder.hqModelFile, deviceName: "Intruder"
        )
        guard case .failed = transfer.phase else {
            Issue.record("expected failure, got \(transfer.phase)")
            return
        }
        #expect(transfer.needsPairing)
        #expect(builder.job == nil)
        #expect(!folder.hasHQModel)
    }
}

extension HQLoopbackTests {
    private func local(_ port: UInt16) -> NWEndpoint {
        .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
    }

    @Test func droppedConnectionCanFetchTheModelLater() async throws {
        let builder = FakeBuilder()
        let (server, port, jobs) = try await startServer(builder: builder)
        defer { server.stop(); try? FileManager.default.removeItem(at: jobs) }
        let folder = try makeScanFolder()
        defer { try? FileManager.default.removeItem(at: folder.root.deletingLastPathComponent()) }

        // Send, then drop the connection as soon as the photos are on the Mac.
        let transfer = HQTransfer()
        let run = Task {
            await transfer.run(
                folder: folder, scanName: "Test", mode: .object, detail: .ultra,
                endpoint: local(port), key: testKey, destination: folder.hqModelFile, deviceName: "Test iPhone"
            )
        }
        while transfer.sentJobID == nil { try await Task.sleep(for: .milliseconds(20)) }
        transfer.cancel()
        await run.value
        guard case .failed = transfer.phase else {
            Issue.record("expected the dropped run to fail, got \(transfer.phase)")
            return
        }
        #expect(!folder.hasHQModel)
        let jobID = try #require(transfer.sentJobID)

        // The Mac kept building; a new connection gets the model.
        let again = HQTransfer()
        await again.fetch(jobID: jobID, endpoint: local(port), key: testKey, destination: folder.hqModelFile, deviceName: "Test iPhone")
        #expect(again.phase == .done(folder.hqModelFile))
        #expect(builder.job?.detail == .ultra)
        #expect(try await ModelInspector.stats(for: folder.hqModelFile).triangleCount == 12)

        // After the Mac app restarts, the finished model is still found on disk.
        server.stop()
        let (restarted, newPort, _) = try await startServer(builder: FakeBuilder(), jobs: jobs)
        defer { restarted.stop() }
        try FileManager.default.removeItem(at: folder.hqModelFile)
        let third = HQTransfer()
        await third.fetch(jobID: jobID, endpoint: local(newPort), key: testKey, destination: folder.hqModelFile, deviceName: "Test iPhone")
        #expect(third.phase == .done(folder.hqModelFile))
    }

    @Test func fetchingAnUnknownJobExplains() async throws {
        let (server, port, jobs) = try await startServer(builder: FakeBuilder())
        defer { server.stop(); try? FileManager.default.removeItem(at: jobs) }
        let folder = try makeScanFolder()
        defer { try? FileManager.default.removeItem(at: folder.root.deletingLastPathComponent()) }

        let transfer = HQTransfer()
        await transfer.fetch(jobID: UUID(), endpoint: local(port), key: testKey, destination: folder.hqModelFile, deviceName: "Test iPhone")
        guard case .failed(let message) = transfer.phase else {
            Issue.record("expected failure, got \(transfer.phase)")
            return
        }
        #expect(message.contains("doesn't have that build"))
    }

    @Test func pendingJobIsRemembered() {
        let scanID = UUID()
        let job = HQPendingJob(jobID: UUID(), macName: "Studio", detail: .ultra)
        HQPendingJob.save(job, for: scanID)
        #expect(HQPendingJob.load(for: scanID) == job)
        HQPendingJob.save(nil, for: scanID)
        #expect(HQPendingJob.load(for: scanID) == nil)
    }
}

extension HQLoopbackTests {
    private func wrong(_ code: String) -> String {
        // Differs only in the last digit: the hardest case to notice.
        String(code.dropLast()) + (code.last == "0" ? "1" : "0")
    }

    @Test func pairingGivesTheKeyAndRetiresTheCode() async throws {
        let (server, port, jobs) = try await startServer(builder: FakeBuilder())
        defer { server.stop(); try? FileManager.default.removeItem(at: jobs) }
        let folder = try makeScanFolder()
        defer { try? FileManager.default.removeItem(at: folder.root.deletingLastPathComponent()) }

        let code = await server.pairingCode
        #expect(code.count == HQSecurity.codeLength)
        let transfer = HQTransfer()
        let key = try #require(await transfer.pair(endpoint: local(server.pairingPort), code: code, deviceName: "Test iPhone"))
        #expect(key == testKey)

        // The key works for a real job, and the code doesn't work twice.
        await transfer.run(
            folder: folder, scanName: "Test", mode: .object, detail: .full,
            endpoint: local(port), key: key, destination: folder.hqModelFile, deviceName: "Test iPhone"
        )
        #expect(transfer.phase == .done(folder.hqModelFile))
        #expect(await transfer.pair(endpoint: local(server.pairingPort), code: code, deviceName: "Again") == nil)
    }

    @Test func wrongCodesLockPairingUntilReset() async throws {
        let jobs = FileManager.default.temporaryDirectory.appending(path: "hq-server-\(UUID().uuidString)")
        let server = HQServer(key: testKey, jobsDirectory: jobs, builder: FakeBuilder(), maxWrongCodes: 2, lockout: .seconds(600)) { _ in }
        try await server.start(serviceName: nil)
        defer { server.stop(); try? FileManager.default.removeItem(at: jobs) }

        func attempt(_ code: String) async -> String {
            let transfer = HQTransfer()
            if await transfer.pair(endpoint: local(server.pairingPort), code: code, deviceName: "Guesser") != nil { return "ok" }
            if case .failed(let message) = transfer.phase { return message }
            return "?"
        }
        for _ in 0..<2 {
            let code = await server.pairingCode
            #expect(await attempt(wrong(code)).contains("Wrong pairing code"))
            #expect(await server.pairingCode != code, "a tried code is retired")
        }
        // Paused: the right code is refused too, until someone at the Mac asks for a new one.
        #expect(await attempt(await server.pairingCode).contains("Too many wrong pairing codes"))
        await server.newPairingCode()
        #expect(await attempt(await server.pairingCode) == "ok")
    }

    /// Passes bytes between the two sides and keeps a copy, like someone listening on the Wi-Fi.
    private final class Wiretap: @unchecked Sendable {
        private let lock = NSLock()
        private var heard = Data()
        private var links: [NWConnection] = []
        private let queue = DispatchQueue(label: "tap")
        private var listener: NWListener?
        var bytes: Data { lock.withLock { heard } }

        func start(to target: NWEndpoint) async throws -> UInt16 {
            let listener = try NWListener(using: .tcp)
            self.listener = listener
            listener.newConnectionHandler = { [self] inbound in
                let outbound = NWConnection(to: target, using: .tcp)
                lock.withLock { links += [inbound, outbound] }
                inbound.start(queue: queue)
                outbound.start(queue: queue)
                pump(inbound, outbound)
                pump(outbound, inbound)
            }
            let once = ResumeOnce()
            return await withCheckedContinuation { continuation in
                listener.stateUpdateHandler = { state in
                    if case .ready = state { once.run { continuation.resume(returning: listener.port!.rawValue) } }
                }
                listener.start(queue: queue)
            }
        }

        private func pump(_ from: NWConnection, _ to: NWConnection) {
            from.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [self] data, _, done, error in
                if let data {
                    lock.withLock { heard.append(data) }
                    to.send(content: data, completion: .contentProcessed { _ in })
                }
                if done || error != nil { to.cancel() } else { pump(from, to) }
            }
        }

        func stop() {
            listener?.cancel()
            lock.withLock { links }.forEach { $0.cancel() }
        }
    }

    @Test func nothingReadableCrossesTheNetwork() async throws {
        let (server, port, jobs) = try await startServer(builder: FakeBuilder())
        defer { server.stop(); try? FileManager.default.removeItem(at: jobs) }
        let folder = try makeScanFolder()
        defer { try? FileManager.default.removeItem(at: folder.root.deletingLastPathComponent()) }
        let photo = Data("PRIVATE-PHOTO-CONTENT".utf8)
        try photo.write(to: folder.images.appending(path: "0003.jpg"))

        let pairTap = Wiretap(), scanTap = Wiretap()
        defer { pairTap.stop(); scanTap.stop() }
        let pairPort = try await pairTap.start(to: local(server.pairingPort))
        let scanPort = try await scanTap.start(to: local(port))

        let code = await server.pairingCode
        let transfer = HQTransfer()
        let key = try #require(await transfer.pair(endpoint: local(pairPort), code: code, deviceName: "Test iPhone"))
        await transfer.run(
            folder: folder, scanName: "SecretScanName", mode: .object, detail: .full,
            endpoint: local(scanPort), key: key, destination: folder.hqModelFile, deviceName: "Test iPhone"
        )
        #expect(transfer.phase == .done(folder.hqModelFile))

        #expect(pairTap.bytes.count > 500, "the tap really saw the exchange")
        #expect(pairTap.bytes.range(of: Data(code.utf8)) == nil)
        #expect(pairTap.bytes.range(of: key) == nil)
        #expect(scanTap.bytes.count > 3 * HQ.chunkSize)
        for secret in [photo, Data("SecretScanName".utf8), Data("Images/0001.jpg".utf8), Data("Test iPhone".utf8), key] {
            #expect(scanTap.bytes.range(of: secret) == nil)
        }
    }

    /// Talks to the server by hand, to send things the real app never would.
    private func rawUpload(port: UInt16, job: HQJobStart, path: String, announced: Int64, data: Data) async throws -> String {
        let connection = HQConnection(NWConnection(to: local(port), using: HQSecurity.tlsParameters(key: testKey)))
        defer { connection.cancel() }
        try await connection.start()
        try await connection.send(.hello, json: HQHello(version: HQ.protocolVersion, deviceName: "Raw"))
        _ = try await connection.receiveMessage()
        try await connection.send(.jobStart, json: job)
        try await connection.send(.fileHeader, json: HQFileHeader(path: path, size: announced))
        try await connection.send(.fileData, payload: data)
        do {
            _ = try await connection.receiveMessage()
            return "no error"
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }

    @Test func uploadsOutsideTheScanFoldersAreRefused() async throws {
        let (server, port, jobs) = try await startServer(builder: FakeBuilder())
        defer { server.stop(); try? FileManager.default.removeItem(at: jobs) }

        let job = HQJobStart(jobID: UUID(), scanName: "Evil", mode: "object", detail: .full, fileCount: 1, totalBytes: 3)
        let message = try await rawUpload(port: port, job: job, path: "Model/model-full.usdz", announced: 3, data: Data([1, 2, 3]))
        #expect(message.contains("unsafe file path"))
        // Nothing of the refused job stays on disk.
        #expect(!FileManager.default.fileExists(atPath: jobs.appending(path: job.jobID.uuidString).path(percentEncoded: false)))
    }

    @Test func filesLargerThanAnnouncedAreRefused() async throws {
        let (server, port, jobs) = try await startServer(builder: FakeBuilder())
        defer { server.stop(); try? FileManager.default.removeItem(at: jobs) }

        let job = HQJobStart(jobID: UUID(), scanName: "Big", mode: "object", detail: .full, fileCount: 1, totalBytes: 3)
        let lied = try await rawUpload(port: port, job: job, path: "Images/0001.jpg", announced: 3, data: Data(repeating: 1, count: 5000))
        #expect(lied.contains("not the size"))

        let huge = HQJobStart(jobID: UUID(), scanName: "Huge", mode: "object", detail: .full, fileCount: 1, totalBytes: HQ.maxJobSize + 1)
        let refused = try await rawUpload(port: port, job: huge, path: "Images/0001.jpg", announced: 1, data: Data([1]))
        #expect(refused.contains("larger than allowed"))
    }

    @Test func aJobIDCanOnlyBeUsedOnce() async throws {
        let builder = FakeBuilder()
        let (server, port, jobs) = try await startServer(builder: builder)
        defer { server.stop(); try? FileManager.default.removeItem(at: jobs) }
        let folder = try makeScanFolder()
        defer { try? FileManager.default.removeItem(at: folder.root.deletingLastPathComponent()) }

        let transfer = HQTransfer()
        await transfer.run(
            folder: folder, scanName: "Test", mode: .object, detail: .full,
            endpoint: local(port), key: testKey, destination: folder.hqModelFile, deviceName: "Test iPhone"
        )
        let jobID = try #require(transfer.sentJobID)
        let again = HQJobStart(jobID: jobID, scanName: "Again", mode: "object", detail: .full, fileCount: 1, totalBytes: 1)
        let message = try await rawUpload(port: port, job: again, path: "Images/0001.jpg", announced: 1, data: Data([1]))
        #expect(message.contains("already sent"))
        // The first job's photos are untouched.
        #expect(FileManager.default.fileExists(atPath: jobs.appending(path: jobID.uuidString).appending(path: "Images/0002.jpg").path(percentEncoded: false)))
    }
}

struct HQGuardTests {
    @Test func lockoutEndsAfterTheWait() async {
        let desk = HQPairingDesk(maxWrongCodes: 2, lockout: .seconds(60))
        let start = ContinuousClock.now
        for _ in 0..<2 {
            #expect(await desk.begin(now: start) == .ready(code: await desk.code))
            #expect(await desk.begin(now: start) == .busy) // one at a time
            await desk.finish(codeUsed: true, success: false, now: start)
        }
        #expect(await desk.begin(now: start + .seconds(10)) == .lockedOut(seconds: 51))
        #expect(await desk.begin(now: start + .seconds(61)) == .ready(code: await desk.code))
    }

    @Test func onlyAFewUnpairedConnectionsAtOnce() async {
        let desk = HQPairingDesk()
        for _ in 0..<HQ.maxUnpairedConnections { #expect(await desk.beginUnpaired()) }
        #expect(await desk.beginUnpaired() == false)
        await desk.endUnpaired()
        #expect(await desk.beginUnpaired())
    }

    /// Someone in the middle has to use their own keys, so neither side accepts them even
    /// when both real sides have the same code.
    @Test func swappedKeysAreCaught() throws {
        let phone = Curve25519.KeyAgreement.PrivateKey(), mac = Curve25519.KeyAgreement.PrivateKey(), middle = Curve25519.KeyAgreement.PrivateKey()
        func key(_ k: Curve25519.KeyAgreement.PrivateKey) -> Data { k.publicKey.rawRepresentation }
        let code = "12345678", nonce = HQSecurity.randomBytes(32)
        let phoneSide = try HQPairingExchange(role: .phone, code: code, privateKey: phone, phoneKey: key(phone), macKey: key(middle))
        let macSide = try HQPairingExchange(role: .mac, code: code, privateKey: mac, phoneKey: key(middle), macKey: key(mac))
        #expect(throws: HQPairingError.wrongCode) { try macSide.verify(phoneSide.commitment(round: 0, nonce: nonce), nonce: nonce, round: 0) }
        #expect(throws: HQPairingError.wrongCode) { try phoneSide.verify(macSide.commitment(round: 0, nonce: nonce), nonce: nonce, round: 0) }
        #expect(throws: HQPairingError.badKey) { try phoneSide.open(try macSide.seal(testKey)) }

        // Same keys: works, but a side's own message can't be bounced back at it.
        let a = try HQPairingExchange(role: .phone, code: code, privateKey: phone, phoneKey: key(phone), macKey: key(mac))
        let b = try HQPairingExchange(role: .mac, code: code, privateKey: mac, phoneKey: key(phone), macKey: key(mac))
        try b.verify(a.commitment(round: 3, nonce: nonce), nonce: nonce, round: 3)
        #expect(throws: HQPairingError.wrongCode) { try a.verify(a.commitment(round: 3, nonce: nonce), nonce: nonce, round: 3) }
        try b.checkConfirmation(a.confirmation())
        #expect(try a.open(try b.seal(testKey)) == testKey)
    }

    @Test func keychainRemembersAndForgets() {
        let mac = "Test Mac \(UUID().uuidString)"
        #expect(HQPairing.key(for: mac) == nil)
        #expect(HQPairing.save(testKey, for: mac))
        #expect(HQPairing.key(for: mac) == testKey)
        HQPairing.forget(mac)
        #expect(HQPairing.key(for: mac) == nil)
    }

    @Test func uploadsAreLimitedToScanFolders() {
        for path in ["Images/0001.jpg", "Masks/0001.png", "Depth/0001.bin", "Checkpoint/a/b.dat", "frames.json"] {
            #expect(HQPackage.isAllowedUpload(path))
        }
        for path in ["Model/model.usdz", "Blender/scene.blend", "thumbnail.jpg", "Images/../Model/x", "/etc/passwd", "Images"] {
            #expect(!HQPackage.isAllowedUpload(path))
        }
    }

    @Test func frameListCannotPointOutsideTheScan() throws {
        func manifest(image: String, mask: String? = nil, depth: String? = nil) -> PersonCaptureManifest {
            PersonCaptureManifest(mode: "personHelper", frames: [
                .init(index: 1, image: image, mask: mask, depth: depth, depthWidth: 0, depthHeight: 0, cameraTransform: nil, ring: 0, slice: 0),
            ])
        }
        try manifest(image: "Images/0001.jpg", mask: "Masks/0001.png", depth: "Depth/0001.bin").validatePaths()
        #expect(throws: PersonCaptureManifest.UnsafePath.self) { try manifest(image: "../../../Pictures/private.jpg").validatePaths() }
        #expect(throws: PersonCaptureManifest.UnsafePath.self) { try manifest(image: "/Users/me/private.jpg").validatePaths() }
        #expect(throws: PersonCaptureManifest.UnsafePath.self) { try manifest(image: "Model/model.usdz").validatePaths() }
        #expect(throws: PersonCaptureManifest.UnsafePath.self) { try manifest(image: "Images/1.jpg", mask: "Images/../../x.png").validatePaths() }
        #expect(throws: PersonCaptureManifest.UnsafePath.self) { try manifest(image: "Images/1.jpg", depth: "Masks/1.bin").validatePaths() }

        // Loading from disk checks too.
        let base = FileManager.default.temporaryDirectory.appending(path: "manifest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let folder = ScanStore.folder(for: UUID(), base: base)
        try folder.create()
        try JSONEncoder().encode(manifest(image: "../../secret.jpg")).write(to: folder.personManifest)
        #expect(throws: PersonCaptureManifest.UnsafePath.self) { try PersonFrameStore.loadManifest(from: folder) }
    }

    @Test func damagedZipDoesNotCrash() {
        var writer = ZipWriter(alignment: 64)
        writer.add(name: "a.txt", data: Data("hello".utf8))
        writer.add(name: "b.txt", data: Data("world".utf8))
        let good = writer.finish()
        #expect(ZipReader.storedEntries(in: good).map(\.name) == ["a.txt", "b.txt"])

        // Flip every byte in turn to 0xFF, and cut the file at every length: must never crash.
        var bytes = [UInt8](good)
        for i in bytes.indices {
            let saved = bytes[i]
            bytes[i] = 0xFF
            _ = ZipReader.storedEntries(in: Data(bytes))
            bytes[i] = saved
        }
        for length in 0..<good.count {
            _ = ZipReader.storedEntries(in: good.prefix(length))
        }
    }
}

struct HQProtocolTests {
    @Test func headerRoundTrips() {
        let header = HQMessageHeader(type: .fileData, length: 5_000_000_123)
        let encoded = header.encoded
        #expect(encoded.count == HQMessageHeader.size)
        #expect(HQMessageHeader(encoded) == header)
        #expect(HQMessageHeader(encoded)?.type == .fileData)
        #expect(HQMessageHeader(Data([1, 2])) == nil)
    }

    @Test func onlySafeRelativePathsAreAccepted() {
        #expect(HQPackage.isSafe("Images/0001.jpg"))
        #expect(HQPackage.isSafe("frames.json"))
        #expect(!HQPackage.isSafe("../etc/passwd"))
        #expect(!HQPackage.isSafe("/tmp/x"))
        #expect(!HQPackage.isSafe("Images/../../x"))
        #expect(!HQPackage.isSafe("Images//x"))
        #expect(!HQPackage.isSafe(""))
    }

    @Test func detailLevelsAreDescribed() {
        #expect(HQDetail.allCases.map(\.title) == ["Medium", "Full", "Raw", "Ultra"])
        #expect(HQDetail.allCases.allSatisfy { !$0.help.isEmpty })
    }
}
