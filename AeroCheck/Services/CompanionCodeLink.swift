import CryptoKit
import Foundation
import Network
import Security
import dnssd

// A passenger's link, joined by scanning one QR code: no Apple pairing, iOS 17. The Network framework's own peer-to-peer
// Wi-Fi, so it needs no network, with TLS keyed by the code: a device that hasn't seen the code can neither connect nor read
// what goes by. It carries the same messages as the Wi-Fi Aware link, into the same session. The pilot's own second screen
// keeps Apple's pairing. (6.12.0; tried on two devices on 25 Dec 2026, CLAUDE/tools/linktrial)

// MARK: - The code

/// What the QR code says: the name the pilot's device goes under, and the key.
struct CompanionCode: Codable, Equatable, Sendable {
    let name: String
    let key: Data

    static let service = "_aerocheck-fly._tcp"
    private static let keyLength = 32

    init(name: String, key: Data) { (self.name, self.key) = (name, key) }

    static func fresh() -> CompanionCode {
        let name = SymmetricKey(size: .init(bitCount: 64)).withUnsafeBytes { Data($0) }
        return CompanionCode(name: name.map { String(format: "%02x", $0) }.joined(),
                             key: SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) })
    }

    /// A page of the website, which iOS opens in the app where there is one. The code itself comes after the `#`: a browser
    /// keeps that part to itself, so the website never sees it.
    var url: URL { URL(string: "https://aerocheck.app/passenger#\(name).\(Self.text(of: key))")! }

    /// From the QR code, or from the website's page (`aerocheck://passenger#…`). Nil for anything else.
    init?(url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), let fragment = parts.fragment else { return nil }
        switch parts.scheme?.lowercased() {
        case "https":
            guard parts.host?.lowercased() == "aerocheck.app",
                  parts.path.split(separator: "/").last == "passenger" else { return nil }
        case "aerocheck":
            guard parts.host == "passenger" else { return nil }
        default:
            return nil
        }
        let halves = fragment.split(separator: ".", omittingEmptySubsequences: false)
        guard halves.count == 2, halves[0].count == 16, halves[0].allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let key = Self.data(of: String(halves[1])), key.count == Self.keyLength else { return nil }
        self.init(name: String(halves[0]), key: key)
    }

    /// Base64 as addresses take it, which keeps the QR code small.
    private static func text(of data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func data(of text: String) -> Data? {
        let plain = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: plain + String(repeating: "=", count: (4 - plain.count % 4) % 4))
    }

    /// TLS 1.2 with the code's key, over TCP. (The Network framework takes a key of our own up to TLS 1.2.)
    var parameters: NWParameters {
        let tls = NWProtocolTLS.Options()
        let secret = HMAC<SHA256>.authenticationCode(for: Data("AeroCheck passenger 1".utf8), using: SymmetricKey(data: key))
            .withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data(name.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(tls.securityProtocolOptions, secret as __DispatchData, identity as __DispatchData)
        if let suite = tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256)) {
            sec_protocol_options_append_tls_ciphersuite(tls.securityProtocolOptions, suite)
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = true
        return parameters
    }

    /// The pilot's device, as this side's lists know it.
    var leaderID: UInt64 { Self.number(SHA256.hash(data: Data("leader".utf8) + key)) }

    /// A passenger's number from what their device says of itself. Hashed with the code, so that no device can claim the number
    /// of another one: a paired one's, or a passenger's of another flight.
    func followerID(of claim: Data) -> UInt64 {
        Self.number(HMAC<SHA256>.authenticationCode(for: Data("follower".utf8) + claim, using: SymmetricKey(data: key)))
    }

    private static func number(_ digest: some Sequence<UInt8>) -> UInt64 { digest.prefix(8).reduce(0) { $0 << 8 | UInt64($1) } }
}

// MARK: - A connection

/// One connection made with the code: `CompanionMessage`s, each after its length. Its first frame, from the passenger's side,
/// says which device it is (`CompanionCodeGreeting`).
final class CompanionCodeWire: @unchecked Sendable {   // its state is the queue's
    enum Failure: Error, Equatable {
        /// No answer in time. A try that hangs never says so by itself (the trial's third run).
        case tooSlow
        /// The pilot or the passenger hasn't allowed the local network, or not yet.
        case localNetworkDenied
        case closed
        case notAFrame
    }

    /// A checklist and a route are some kilobytes.
    static let largestFrame = 512 * 1_024

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.fetzu.aerocheck.companion-code")

    init(_ connection: NWConnection) { self.connection = connection }

    /// Returns once connected and the key proven on both sides.
    func open(within limit: TimeInterval) async throws {
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    queue.async { [self] in
                        var waiting: CheckedContinuation<Void, any Error>? = continuation
                        let end = { (result: Result<Void, any Error>) in
                            waiting?.resume(with: result)
                            waiting = nil
                        }
                        connection.stateUpdateHandler = { state in
                            switch state {
                            case .ready: end(.success(()))
                            case .waiting(let error), .failed(let error): end(.failure(Self.failure(for: error)))
                            case .cancelled: end(.failure(Failure.closed))
                            default: break
                            }
                        }
                        connection.start(queue: queue)
                        queue.asyncAfter(deadline: .now() + limit) { end(.failure(Failure.tooSlow)) }
                    }
                }
            } onCancel: { close() }
        } catch {
            close()
            throw error
        }
    }

    func close() { connection.cancel() }

    static func failure(for error: NWError) -> any Error {
        if case .dns(let code) = error, code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) { return Failure.localNetworkDenied }
        return error
    }

    func send(_ message: CompanionMessage) async throws { try await send(JSONEncoder().encode(message)) }

    /// The next message; nil when the other side closed. One this build can't read is an `unknown`, as on the other link.
    func receive() async throws -> CompanionMessage? {
        guard let body = try await receiveFrame() else { return nil }
        return try JSONDecoder().decode(CompanionMessage.self, from: body)
    }

    func send(_ body: Data) async throws {
        var frame = Data()
        withUnsafeBytes(of: UInt32(body.count).bigEndian) { frame.append(contentsOf: $0) }
        frame.append(body)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: frame, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    func receiveFrame() async throws -> Data? {
        guard let head = try await read(4) else { return nil }
        let length = Int(head.reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        guard (1...Self.largestFrame).contains(length) else { throw Failure.notAFrame }
        return try await read(length)
    }

    private func read(_ count: Int) async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, isComplete, error in
                if let data, data.count == count {
                    continuation.resume(returning: data)
                } else if isComplete || data != nil {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(throwing: error ?? Failure.closed)
                }
            }
        }
    }
}

/// The passenger's first frame: a number of its own, made for this code alone, and what kind of device it is.
struct CompanionCodeGreeting: Codable, Equatable {
    let id: Data
    var device: String?

    static let idLength = 16

    static func freshID() -> Data { SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) } }

    var isValid: Bool { id.count == Self.idLength }
}

// MARK: - The pilot's side

/// Answers the devices that have the code, for as long as it runs.
@MainActor
final class CompanionCodeListener {
    let code: CompanionCode
    /// A device that has the key, and has said who it is.
    var onConnection: ((CompanionCodeWire, CompanionCodeGreeting) -> Void)?
    var onEvent: ((String) -> Void)?
    /// The local network isn't allowed on this device (yet).
    var onDenied: ((Bool) -> Void)?

    private var listener: NWListener?
    private var isRunning = false
    /// How long a connection has to prove the key and greet.
    private static let greetingLimit: TimeInterval = 5

    init(code: CompanionCode) { self.code = code }

    /// The port it answers on, once it does (for the tests, which have no Bonjour to go by).
    var port: NWEndpoint.Port? { listener?.port }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        listen()
    }

    func stop() {
        isRunning = false
        drop()
    }

    private func drop() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
    }

    private func listen() {
        do {
            let listener = try NWListener(using: code.parameters)
            listener.service = NWListener.Service(name: code.name, type: CompanionCode.service)
            listener.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated {
                    switch state {
                    case .ready:
                        self?.onDenied?(false)
                        self?.onEvent?("the code answers")
                    // One left waiting doesn't always come back when the local network is allowed: a new one each time.
                    case .waiting(let error), .failed(let error): self?.again(after: CompanionCodeWire.failure(for: error))
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in MainActor.assumeIsolated { self?.greet(connection) } }
            listener.start(queue: .main)
            self.listener = listener
        } catch {
            again(after: error)
        }
    }

    private func again(after error: any Error) {
        let isDenied = error as? CompanionCodeWire.Failure == .localNetworkDenied
        onDenied?(isDenied)
        onEvent?(isDenied ? "the local network isn't allowed" : "the code doesn't answer (\(CompanionConnectivityManager.errorCode(error)))")
        drop()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, self.isRunning, self.listener == nil else { return }
            self.listen()
        }
    }

    private func greet(_ connection: NWConnection) {
        let wire = CompanionCodeWire(connection)
        Task { @MainActor [weak self] in
            let late = Task {
                try await Task.sleep(for: .seconds(Self.greetingLimit))
                wire.close()
            }
            defer { late.cancel() }
            do {
                try await wire.open(within: Self.greetingLimit)
                guard let frame = try await wire.receiveFrame(),
                      let greeting = try? JSONDecoder().decode(CompanionCodeGreeting.self, from: frame), greeting.isValid,
                      let self, self.isRunning else { return wire.close() }
                self.onConnection?(wire, greeting)
            } catch {
                self?.onEvent?("a device didn't get through")
                wire.close()
            }
        }
    }
}

// MARK: - The passenger's side

/// Looks for the pilot's device until it has a connection to it: searches first, always (its name alone found nothing without
/// a network, the trial's second run), then short tries, as one that hangs is worth less than the next.
@MainActor
final class CompanionCodeSeeker {
    let code: CompanionCode
    let greeting: CompanionCodeGreeting
    var onConnection: ((CompanionCodeWire) -> Void)?
    var onEvent: ((String) -> Void)?
    var onDenied: ((Bool) -> Void)?

    private var browser: NWBrowser?
    private var trying: Task<Void, Never>?
    private var isRunning = false
    private static let tryLimit: TimeInterval = 3

    init(code: CompanionCode, greeting: CompanionCodeGreeting) { (self.code, self.greeting) = (code, greeting) }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        browse()
    }

    func stop() {
        isRunning = false
        trying?.cancel()
        trying = nil
        drop()
    }

    private func drop() {
        browser?.stateUpdateHandler = nil
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil
    }

    private func browse() {
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: CompanionCode.service, domain: nil), using: parameters)
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .ready: self?.onDenied?(false)
                case .waiting(let error), .failed(let error): self?.again(after: CompanionCodeWire.failure(for: error))
                default: break
                }
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let ours = results.first {
                    if case .service(let name, _, _, _) = $0.endpoint { return name == self.code.name }
                    return false
                }
                self.trying?.cancel()
                self.trying = nil
                if let ours { self.connect(to: ours.endpoint) }
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    private func again(after error: any Error) {
        let isDenied = error as? CompanionCodeWire.Failure == .localNetworkDenied
        onDenied?(isDenied)
        onEvent?(isDenied ? "the local network isn't allowed" : "the search stopped (\(CompanionConnectivityManager.errorCode(error)))")
        drop()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, self.isRunning, self.browser == nil else { return }
            self.browse()
        }
    }

    /// Internal for the tests, which connect to a port of their own.
    func connect(to endpoint: NWEndpoint) {
        trying = Task { @MainActor [weak self] in
            var tries = 0
            while !Task.isCancelled, let self {
                tries += 1
                let wire = CompanionCodeWire(NWConnection(to: endpoint, using: self.code.parameters))
                do {
                    try await wire.open(within: Self.tryLimit)
                    try await wire.send(JSONEncoder().encode(self.greeting))
                    guard !Task.isCancelled else { return wire.close() }
                    self.onEvent?("connected at try \(tries)")
                    let found = self.onConnection
                    self.stop()
                    found?(wire)
                    return
                } catch {
                    wire.close()
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
        }
    }
}

// MARK: - How long a code is good for

/// The pilot's side of a code: whose flight it is, and who came in with it. It lets a NEW device in only while it is on
/// screen (`CompanionCodeDoor`); one that is in comes back at any time. Kept over a relaunch in flight.
struct CompanionFlightCode: Codable, Equatable {
    let code: CompanionCode
    /// Nil until a flight starts: shown before START, it is the next flight's, as the pilot's answers are.
    var flightID: UUID?
    /// The devices that came in with it, by the number they have here, and what kind each is.
    var admitted: [UInt64: String] = [:]
    /// Set once its flight is over: the guests hear how it ended meanwhile.
    var endsAt: Date?

    /// Keep in step with the flight in progress. False once the code is over.
    mutating func follow(flightID current: UUID?, now: Date) -> Bool {
        if let endsAt, now >= endsAt { return false }
        guard let current else {
            if flightID != nil, endsAt == nil { endsAt = now.addingTimeInterval(CompanionLeaderSession.farewellTime) }
            return true
        }
        if flightID == nil { flightID = current }
        return flightID == current
    }
}

/// Whether a device not seen before may come in: while the code is on screen, and a moment after, as the scan may have been
/// the last thing before the page was closed. So a picture of the code is worth nothing later, and a device sent away stays
/// away under any number.
struct CompanionCodeDoor: Equatable {
    static let grace: TimeInterval = 20
    private var openUntil: Date?

    mutating func open() { openUntil = .distantFuture }
    mutating func close(now: Date) { if openUntil != nil { openUntil = now.addingTimeInterval(Self.grace) } }
    func admits(at now: Date) -> Bool { openUntil.map { now < $0 } ?? false }
}

/// The passenger's side: the code scanned, and this device's number for it.
struct CompanionJoinedCode: Codable, Equatable {
    let code: CompanionCode
    let id: Data
    let joinedAt: Date

    /// No flight is longer, and the pilot's side has forgotten the code long before.
    static let longest: TimeInterval = 24 * 3600
    /// How long this device looks, with the app in use, before it gives the code up.
    static let seekingLimit: TimeInterval = 600
}
