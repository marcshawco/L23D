import CryptoKit
import Foundation
import Network
import Security

/// How HQ mode keeps scans private on the network.
///
/// 1. **Pairing (once per iPhone).** The Mac shows an 8-digit, single-use code. Both sides make
///    fresh X25519 keys and prove they know the code one digit at a time (the same idea as
///    Bluetooth's "passkey entry"), so the code itself is never sent and recording the traffic
///    doesn't help guess it. The Mac then sends its long random key, encrypted.
/// 2. **Everything else** is TLS with that key (`ECDHE_PSK`), so each side proves it knows the
///    key and every connection gets fresh encryption keys (forward secrecy).
enum HQSecurity {
    static let keySize = 32
    static let codeLength = 8

    static func randomBytes(_ count: Int) -> Data {
        SymmetricKey(size: SymmetricKeySize(bitCount: count * 8)).withUnsafeBytes { Data($0) }
    }

    /// Digits from the system's secure random generator.
    static func newCode() -> String {
        String((0..<codeLength).map { _ in Character(String(Int.random(in: 0...9))) })
    }

    /// Notices a device that vanished (walked out of Wi-Fi range) instead of waiting forever.
    private static func tcpOptions() -> NWProtocolTCP.Options {
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 30
        tcp.keepaliveInterval = 10
        tcp.keepaliveCount = 3
        return tcp
    }

    /// Encrypted connection settings for paired devices. A device without the key can't connect.
    static func tlsParameters(key: Data) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let psk = key.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("l23d-hq".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, psk as __DispatchData, identity as __DispatchData)
        // TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256 (RFC 7905). Pre-shared keys need TLS 1.2 here.
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: 0xCCAC)!)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        // No resumption: a device that was unpaired must not get back in with an old session.
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        sec_protocol_options_set_tls_tickets_enabled(options, false)
        let parameters = NWParameters(tls: tls, tcp: tcpOptions())
        parameters.includePeerToPeer = true
        return parameters
    }

    /// Plain connection, used only for the pairing exchange (which protects itself).
    static func pairingParameters() -> NWParameters {
        let parameters = NWParameters(tls: nil, tcp: tcpOptions())
        parameters.includePeerToPeer = true
        return parameters
    }
}

struct HQPairStart: Codable, Sendable {
    var version: Int
    var publicKey: Data
    var deviceName: String
}

struct HQPairReply: Codable, Sendable {
    var publicKey: Data
}

enum HQPairingError: LocalizedError, Equatable {
    case wrongCode
    case badKey

    var errorDescription: String? {
        switch self {
        case .wrongCode: "Wrong pairing code. L23D HQ now shows a new code on your Mac; type that one."
        case .badKey: "Pairing failed. Try again."
        }
    }
}

/// The maths of one pairing exchange. Each round proves one digit: both sides first send a
/// commitment (which hides their digit), then open it. Someone in the middle has to guess each
/// digit before seeing it, and one wrong guess ends the exchange and retires the code.
struct HQPairingExchange {
    enum Role: String { case phone, mac }

    let role: Role
    let digits: [UInt8]
    let transcript: Data
    private let sealKey: SymmetricKey
    private let confirmKey: SymmetricKey

    init(role: Role, code: String, privateKey: Curve25519.KeyAgreement.PrivateKey, phoneKey: Data, macKey: Data) throws {
        guard code.utf8.count == HQSecurity.codeLength, code.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw HQPairingError.wrongCode
        }
        guard phoneKey.count == 32, macKey.count == 32, phoneKey != macKey else { throw HQPairingError.badKey }
        self.role = role
        digits = Array(code.utf8)
        transcript = Data(SHA256.hash(data: Data("L23D pairing v1".utf8) + phoneKey + macKey))
        let peer = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: role == .phone ? macKey : phoneKey)
        let shared = try privateKey.sharedSecretFromKeyAgreement(with: peer)
        sealKey = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript, sharedInfo: Data("seal".utf8), outputByteCount: 32)
        confirmKey = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript, sharedInfo: Data("confirm".utf8), outputByteCount: 32)
    }

    private func message(_ side: Role, round: Int) -> Data {
        transcript + Data("\(side.rawValue)/\(round)/".utf8) + Data([digits[round]])
    }

    /// Commitment to this side's digit for `round`, keyed by a fresh random nonce.
    func commitment(round: Int, nonce: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message(role, round: round), using: SymmetricKey(data: nonce)))
    }

    /// Checks the other side's opened commitment against our own digit.
    func verify(_ commitment: Data, nonce: Data, round: Int) throws {
        guard nonce.count == 32, HMAC<SHA256>.isValidAuthenticationCode(
            commitment, authenticating: message(role == .phone ? .mac : .phone, round: round), using: SymmetricKey(data: nonce)
        ) else { throw HQPairingError.wrongCode }
    }

    /// Proof from the iPhone that it holds the same keys.
    func confirmation() -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: transcript, using: confirmKey))
    }

    func checkConfirmation(_ data: Data) throws {
        guard HMAC<SHA256>.isValidAuthenticationCode(data, authenticating: transcript, using: confirmKey) else {
            throw HQPairingError.badKey
        }
    }

    func seal(_ key: Data) throws -> Data {
        try ChaChaPoly.seal(key, using: sealKey, authenticating: transcript).combined
    }

    func open(_ sealed: Data) throws -> Data {
        guard let box = try? ChaChaPoly.SealedBox(combined: sealed),
              let key = try? ChaChaPoly.open(box, using: sealKey, authenticating: transcript),
              key.count == HQSecurity.keySize else { throw HQPairingError.badKey }
        return key
    }

    // MARK: - The exchange over a connection

    private static let maxMessage: UInt64 = 1024

    private static func expect(_ type: HQMessageType, on connection: HQConnection) async throws -> Data {
        let message = try await connection.receiveMessage(maxLength: maxMessage)
        guard message.type == type else { throw HQTransferError.unexpected(message.type, expected: type) }
        return message.payload
    }

    /// iPhone side. Returns the Mac's key.
    static func pairAsPhone(on connection: HQConnection, code: String, deviceName: String) async throws -> Data {
        let mine = Curve25519.KeyAgreement.PrivateKey()
        let myKey = mine.publicKey.rawRepresentation
        try await connection.send(.pairStart, json: HQPairStart(version: HQ.protocolVersion, publicKey: myKey, deviceName: String(deviceName.prefix(60))))
        let reply = try await connection.receiveJSON(.pairReply, as: HQPairReply.self, maxLength: maxMessage)
        let exchange = try HQPairingExchange(role: .phone, code: code, privateKey: mine, phoneKey: myKey, macKey: reply.publicKey)
        for round in exchange.digits.indices {
            let nonce = HQSecurity.randomBytes(32)
            try await connection.send(.pairCommit, payload: exchange.commitment(round: round, nonce: nonce))
            let theirs = try await expect(.pairCommit, on: connection)
            try await connection.send(.pairReveal, payload: nonce)
            try exchange.verify(theirs, nonce: try await expect(.pairReveal, on: connection), round: round)
        }
        try await connection.send(.pairConfirm, payload: exchange.confirmation())
        return try exchange.open(try await expect(.pairKey, on: connection))
    }

    /// Mac side, after `pairStart` arrived. `codeUsed` runs once the other side starts testing the code.
    static func pairAsMac(
        on connection: HQConnection, start: HQPairStart, code: String, key: Data, codeUsed: () -> Void
    ) async throws {
        let mine = Curve25519.KeyAgreement.PrivateKey()
        let myKey = mine.publicKey.rawRepresentation
        let exchange = try HQPairingExchange(role: .mac, code: code, privateKey: mine, phoneKey: start.publicKey, macKey: myKey)
        try await connection.send(.pairReply, json: HQPairReply(publicKey: myKey))
        for round in exchange.digits.indices {
            let theirs = try await expect(.pairCommit, on: connection)
            if round == 0 { codeUsed() }
            let nonce = HQSecurity.randomBytes(32)
            try await connection.send(.pairCommit, payload: exchange.commitment(round: round, nonce: nonce))
            // Check their digit before opening ours, so a wrong guess learns nothing.
            try exchange.verify(theirs, nonce: try await expect(.pairReveal, on: connection), round: round)
            try await connection.send(.pairReveal, payload: nonce)
        }
        try exchange.checkConfirmation(try await expect(.pairConfirm, on: connection))
        try await connection.send(.pairKey, payload: try exchange.seal(key))
    }
}

/// Owns the pairing code: single use, one exchange at a time, and a pause after repeated failures.
/// Also limits connections that have not proved anything yet.
actor HQPairingDesk {
    enum Ticket: Equatable, Sendable {
        case ready(code: String)
        case busy
        case lockedOut(seconds: Int)
    }

    private(set) var code = HQSecurity.newCode()
    private let maxWrongCodes: Int
    private let lockout: Duration
    private var wrongInARow = 0
    private var lockedUntil: ContinuousClock.Instant?
    private var inUse = false
    private var unpaired = 0

    init(maxWrongCodes: Int = HQ.maxWrongCodes, lockout: Duration = HQ.lockout) {
        self.maxWrongCodes = max(1, maxWrongCodes)
        self.lockout = lockout
    }

    func begin(now: ContinuousClock.Instant = .now) -> Ticket {
        if let until = lockedUntil {
            if now < until { return .lockedOut(seconds: Int((until - now).components.seconds) + 1) }
            lockedUntil = nil
            wrongInARow = 0
        }
        guard !inUse else { return .busy }
        inUse = true
        return .ready(code: code)
    }

    /// Ends an exchange. A code that was tried is never used again, right or wrong.
    func finish(codeUsed: Bool, success: Bool, now: ContinuousClock.Instant = .now) {
        inUse = false
        guard codeUsed else { return }
        code = HQSecurity.newCode()
        if success {
            wrongInARow = 0
        } else {
            wrongInARow += 1
            if wrongInARow >= maxWrongCodes { lockedUntil = now + lockout }
        }
    }

    /// The person at the Mac asked for a new code; that also ends a pause.
    func reset() {
        code = HQSecurity.newCode()
        wrongInARow = 0
        lockedUntil = nil
    }

    func beginUnpaired() -> Bool {
        guard unpaired < HQ.maxUnpairedConnections else { return false }
        unpaired += 1
        return true
    }

    func endUnpaired() {
        unpaired = max(0, unpaired - 1)
    }
}
