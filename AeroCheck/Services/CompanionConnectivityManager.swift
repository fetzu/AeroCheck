import Foundation
import Network
import WiFiAware
import CoreLocation
import UIKit
import os

// MARK: - Wi-Fi Aware Service Extensions

/// The Wi-Fi Aware service name shared by the publisher (iPad master) and subscriber (iPhone viewer).
///
/// The transport label MUST be `._udp`. Apple's WiFiAware framework validates this name against
/// RFC6335/RFC6763 while parsing the `WiFiAwareServices` Info.plist key, and TRAPS with an
/// uncatchable assertion on a `._tcp` name — which crashed the app 100% of the time on flight start
/// whenever companion mode was enabled (the master's `startListening()` touches
/// `WAPublishableService.allServices`, forcing that parse). Keep this in exact sync with the
/// `WiFiAwareServices` key in Info.plist. (See CompanionServiceContractTests.)
let companionWiFiAwareServiceName = "_aerocheck._udp"

@available(iOS 26.0, *)
extension WAPublishableService {
    static var aerocheck: WAPublishableService {
        guard let service = allServices[companionWiFiAwareServiceName] else {
            preconditionFailure("Info.plist WiFiAwareServices is missing publishable '\(companionWiFiAwareServiceName)'")
        }
        return service
    }
}

@available(iOS 26.0, *)
extension WASubscribableService {
    static var aerocheck: WASubscribableService {
        guard let service = allServices[companionWiFiAwareServiceName] else {
            preconditionFailure("Info.plist WiFiAwareServices is missing subscribable '\(companionWiFiAwareServiceName)'")
        }
        return service
    }
}

/// Version-agnostic snapshot of a paired companion device.
///
/// The underlying `WAPairedDevice` type is only available on iOS 26+. To keep
/// `CompanionConnectivityManager` instantiable on the iOS 17.0 deployment floor
/// (it is injected as an `@EnvironmentObject` consumed by views that run on
/// iOS 17–25), we never store `WAPairedDevice` directly — we map it into this
/// plain struct inside an `if #available(iOS 26.0, *)` block. (ARCH-09)
struct CompanionPairedDevice: Identifiable, Equatable {
    var id: String { (name ?? "") + (pairingName ?? "") }
    let name: String?
    let pairingName: String?
    /// The system's `WAPairedDevice.ID`s behind this row. Usually one; a flaky or retried pairing
    /// can leave several records for the same device, which the list shows once, so forgetting it
    /// has to forget them all. (S9-09)
    var deviceIDs: [UInt64] = []

    var displayName: String? { name ?? pairingName }
}

/// Who is at the other end of a companion connection, as Wi-Fi Aware names it: the system's
/// `WAPairedDevice.ID`, kept as a plain number so the manager stays usable below iOS 26 (ARCH-09).
///
/// The master used to call whoever connected `pairedDevices.first`, the first entry of an unordered
/// list, so on an iPad paired to several phones the authorisation prompt could name one phone while
/// another was asking. The identity now comes from the connection itself. (S9-28)
struct CompanionPeerIdentity: Equatable, Sendable {
    let deviceID: UInt64
    let name: String?
    /// It came in with the flight's QR code, not by a pairing (`CompanionCodeLink`).
    var isByCode = false
}

@available(iOS 26.0, *)
extension CompanionPeerIdentity {
    init(_ device: WAPairedDevice) {
        self.init(deviceID: device.id, name: device.name ?? device.pairingInfo?.pairingName)
    }
}

/// The device this one follows, and what it says this one may do. Nil when nothing is connected. (6.12.0)
struct CompanionLeaderLink: Equatable {
    /// The connection's `connectionGeneration`.
    let generation: Int
    let identity: CompanionPeerIdentity
    /// From its flight data; nil until the first one.
    var status: CompanionFollowedLink?
}

/// The other device turned this one away: not this flight, or three follow already. Its own screen says which, since
/// the link is over the moment it is said. (6.12.0)
struct CompanionTurnedAway: Equatable {
    let deviceID: UInt64
    let name: String?
    /// `refused` or `full`.
    let access: CompanionLinkStatus.Access
    /// "Try again" was tapped, and nothing heard yet.
    var isAsking = false
}

/// The question put to the pilot about a device that asks to follow, bound to that device (or to its
/// connection, when Wi-Fi Aware won't say which it is), so an answer can't reach another one. (S9-28; 6.12.0)
struct CompanionAuthorizationRequest: Identifiable, Equatable {
    let key: CompanionFollowerKey
    /// The device's name as Wi-Fi Aware gives it; nil and the sheet says "a paired device".
    let deviceName: String?
    /// It can be a guest for this flight: not with a version before 6.12.0.
    let canBeGuest: Bool
    /// It can be recognised when it comes back. One that can't may look, for this connection only.
    let canRemember: Bool
    let isByCode: Bool

    var id: CompanionFollowerKey { key }

    init(_ follower: CompanionFollower) {
        key = follower.key
        deviceName = follower.name
        canBeGuest = follower.canBeGuest
        canRemember = follower.canBeTrusted
        isByCode = follower.isByCode
    }
}

/// A device the pilot answered about for this flight that isn't connected now: a guest that dropped, or one
/// kept out. The list shows it, so an End tapped by mistake can be taken back. (6.12.0)
struct CompanionAwayDevice: Identifiable, Equatable {
    let deviceID: UInt64
    let name: String?
    /// `look`, `work` or `refused`.
    let access: CompanionLinkStatus.Access
    let keep: Bool

    var id: UInt64 { deviceID }
    var key: CompanionFollowerKey { .device(deviceID) }
}

/// The pilot's own devices, which follow every flight without being asked about (Always Allow). Kept in this
/// device's defaults, never synced: a phone allowed on the pilot's own iPad is not allowed on the club's.
/// Forget and "Ask Each Flight" in Settings take a device off. Stored by `WAPairedDevice.ID`, as strings, like
/// `CompanionForgottenDevices`. (6.1.0)
struct CompanionAlwaysAllowedDevices {
    static let defaultsKey = "companionAlwaysAllowedDeviceIDs"

    private let defaults: UserDefaults
    private(set) var ids: Set<UInt64>

    init(defaults: UserDefaults) {
        self.defaults = defaults
        ids = Set((defaults.stringArray(forKey: Self.defaultsKey) ?? []).compactMap { UInt64($0) })
    }

    func contains(_ id: UInt64) -> Bool { ids.contains(id) }

    mutating func allow(_ id: UInt64) {
        ids.insert(id)
        save()
    }

    mutating func remove(_ removedIDs: [UInt64]) {
        guard !ids.isDisjoint(with: removedIDs) else { return }
        ids.subtract(removedIDs)
        save()
    }

    private func save() {
        defaults.set(ids.sorted().map(String.init), forKey: Self.defaultsKey)
    }
}

/// When the pairing screen has done its job. (6.1.0)
enum CompanionPairingCompletion {
    /// A pairing finished: a system pairing record is there that was not when the screen opened.
    ///
    /// Not "one more row", which is what closed the screen before: pairing again a device already
    /// listed adds a record the list folds into that device's row (or replaces the old record), so the
    /// count did not move and the screen stayed up over a pairing that had worked. Not "any change"
    /// either: an old record removed while the screen is up must not close it before the new one lands,
    /// which on iOS 27 can cancel the pairing in progress.
    static func isComplete(baseline: Set<UInt64>, current: Set<UInt64>) -> Bool {
        !current.subtracting(baseline).isEmpty
    }
}

/// "Let a passenger follow", from the tap until the passenger's device is paired: the pilot's yes, given before the
/// device has an identity to give it to. (6.12.0)
struct CompanionPassengerInvitation: Equatable {
    /// The system pairing records there were at the tap: a new one is the passenger's.
    let baseline: Set<UInt64>
    let mayKeep: Bool
    /// Companion mode and the side before the tap, for when nobody is paired in the end.
    var modeBefore = false
    var followsBefore: Bool?
    /// Set as the pairing screen goes: the record can land a moment after it.
    var closesAt: Date?

    static let grace: TimeInterval = 20

    /// The records to let in: none once it closed, or while there is nothing new.
    func invited(among current: Set<UInt64>, now: Date) -> Set<UInt64> {
        if let closesAt, now >= closesAt { return [] }
        return current.subtracting(baseline)
    }
}

/// The paired devices the pilot told AéroCheck to forget. (S9-09)
///
/// Wi-Fi Aware has no API to remove a system pairing (`WAPairedDevice` only lists them), so this is
/// the app's own list: a device on it is refused when it connects to the iPad and skipped when the
/// iPhone looks for one. "Allow Again" takes it off. Stored by `WAPairedDevice.ID`, as strings
/// because a `UInt64` above `Int64.max` does not survive a round trip through `UserDefaults`.
struct CompanionForgottenDevices {
    static let defaultsKey = "companionForgottenDeviceIDs"

    private let defaults: UserDefaults
    private(set) var ids: Set<UInt64>

    init(defaults: UserDefaults) {
        self.defaults = defaults
        ids = Set((defaults.stringArray(forKey: Self.defaultsKey) ?? []).compactMap { UInt64($0) })
    }

    func contains(_ id: UInt64) -> Bool { ids.contains(id) }

    mutating func forget(_ newIDs: [UInt64]) {
        ids.formUnion(newIDs)
        save()
    }

    mutating func allow(_ allowedIDs: [UInt64]) {
        ids.subtract(allowedIDs)
        save()
    }

    private func save() {
        defaults.set(ids.sorted().map(String.init), forKey: Self.defaultsKey)
    }
}

/// Whether a task ended, set from another task (`CompanionConnectivityManager.waitForEnd`).
actor CompanionTaskEnd {
    private(set) var value = false
    func mark() { value = true }
}

/// A send that did not go within `CompanionTiming.sendLimit` (`CompanionConnectivityManager.send`).
struct CompanionSendTimeout: Error {}

/// What a connection carries: `CompanionMessage`s both ways, as JSON over UDP.
@available(iOS 26.0, *)
typealias CompanionWire = Coder<CompanionMessage, CompanionMessage, NetworkJSONCoder>

/// A connection's state as the link reads it, apart from the Network types (iOS 26), so the rules that
/// follow it can be tested on any simulator. The error is fixed text: its domain and code. (6.2.0)
enum CompanionConnectionStatus: Equatable {
    case preparing
    case ready
    /// No path to the peer for now: the Wi-Fi Aware datapath is gone.
    case waiting(String)
    case failed(String)
    case cancelled
}

/// Manages companion device connectivity using Wi-Fi Aware (iOS 26+)
/// iPad acts as Master (publisher/listener), iPhone acts as Viewer (subscriber/browser)
///
/// Pairing is a one-time operation handled by DeviceDiscoveryUI views
/// (DevicePairingView on iPad, DevicePicker on iPhone).
/// After pairing, devices reconnect automatically whenever in proximity.
@MainActor
class CompanionConnectivityManager: NSObject, ObservableObject {
    static let shared = CompanionConnectivityManager()

    // MARK: - Published State

    @Published var connectionState: CompanionConnectionState = .disconnected {
        // The other device gone after the landing: the flight was flown, whoever ended it.
        didSet { if connectionState == .disconnected, currentRole == .viewer { closePassengerRecord() } }
    }
    @Published var currentRole: CompanionRole = .none
    @Published var connectedDeviceName: String?
    @Published var lastReceivedData: CompanionFlightData? {
        didSet { lastReceivedDataAt = lastReceivedData == nil ? nil : Date() }
    }
    @Published var lastFlightPlanSnapshot: CompanionFlightPlanSnapshot?
    /// A guest's flight as heard so far, in memory only: the line on its map and the closing screen's figures. Here and
    /// not in the view: the view goes when the link does. (6.12.0)
    private(set) var passengerRecord = PassengerRecord()
    /// The record is a guest's who looks: one who works has the pilot's pages.
    private var passengerLooks = false
    /// Leader: the flight just ended, in figures.
    private var lastReview: (flight: UUID, modifiedAt: Date, review: CompanionFlightReview)?
    /// The flight whose closing screen was closed last.
    private var closedFlight: UUID?
    /// The flight just flown, shown to a passenger until it is closed.
    @Published private(set) var passengerClosing: PassengerRecord?
    /// The master's current checklist (phase + items + highlight), mirrored to the viewer so the iPhone
    /// can show and drive the same checklist. (companion v2)
    @Published var lastReceivedChecklist: CompanionChecklistSnapshot?
    /// The peer's most recent GPS fix (master side), used when this device has no own fix. (shared-GPS)
    @Published var receivedPeerGPS: CompanionPeerGPS?
    /// Which GPS the flight owner (master) is currently using — own, a borrowed peer fix, or none. (shared-GPS)
    @Published private(set) var effectiveGPSSource: CompanionGPSSource = .own
    /// Master: what lent the borrowed position, for the GPS label.
    private(set) var borrowedFromAnIPad = false
    /// True on the viewer while it is actively streaming its fix up to a GPS-less master. (shared-GPS)
    @Published private(set) var isProvidingGPS = false

    /// The source-election policy (own fix preferred, peer as fallback). (shared-GPS)
    private let gpsElection = GPSSourceElection()
    /// Local (this-device) wall-clock time the most recent peer fix arrived. Peer freshness is judged
    /// by THIS, not the fix's embedded timestamp, which carries the peer's clock and would be unsafe to
    /// compare across devices. The viewer already validated the fix's own-clock age before sending. (shared-GPS)
    private var lastPeerGPSReceivedAt: Date?
    @Published var pairedDevices: [CompanionPairedDevice] = [] {
        didSet { letTheInvitedPassengerIn() }
    }
    private(set) var passengerInvitation: CompanionPassengerInvitation?
    @Published var isWiFiAwareSupported: Bool = false

    /// Leader: this flight's code, from the first time it is shown. (6.12.0)
    @Published private(set) var flightCode: CompanionFlightCode?
    private(set) var codeDoor = CompanionCodeDoor()
    private var codeMayKeep = false
    private var codeListener: CompanionCodeListener?
    private var codeEnding: Task<Void, Never>?
    /// Follower: the code this device scanned, until it leaves, is sent away, or finds nobody.
    @Published private(set) var joinedCode: CompanionJoinedCode?
    private var codeSeeker: CompanionCodeSeeker?
    private var codeSeekingSince = Date()
    /// iOS asks once on each device; without it neither side of the code gets anywhere.
    @Published private(set) var localNetworkDenied = false
    /// Where both sides keep their code over a relaunch.
    private let codeStore: UserDefaults

    /// Rolling, newest-first log of companion lifecycle events (advertise/browse/connect/disconnect/
    /// errors), surfaced in the dev-only diagnostics panel so a failed pairing/connection can be
    /// inspected on-device without a debugger. Capped to the most recent entries. (v4.1 diagnostics)
    @Published private(set) var diagnostics: [String] = []
    private static let diagnosticsCap = 50

    /// The Wi-Fi Aware service name both roles advertise/browse — surfaced in diagnostics so a service
    /// mismatch (e.g. an old build on one device) is visible. (v4.1 diagnostics)
    var serviceName: String { companionWiFiAwareServiceName }

    // MARK: - Private Properties

    /// Viewer: the connection to the iPad, its messages going out one at a time. The iPad's own are its
    /// followers', one each, in `session`.
    private var viewerOutbox: CompanionOutbox?
    private var updateTimer: Timer?
    /// Master: how many times the stream ticked (the 1 Hz timer, and the tick on connect), for the tests.
    private(set) var streamTicks = 0

    /// Connection-health watchdog (v4.1): without it, a peer that quit/backgrounded leaves the other side
    /// showing "Connected" for minutes (the TCP/Wi-Fi Aware drop is slow to surface). Either side treats
    /// a silence from the peer as a drop (`CompanionTiming.linkSilenceLimit`), and sends that keep failing.
    private var connectionHealthTimer: Timer?
    private var lastReceivedAt: Date?
    /// Viewer: when the last flight data arrived, on THIS phone's clock, set with `lastReceivedData`
    /// (which publishes the change). The "data stale" banner reads it (`flightDataIsStale`), never the
    /// iPad's `timestamp`: a few seconds between the two clocks made the banner come and go on a link
    /// that was fine. Peer GPS was already judged this way (`lastPeerGPSReceivedAt`). (6.2.0)
    private(set) var lastReceivedDataAt: Date?

    /// Whether the viewer's flight data is stale: none arrived for `CompanionTiming.streamStaleAfter` by
    /// this phone's clock. None at all is stale too.
    nonisolated static func flightDataIsStale(receivedAt: Date?, now: Date) -> Bool {
        guard let receivedAt else { return true }
        return now.timeIntervalSince(receivedAt) > CompanionTiming.streamStaleAfter
    }
    /// Viewer: whether the current connection has heard from the iPad yet (`firstFrameLimit`).
    private var viewerHeardFromIPad = false
    /// Viewer: when the live link dropped, while the Companion screen stays up and the phone looks for
    /// the iPad again (`CompanionTiming.grace`). Nil otherwise. (6.1.0)
    private var viewerLinkLostAt: Date?
    /// Viewer: a flight ran on the other device when the link dropped: its screen is not given up for a lost radio.
    private var viewerLostAFlight = false
    /// The app went to the background since it was last active (`appBecameActive`).
    private var wasInBackground = false


    /// Master: listener failures in a row, for the retry's back-off. Reset by an accepted connection.
    private var listenerFailures = 0
    /// How many times a listener (master) or a browse (viewer) was started: the diagnostics' count,
    /// and what the tests read, since a test manager starts nothing real.
    private(set) var listenerStarts = 0
    private(set) var browseStarts = 0
    /// Viewer: attempts in a row that never heard from the iPad (a browse that failed or found nothing in
    /// time, a connection the iPad never answered), for the retry's back-off (`viewerRetryDelay`). Back
    /// to none on the iPad's first frame. A connection the iPad never answered used to be tried again
    /// every 7 s, the Companion screen showing "connected" for five of them. (6.2.0)
    private(set) var viewerFailedAttempts = 0
    /// Viewer: the retry waiting to look for the iPad again, and the watchdog of the browse running.
    /// One of each at a time: a new one replaces the last. (6.2.0)
    private var viewerRetryTask: Task<Void, Never>?
    private var browseWatchdogTask: Task<Void, Never>?
    /// Master: bumped by every start and stop of the listener, so a start still waiting for the
    /// previous listener to let go (`startListening`) does nothing once something newer happened.
    private var listenerToken = 0

    /// Monotonic token identifying the current connection attempt. Each new connect/accept bumps it
    /// and captures the value; a stale connection's teardown (its receive loop ending *after* a
    /// newer connection has already taken over) carries an older token and is ignored — so it can't
    /// clobber the live connection's state or schedule a duplicate reconnect. (PR-15)
    private(set) var connectionGeneration: Int = 0

    // Task management
    private var listenerTask: Task<Void, any Error>?
    private var browserTask: Task<Void, any Error>?
    private var pairedDevicesTask: Task<Void, any Error>?

    // References for data creation (set during startUpdates)
    private weak var appState: AppState?

    /// Master: the devices that follow this one, one record each, and what each may see and do. Only the
    /// pilot lets a device in: the listener takes any paired device, and in this app's market that is every
    /// phone ever paired with a club's iPad. (SEC-C40, S9-09; 6.12.0)
    let session: CompanionLeaderSession

    /// Master: the followers, for the views. Published on change only.
    @Published private(set) var followers: [CompanionFollower] = []

    /// Master: the devices answered about for this flight and not connected, for the views.
    @Published private(set) var awayDevices: [CompanionAwayDevice] = []

    /// Master: how many ask to follow, for the mark on Menu.
    var askingCount: Int { followers.filter(\.isAsking).count }
    /// Master: how many follow, and how many can.
    var followingCount: Int { followers.filter(\.access.follows).count }
    var mostFollowers: Int { CompanionLeaderSession.mostFollowers }

    /// Master: numbers the connections taken. Its own count: `connectionGeneration` also cancels what is
    /// pending (a re-arm, a retry), which a device turned away must not do.
    private var followerConnections = 0

    /// Viewer: the iPad this device follows.
    @Published private(set) var leaderLink: CompanionLeaderLink?

    /// Viewer: the device followed, kept while its link is down and this one looks for it: `connectedDeviceName`
    /// goes with the connection.
    private(set) var followedDeviceName: String?

    /// Viewer: the device to follow said no, or that it is full, until the pilot closes the screen that says so.
    @Published private(set) var turnedAway: CompanionTurnedAway?
    /// Viewer: what was closed, by device: said again at the next try, it stays quiet. This phone looks each time
    /// its app comes to the front, and is for the rest of the flight the friend's own.
    private var closedTurnedAway: [UInt64: CompanionLinkStatus.Access] = [:]

    /// Master: the device waiting for the pilot's answer, for the prompt to show. (SEC-C40)
    @Published private(set) var pendingAuthorization: CompanionAuthorizationRequest?

    /// Master: the devices whose question the pilot closed without answering. They wait, in Menu › Companion
    /// and in Settings, and aren't asked about by themselves again before the next flight. (6.12.0)
    private var setAside: Set<CompanionFollowerKey> = []

    /// The devices the pilot forgot (S9-09): refused on the iPad, skipped by the iPhone.
    @Published private(set) var forgottenDevices: CompanionForgottenDevices

    /// The pilot's own devices, which follow without being asked about, kept on this one. (6.1.0)
    @Published private(set) var alwaysAllowedDevices: CompanionAlwaysAllowedDevices

    /// Which `configure` the flight watch belongs to: a watch left from an earlier one stops.
    private var flightWatchToken = 0
    /// Whether a flight of this device's own was running when last looked (`keepToThisDevicesFlight`).
    private var ownFlightRunning = false

    private weak var locationManager: LocationManager?
    private weak var flightPlanManager: FlightPlanManager?
    /// This iPad's airport store: a field the phone diverts to is taken from it when it knows the ident.
    /// (6.2.0)
    private weak var airportDataService: AirportDataService?
    /// The Cockpit's radio while a flight shows (`CockpitRadioFollower` sets it): its NOW and NEXT go to
    /// the phone with the flight data. Weak: it is the Cockpit's, and goes with it. (6.2.0)
    weak var cockpitRadio: CockpitRadio?

    /// False for a manager built by a test: it never touches Wi-Fi Aware, so a test cannot start a
    /// real listener or browser on the simulator.
    private let usesWiFiAware: Bool

    private override convenience init() {
        self.init(defaults: .standard, usesWiFiAware: true)
    }

    /// `usesWiFiAware: false` and a defaults suite of its own for tests; the app has `shared`.
    init(defaults: UserDefaults, usesWiFiAware: Bool) {
        forgottenDevices = CompanionForgottenDevices(defaults: defaults)
        alwaysAllowedDevices = CompanionAlwaysAllowedDevices(defaults: defaults)
        self.usesWiFiAware = usesWiFiAware
        codeStore = defaults
        var ceiling = CompanionLeaderSession.mostFollowers
        if usesWiFiAware, #available(iOS 26.0, *) { ceiling = WACapabilities.maximumConnectableDevices }
        session = CompanionLeaderSession(app: Self.appVersion, ceiling: ceiling)
        super.init()
        session.host = self
        restoreJoinedCode()
        guard usesWiFiAware else { return }
        // Wi-Fi Aware is an iOS 26+ capability. On the iOS 17.0 deployment floor
        // the manager is still instantiated (it is injected as an environment
        // object) but stays inert: no Wi-Fi Aware symbol is ever touched. (ARCH-09)
        if #available(iOS 26.0, *) {
            isWiFiAwareSupported = WACapabilities.supportedFeatures.contains(.wifiAware)
            diag("Wi-Fi Aware supported: \(isWiFiAwareSupported)")
            lifecycle("Up to \(session.ceiling) device(s) can follow, the system connects \(ceiling)")
            startMonitoringPairedDevices()
        } else {
            diag("Wi-Fi Aware unavailable (needs iOS/iPadOS 26)")
        }
    }

    /// This build's version, as the other device is told it.
    private static var appVersion: String? {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    }

    // MARK: - Diagnostics (v4.1)

    private static let diagTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    /// Log a pairing-phase event from the DeviceDiscoveryUI pairing views, which run as system UI
    /// outside this manager — so the diagnostics panel shows the pairing attempt, not just connection. (v4.1)
    ///
    /// Logged in the clear at `.notice`, which a device capture keeps (`.info` it drops), so a capture of
    /// a failed pairing shows the steps (6.1.0): callers pass fixed text only, never a device name.
    func logPairing(_ message: String) { lifecycle(message) }

    /// Record a companion lifecycle event for the dev diagnostics panel (newest first) and the log.
    /// `isPublic` only for a fixed state message with no device name in it (SA-20).
    private func diag(_ message: String, isPublic: Bool = false) {
        appendDiagnostic(message)
        if isPublic {
            AppLog.companion.publicLine(message)
        } else {
            AppLog.companion.debugLine(message)
        }
    }

    /// A link lifecycle event (up, down and why, a listener re-armed, a reconnect attempt): in the
    /// diagnostics panel with `detail`, and in the device log in the clear at a level a `log collect`
    /// archive keeps, without `detail`. So a USB capture taken after a field report shows why a link
    /// dropped. `event` is fixed text and numbers only; a device name goes in `detail`, which the
    /// device log keeps private. (6.1.0, SA-20)
    private func lifecycle(_ event: String, detail: String? = nil) {
        appendDiagnostic(detail.map { "\(event) (\($0))" } ?? event)
        AppLog.companion.publicNotice(event)
        if let detail { AppLog.companion.debugLine("\(event): \(detail)") }
    }

    private func appendDiagnostic(_ message: String) {
        let line = "\(Self.diagTimeFormatter.string(from: Date()))  \(message)"
        diagnostics.insert(line, at: 0)
        if diagnostics.count > Self.diagnosticsCap {
            diagnostics.removeLast(diagnostics.count - Self.diagnosticsCap)
        }
    }

    /// An error as fixed text for the public log: its domain and code, never its description, which
    /// can carry an endpoint or a device name.
    nonisolated static func errorCode(_ error: any Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code)"
    }

    // MARK: - Paired Device Monitoring

    /// Continuously monitor the list of paired devices
    @available(iOS 26.0, *)
    private func startMonitoringPairedDevices() {
        pairedDevicesTask = Task { [weak self] in
            do {
                for try await devices in WAPairedDevice.allDevices {
                    // De-dupe by identity: a flaky/retried pairing can leave several system records for the
                    // SAME device (e.g. "FlyPad" twice), which would show duplicates and warn in ForEach.
                    // The row keeps every record's id, so Forget covers them all (S9-09), and the list is
                    // sorted: the dictionary has no order, and a row that moves is a row mis-tapped.
                    var rows: [String: CompanionPairedDevice] = [:]
                    for dev in devices.values {
                        let fresh = CompanionPairedDevice(name: dev.name, pairingName: dev.pairingInfo?.pairingName)
                        var row = rows[fresh.id] ?? fresh
                        row.deviceIDs = (row.deviceIDs + [dev.id]).sorted()
                        rows[row.id] = row
                    }
                    let mapped = rows.values.sorted { ($0.displayName ?? "", $0.id) < ($1.displayName ?? "", $1.id) }
                    await MainActor.run {
                        guard let self else { return }
                        let ids = Set(mapped.flatMap(\.deviceIDs))
                        if ids != self.pairedDeviceIDs {
                            self.diag("Paired devices: \(mapped.count) (\(mapped.compactMap(\.name).joined(separator: ", ")))")
                            self.lifecycle("Paired devices: \(mapped.count), \(ids.count) system record(s)")
                        } else if self.isPairing {
                            // Whether pairing again a device already paired tells the app anything. (6.1.0)
                            self.lifecycle("Paired devices: an update during pairing, the same \(ids.count) record(s)")
                        }
                        self.pairedDevices = mapped
                        self.refreshAwayDevices()   // their names
                    }
                }
            } catch {
                await MainActor.run { self?.diag("Paired-devices monitor error — \(error.localizedDescription)") }
            }
        }
    }

    /// Every system pairing record behind the list, forgotten ones included: what the pairing screen
    /// watches to know a pairing finished (`CompanionPairingCompletion`).
    var pairedDeviceIDs: Set<UInt64> { Set(pairedDevices.flatMap(\.deviceIDs)) }

    /// Whether any device is paired for companion mode and not forgotten: one the app will connect to.
    var hasPairedDevices: Bool {
        pairedDevices.contains { !isForgotten($0) }
    }

    // MARK: - Forget device (S9-09)

    /// Whether the pilot forgot this device: every system record behind the row is on the list.
    func isForgotten(_ device: CompanionPairedDevice) -> Bool {
        !device.deviceIDs.isEmpty && device.deviceIDs.allSatisfy(forgottenDevices.contains)
    }

    /// Stop connecting to this device, on both roles, until the pilot allows it again. If it is
    /// connected right now, its link ends here, and only its own. (S9-09)
    func forget(_ device: CompanionPairedDevice) {
        forgottenDevices.forget(device.deviceIDs)
        // Allowed again later, it starts from nothing: asked about before it sees anything. (6.1.0)
        alwaysAllowedDevices.remove(device.deviceIDs)
        diag("Forgot \(device.displayName ?? "a device"): it can no longer connect")
        rebrowseIfLooking()
        session.forget(device.deviceIDs)
        if currentRole == .viewer, let leader = leaderLink?.identity.deviceID, device.deviceIDs.contains(leader) {
            disconnect()
        }
    }

    /// Take the device off the forgotten list; it connects again as any paired device does.
    func allowAgain(_ device: CompanionPairedDevice) {
        forgottenDevices.allow(device.deviceIDs)
        diag("Allowed \(device.displayName ?? "a device") again")
        rebrowseIfLooking()
        autoConnectIfReady()
    }

    // MARK: - Always Allow (6.1.0)

    /// Whether the pilot always allows this device on this iPad: any record behind the row.
    func isAlwaysAllowed(_ device: CompanionPairedDevice) -> Bool {
        device.deviceIDs.contains(where: alwaysAllowedDevices.contains)
    }

    /// "Ask Each Flight" in Settings: the device is no longer the pilot's own. Connected now, it goes back
    /// to waiting for an answer, and sees nothing until then.
    func stopAlwaysAllowing(_ device: CompanionPairedDevice) {
        alwaysAllowedDevices.remove(device.deviceIDs)
        diag("Stopped always allowing \(device.displayName ?? "a device")")
        session.noLongerOwn(device.deviceIDs)
    }

    /// Viewer: a browse already running took the forgotten list as it was when it started. Start it
    /// again so the change applies now, not after the next drop.
    private func rebrowseIfLooking() {
        guard currentRole == .viewer,
              connectionState == .connecting || connectionState == .reconnecting else { return }
        connectToPairedDevice()
    }

    /// Whether the iPad refuses a connecting peer: one the pilot forgot or, once any device is
    /// forgotten, one Wi-Fi Aware will not name, since it could be the forgotten one. Fails closed on
    /// purpose: a pilot who forgot a device and finds the companion refusing everything notices at
    /// once, which is better than a forget that silently does nothing. With nothing forgotten an
    /// unnamed peer connects, and like any peer it still has to be allowed to act. (S9-09)
    nonisolated static func refusesPeer(_ identity: CompanionPeerIdentity?, forgotten: Set<UInt64>) -> Bool {
        guard let identity else { return !forgotten.isEmpty }
        return forgotten.contains(identity.deviceID)
    }

    // MARK: - Master (iPad) Methods

    /// Start listening for incoming companion connections via Wi-Fi Aware
    func startListening() {
        // The pairing screen publishes the service itself (see `isPairing`). This also covers the
        // re-arm after a drop and the Companion screen's Start Listening button.
        guard !isPairing else {
            AppLog.companion.publicLine("Master: listener held, pairing in progress")
            return
        }
        guard !isResting else { return }
        let previous = listenerTask
        stopListening()

        currentRole = .master
        connectionState = .connecting
        listenerStarts += 1
        diag("Master: start listening (advertising '\(serviceName)')")

        // Up for the code alone: a paired device is another matter, and has its switch.
        if flightCode != nil, !listensToPairedDevices { return }

        // A test manager: "listening" with nothing to hear, the state the iPad is in while it waits.
        guard usesWiFiAware else { return }
        // Wi-Fi Aware listening requires iOS 26+. Below that, stay inert. (ARCH-09)
        guard #available(iOS 26.0, *) else {
            connectionState = .disconnected
            diag("Master: aborted — Wi-Fi Aware needs iOS 26")
            return
        }

        // A listener still running holds the service until its task has ended, and Wi-Fi Aware takes
        // one publisher per service. The re-arm after a drop cancelled the old listener and published
        // again in the same instant; toggling Companion mode on the iPad, which left a second or more
        // between the two, was what brought the phone back (6.1.0 device check, link-6: an awake iPad
        // after its idle drop, the phone "looking for the iPad" until the toggle). So a restart waits
        // for the old listener to end, up to 3 s, then a second more. (6.1.0)
        guard let previous else {
            makeListener()
            return
        }
        listenerToken += 1
        let token = listenerToken
        Task { @MainActor [weak self] in
            let ended = await Self.waitForEnd(of: previous, upTo: .seconds(3))
            try? await Task.sleep(for: .seconds(1))
            guard let self, self.listenerToken == token, self.currentRole == .master,
                  self.connectionState == .connecting, !self.isPairing else { return }
            self.lifecycle(ended ? "Master: the previous listener has ended, starting the next"
                                 : "Master: the previous listener did not end within 3 s, starting the next")
            self.makeListener()
        }
    }

    /// Wait until `task` has ended (true), or `limit` has passed (false). A cancelled listener's task
    /// ends once its run and its connections let go; nothing here depends on it ever doing so.
    nonisolated static func waitForEnd(of task: Task<Void, any Error>, upTo limit: Duration) async -> Bool {
        await waitFor(upTo: limit) { _ = await task.result }
    }

    /// Send `goodbye` on `send`, then close `connection` (cancel its task): once the goodbye went out
    /// (true), or once its send failed or `limit` passed (false). The connection is closed either way.
    /// (6.1.0)
    nonisolated static func sayGoodbye(_ goodbye: CompanionMessage,
                                       on send: @escaping @Sendable (CompanionMessage) async throws -> Void,
                                       thenClose connection: Task<Void, any Error>,
                                       upTo limit: Duration) async -> Bool {
        // Within the limit too, so a goodbye stuck on the radio does not hold the connection after it.
        let attempt = Task { try await Self.send(goodbye, on: send, within: limit) }
        let ended = await waitFor(upTo: limit) { _ = await attempt.result }
        connection.cancel()
        // Ended is not sent: a send given up at the limit ends too, on a timer of the same length as
        // the wait's, and the wait read that as a goodbye gone out about two times in three. (6.3.0)
        guard ended, case .success = await attempt.result else { return false }
        return true
    }

    /// `send(message)`, given up after `limit`: it throws `CompanionSendTimeout` then, and the send is
    /// cancelled. A send on a connection that never became ready can wait forever, and the outbox, which
    /// sends one message at a time, waited with it: nothing more went out, and the link stayed up as
    /// long as the peer's own frames came in, since a send that neither ends nor fails is no failure.
    /// (6.2.0)
    nonisolated static func send(_ message: CompanionMessage,
                                 on send: @escaping @Sendable (CompanionMessage) async throws -> Void,
                                 within limit: Duration) async throws {
        let attempt = Task { try await send(message) }
        let outcome = await withTaskCancellationHandler {
            await firstResult(within: limit) { await attempt.result }
        } onCancel: {
            attempt.cancel()
        }
        guard let outcome else {
            attempt.cancel()
            throw CompanionSendTimeout()
        }
        try outcome.get()
    }

    /// Run `work` and wait until it is done (true), or `limit` has passed (false): what is left of it
    /// then carries on alone. For waits that must not hang the caller on a send or a task that never
    /// ends.
    nonisolated static func waitFor(upTo limit: Duration, _ work: @escaping @Sendable () async -> Void) async -> Bool {
        let ended = CompanionTaskEnd()
        Task { await work(); await ended.mark() }
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            if await ended.value { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return await ended.value
    }

    /// The listener itself, made and run. (`startListening` decides when.)
    @available(iOS 26.0, *)
    private func makeListener() {
        do {
            let listener = try NetworkListener(
                // Accept connections from any already-paired device — the connection phase uses
                // .allPairedDevices (matches Apple's sample), not the pairing-only .userSpecifiedDevices.
                for: .wifiAware(.connecting(to: .aerocheck, from: .allPairedDevices)),
                using: .parameters {
                    // JSON messages over UDP — matches the ._udp Wi-Fi Aware service and Apple's sample.
                    Coder(receiving: CompanionMessage.self, sending: CompanionMessage.self, using: NetworkJSONCoder()) {
                        UDP()
                    }
                }
                .wifiAware { $0.performanceMode = .realtime }
                .serviceClass(.interactiveVideo)
            )
            listener.onStateUpdate { [weak self] _, state in
                let event: String
                switch state {
                case .ready: event = "Master: the listener is ready"
                case .waiting(let error): event = "Master: the listener is waiting (\(Self.errorCode(error)))"
                default: return   // a failure ends its run, and is said there
                }
                Task { @MainActor in self?.lifecycle(event) }
            }

            listenerTask = Task { [weak self] in
                try await listener.run { connection in
                    guard let self else { return }

                    // `closed` ends when this connection is done with: the session let it go, and what it
                    // was told last (a goodbye, "refused") went out. Its reading stops then, and only its
                    // own: the listener and the other followers go on. (SEC11-01; 6.12.0)
                    let (closed, whenClosed) = AsyncStream.makeStream(of: Void.self)
                    let reading = Task { await self.serve(connection) { whenClosed.finish() } }
                    let closing = Task {
                        for await _ in closed {}
                        reading.cancel()
                    }
                    await withTaskCancellationHandler {
                        await reading.value
                    } onCancel: {
                        reading.cancel()
                    }
                    await closing.value
                }
            }

            // A listener that stops on an error of its own (not a cancel) used to leave the iPad on
            // "Connecting" with nothing listening, and nothing in the diagnostics. Wi-Fi Aware takes one
            // publisher per service, so a listener started while the system's pairing session still
            // holds it (right after the pairing screen closes) could end that way. (6.1.0)
            if let listenerTask {
                Task { [weak self] in
                    guard case .failure(let error) = await listenerTask.result,
                          !listenerTask.isCancelled else { return }
                    self?.listenerFailed(error)
                }
            }

            lifecycle("Master: listener up, waiting for the phone")
        } catch {
            listenerFailed(error)
        }
    }

    /// Stop listening for connections
    func stopListening() {
        listenerToken += 1   // a start still waiting for the previous listener is off
        listenerTask?.cancel()
        listenerTask = nil
    }

    /// Master: the listener stopped on an error of its own, or could not be made. Still waiting for a
    /// phone means nothing listens any more, so start another after a pause that doubles up to 30 s,
    /// for as long as nothing else took over (a connection, Disconnect, pairing mode). The iPad used to
    /// go "disconnected" here and stay so until it was touched (a flight start, its Companion screen),
    /// whatever the phone did; and a re-arm right after a drop can fail this way while the previous
    /// publish of the service is still being torn down (Wi-Fi Aware takes one publisher per service).
    /// A live connection is left to its own teardown. (6.1.0)
    func listenerFailed(_ error: any Error) {
        guard currentRole == .master, connectionState == .connecting else {
            diag("Master: a listener stopped on an error under a live link, \(Self.errorCode(error))", isPublic: true)
            return
        }
        listenerFailures += 1
        let delay = Self.listenerRetryDelay(afterFailures: listenerFailures)
        lifecycle("Master: listener stopped on an error (\(Self.errorCode(error))), "
                  + "retry \(listenerFailures) in \(Int(delay)) s")
        let generation = connectionGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, self.connectionGeneration == generation,
                  self.currentRole == .master, self.connectionState == .connecting else { return }
            self.startListening()
        }
    }

    /// 2, 4, 8, 16, then every 30 s.
    nonisolated static func listenerRetryDelay(afterFailures failures: Int) -> TimeInterval {
        min(30, 2 * pow(2, Double(max(0, failures - 1))))
    }

    /// One accepted connection, from its first frame to its last. `whenClosed` is called once it is done with.
    @available(iOS 26.0, *)
    private nonisolated func serve(_ connection: NetworkConnection<CompanionWire>,
                                   whenClosed: @escaping @Sendable () -> Void) async {
        // Who is connecting, from the connection itself, before anything is streamed to it. (S9-28) The
        // Wi-Fi Aware path may only be there once the connection carries traffic, so when it will not say
        // yet, take the first frame (the viewer pings on connect, then every 2 s) and ask again. Both waits
        // are short: the viewer drops a link that stays silent for 5 s.
        var messages = connection.messages.makeAsyncIterator()
        var firstFrame: CompanionMessage?
        var identity = await Self.peerIdentity(of: connection)
        if identity == nil {
            guard let frame = try? await messages.next() else { return whenClosed() }   // gone already
            firstFrame = frame.0
            identity = await Self.peerIdentity(of: connection)
        }
        let known = identity
        // Nil: turned away, and `whenClosed` is called once it was told.
        guard let number = await adoptMasterConnection(identity: known, send: { try await connection.send($0) },
                                                       onClosed: whenClosed) else { return }

        // Its state from here: a connection that fails is a drop now, not after ten seconds of silence. It is
        // ready already (the phone's first datagram came in), so its datagram size is known. (6.2.0)
        await noteMaximumDatagramSize(connection.maximumDatagramSize, generation: number)
        connection.onStateUpdate { [weak self] _, state in
            let status = Self.connectionStatus(of: state)
            Task { @MainActor in self?.connectionStatusChanged(status, generation: number) }
        }

        do {
            let end = try await CompanionFrameReader.read(first: firstFrame) {
                try await messages.next()?.0
            } handle: { message in
                await self.handleReceivedMessage(message, generation: number)
            }
            if end == .flooding { await followerFlooded(number) }
        } catch {
            if !Task.isCancelled { AppLog.companion.debugLine("Receive error: \(error)") }
        }
        await handleDisconnection(generation: number, reason: .receiveEnded)
    }

    /// Master: a device connected. Its number, or nil when it is turned away: a device the pilot forgot or
    /// refused for this flight, or one too many. Nobody loses their place to it. (SEC-C40, S9-09, SEC11-01)
    ///
    /// `onClosed` is called once, whatever the answer: when the connection is done with and what it was told
    /// went out.
    func adoptMasterConnection(identity: CompanionPeerIdentity?,
                               send: @escaping @Sendable (CompanionMessage) async throws -> Void,
                               onClosed: (@Sendable () -> Void)? = nil) -> Int? {
        // A connection the listener accepted just before `beginPairing()` cancelled it: closed, so
        // the pairing screen keeps the service to itself.
        if isPairing {
            diag("Master: a connection arrived while pairing, closed", isPublic: true)
            onClosed?()
            return nil
        }
        if Self.refusesPeer(identity, forgotten: forgottenDevices.ids) {
            lifecycle(identity == nil ? "Master: refused a peer not identified, a device is forgotten on this iPad"
                                      : "Master: refused a device forgotten on this iPad", detail: identity?.name)
            onClosed?()
            return nil
        }
        followerConnections += 1
        let number = followerConnections
        updateEffectiveGPSSource()   // the state goes out as the connection opens
        guard session.open(connection: number, identity: identity,
                           transport: makeOutbox(generation: number, send: send, onClosed: onClosed)) else {
            lifecycle(session.isFull(byCode: identity?.isByCode == true) ? "Master: turned a device away, \(session.followers.count) follow already"
                                     : "Master: turned a device away, not this flight", detail: identity?.name)
            return nil
        }
        connectionGeneration += 1   // a re-arm still pending is off
        listenerFailures = 0
        connectionState = .connected
        if updateTimer == nil { startSendTimer() }   // stream state 1 Hz while connected (flight or not)
        if connectionHealthTimer == nil { startConnectionHealthTimer() }
        lifecycle(identity == nil ? "Master: link up, peer not identified, \(session.followers.count) connected"
                                  : "Master: link up, \(session.followers.count) connected", detail: identity?.name)
        return number
    }

    /// Master: the peer sent more than its share for ten seconds. (SEC11-12)
    private func followerFlooded(_ number: Int) {
        lifecycle("Master: a device sent too much for \(Int(CompanionFrameBudget.floodAfter)) s, refused for the flight")
        session.flooded(number)
    }

    /// An outbox for the connection of `generation`, its log lines and its failures brought here.
    private func makeOutbox(generation: Int, send: @escaping @Sendable (CompanionMessage) async throws -> Void,
                            onClosed: (@Sendable () -> Void)? = nil) -> CompanionOutbox {
        CompanionOutbox(side: logSide, deliver: send, onClosed: onClosed,
                        onEvent: { [weak self] in self?.lifecycle($0) },
                        onFailure: { [weak self] in self?.noteSendFailure(generation: generation, error: $0) })
    }

    /// The outbox of the connection of `generation`, nil once that connection is over.
    private func outbox(of generation: Int) -> CompanionOutbox? {
        switch currentRole {
        case .master: return session.transport(on: generation) as? CompanionOutbox
        case .viewer: return generation == connectionGeneration ? viewerOutbox : nil
        case .none: return nil
        }
    }

    /// The paired device at the other end of an accepted connection, from its Wi-Fi Aware path.
    ///
    /// The path can lag the accept by a moment, hence a few short tries; and the whole thing is
    /// capped, because a companion that never connects is worse than one whose peer has no name.
    /// Nil when Wi-Fi Aware will not say. (S9-28)
    @available(iOS 26.0, *)
    private nonisolated static func peerIdentity<P: NetworkProtocolOptions>(
        of connection: NetworkConnection<P>
    ) async -> CompanionPeerIdentity? {
        await firstResult(within: .milliseconds(800)) {
            for attempt in 0..<3 {
                if let path = connection.currentPath, let wifiAware = try? await path.wifiAware {
                    return CompanionPeerIdentity(wifiAware.endpoint.device)
                }
                if attempt < 2 { try? await Task.sleep(for: .milliseconds(200)) }
            }
            return nil
        }
    }

    /// `work`'s result, or nil when it has not finished within `timeout`: the caller moves on either
    /// way, and a late result is dropped.
    private nonisolated static func firstResult<T: Sendable>(
        within timeout: Duration, _ work: @escaping @Sendable () async -> T?
    ) async -> T? {
        let waiting = OSAllocatedUnfairLock<CheckedContinuation<T?, Never>?>(initialState: nil)
        return await withCheckedContinuation { continuation in
            waiting.withLock { $0 = continuation }
            Task {
                let value = await work()
                waiting.withLock { $0?.resume(returning: value); $0 = nil }
            }
            Task {
                try? await Task.sleep(for: timeout)
                waiting.withLock { $0?.resume(returning: nil); $0 = nil }
            }
        }
    }

    /// Reports THIS device's own premium entitlement (SA-26, S9-30).
    ///
    /// The master needs it before any premium checklist text goes out; the viewer reports it in its
    /// hello, which the master takes as one of the two ways to let the text through (a master on 6.0
    /// or older takes it as the only one).
    ///
    /// A closure rather than a stored reference so the manager keeps no dependency on
    /// SubscriptionManager and stays usable in tests and previews. Absent ⇒ not entitled, which is
    /// the fail-closed direction: the worst case is a legitimate subscriber briefly seeing the
    /// redacted stream, never an unentitled peer seeing premium text.
    var entitlementProvider: (() -> Bool)?

    /// Wire the data sources (idempotent, no timer). Needed on BOTH roles, so the viewer can read its
    /// own GPS to stream upstream when the master has none. (shared-GPS) `airportDataService` is kept
    /// when not given, so a later call without it leaves the app's store in place. (6.2.0)
    func configure(appState: AppState, locationManager: LocationManager, flightPlanManager: FlightPlanManager,
                   airportDataService: AirportDataService? = nil) {
        let isNewAppState = self.appState !== appState
        self.appState = appState
        self.locationManager = locationManager
        self.flightPlanManager = flightPlanManager
        if let airportDataService { self.airportDataService = airportDataService }
        if isNewAppState {
            // A flight restored from its checkpoint brings its answers back, before any device connects.
            if let flightID = currentFlightID, let allowances = appState.companionAllowances {
                session.restore(allowances, flightID: flightID)
            }
            flightWatchToken += 1
            watchFlight(of: appState, token: flightWatchToken)
        }
    }

    /// Wire data sources + ensure the master is streaming if already connected. The 1 Hz stream now
    /// starts on CONNECT (startSendTimer), not on flight start, so the viewer stays in sync the whole
    /// time the link is up — flight or not. (v4.1 companion)
    func startUpdates(appState: AppState, locationManager: LocationManager, flightPlanManager: FlightPlanManager) {
        configure(appState: appState, locationManager: locationManager, flightPlanManager: flightPlanManager)
        if connectionState == .connected, currentRole == .master { startSendTimer() }
    }

    /// Master: push current state to the viewer every second while connected (flight or not).
    ///
    /// In the run loop's common modes, like the health timer: a timer of the default mode stops while
    /// the iPad tracks a touch, so a long drag on the map or a scroll of the checklist left the phone
    /// "data stale", then "connection lost". It fires on the main run loop, so the tick runs right
    /// there. (6.2.0)
    private func startSendTimer() {
        stopUpdates()
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.streamTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        updateTimer = timer
    }

    /// Master: one tick of the stream: to each follower the flight data, and the checklist and the plan when
    /// they changed (or are due again). Internal, with `now`, for the tests; the timer passes the clock.
    func streamTick(now: Date = Date()) {
        guard connectionState == .connected, currentRole == .master else { return }
        streamTicks += 1
        updateEffectiveGPSSource()   // re-elect own-vs-peer each tick (shared-GPS)
        session.tick(now: now)
    }

    /// Stop sending updates
    func stopUpdates() {
        updateTimer?.invalidate()
        updateTimer = nil
    }

    // MARK: - Auto-connect & connection health (v4.1)

    /// Connect automatically when companion mode is enabled and a device is paired — so the user never
    /// has to start it on BOTH devices. The iPad listens (always ready), the iPhone connects. Idempotent:
    /// a no-op unless currently disconnected with a paired device. Call at launch, on foreground, on
    /// enabling companion mode, and after pairing. (v4.1 companion UX)
    ///
    /// A no-op while a pairing screen is up (`isPairing`), whoever calls; `endPairing()` calls it again.
    ///
    /// The side this device is on: its switch, or its kind's default. (6.12.0)
    /// A code goes before both, and changes neither: a pilot who follows a friend's flight has their settings back after.
    var deviceRole: CompanionRole {
        if joinedCode != nil { return .viewer }
        return flightCode != nil ? .master : settledRole
    }

    private var settledRole: CompanionRole {
        guard let follows = appState?.settings.followsAnotherDevice else {
            return CompanionRole.automatic(for: UIDevice.current.userInterfaceIdiom)
        }
        return follows ? .viewer : .master
    }

    /// "Follow Another Device": the link this device had was the other side's, so it goes, and the new side
    /// starts if Companion mode is on. (6.12.0)
    func setFollowsAnotherDevice(_ follows: Bool) {
        guard let appState, follows != (deviceRole == .viewer) else { return }
        disconnect()
        appState.settings.followsAnotherDevice = follows
        appState.saveSettings()
        autoConnectIfReady()
    }

    /// A passenger's device follows, and nothing else: Companion mode on, this side the follower. At each launch too, so
    /// that it looks for the pilot's device by itself. (6.12.0)
    func followAsPassenger() {
        guard let appState else { return }
        appState.settings.enableCompanionMode = true
        appState.settings.followsAnotherDevice = true
        appState.saveSettings()
        autoConnectIfReady()
    }

    /// "I'm a pilot" on a passenger's device: Companion mode as a new pilot finds it, off, each kind of device on its
    /// usual side. The pairings stay.
    func stopFollowingAsPassenger() {
        disconnect()
        appState?.settings.enableCompanionMode = false
        appState?.settings.followsAnotherDevice = nil
        appState?.saveSettings()
    }

    /// Nothing else holds it back since 6.1.0: the idle saving no longer stops the iPad's listener, so
    /// there is no idle state for a "forced" call to clear.
    func autoConnectIfReady() {
        if joinedCode != nil || flightCode != nil {
            guard !isPairing, connectionState == .disconnected else { return }
            if joinedCode != nil { connectToPairedDevice() } else { startListening() }
            return
        }
        guard #available(iOS 26.0, *) else { return }
        guard !isPairing else {
            AppLog.companion.publicLine("Auto-connect held, pairing in progress")
            return
        }
        guard let appState, appState.settings.enableCompanionMode, hasPairedDevices else { return }
        guard connectionState == .disconnected else { return }
        switch deviceRole {
        case .master: startListening()
        case .viewer: connectToPairedDevice()
        case .none: break
        }
    }

    // MARK: - At rest with a flight left open (6.12.0)

    private(set) var isResting = false

    /// The followers are told goodbye and nothing listens. Who may follow, and the flight's code, are kept for `wake()`.
    func rest() {
        guard !isResting, currentRole != .viewer else { return }
        isResting = true
        codeListener?.stop()
        codeListener = nil
        if currentRole == .master {
            lifecycle("Master: at rest, the flight is left open")
            endSession()
        }
    }

    func wake() {
        guard isResting else { return }
        isResting = false
        startCodeListener()
        autoConnectIfReady()
    }

    // MARK: - A passenger by code (6.12.0)

    private static let flightCodeKey = "companionFlightCode", joinedCodeKey = "companionJoinedCode"

    private var listensToPairedDevices: Bool {
        appState?.settings.enableCompanionMode == true && settledRole == .master && hasPairedDevices && isWiFiAwareSupported
    }

    /// The code is on screen: this flight's, or a new one. Whoever scans it is let in to look, `mayKeep` as ticked, with no
    /// question: showing it is the pilot's yes. It drops nobody, so it can be shown in flight.
    func showCode(mayKeep: Bool, now: Date = Date()) {
        codeMayKeep = mayKeep
        followFlightWithCode(now: now)
        if flightCode == nil {
            if currentRole == .viewer { endSession() }   // it was looking for another device
            keep(flightCode: CompanionFlightCode(code: .fresh(), flightID: currentFlightID))
        }
        codeDoor.open()
        startCodeListener()
        if currentRole != .master { startListening() }
    }

    func setCodeMayKeep(_ mayKeep: Bool) { codeMayKeep = mayKeep }

    /// The page is closed: nobody new after a moment, and with nobody in, nothing left to answer for.
    func hideCode(now: Date = Date()) {
        codeDoor.close(now: now)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(CompanionCodeDoor.grace))
            guard let self, !self.codeDoor.admits(at: Date()), self.flightCode?.admitted.isEmpty == true else { return }
            self.endCode()
        }
    }

    private func startCodeListener() {
        guard usesWiFiAware, !isResting, let code = flightCode?.code, codeListener?.code != code else { return }
        codeListener?.stop()
        let listener = CompanionCodeListener(code: code)
        listener.onEvent = { [weak self] in self?.lifecycle("Master: \($0)") }
        listener.onDenied = { [weak self] in self?.noteLocalNetwork(denied: $0) }
        listener.onConnection = { [weak self] wire, greeting in
            guard let self else { return wire.close() }
            guard let number = self.takeByCode(greeting, send: { try await wire.send($0) }, onClosed: { wire.close() }) else { return }
            Task { await self.read(wire, generation: number) }
        }
        codeListener = listener
        listener.start()
    }

    private func noteLocalNetwork(denied: Bool) { if localNetworkDenied != denied { localNetworkDenied = denied } }

    /// A device that has the code: in if it was already, or if the code is on screen. Its connection's number, or nil when it
    /// is turned away. Internal for the tests, which have no radio.
    func takeByCode(_ greeting: CompanionCodeGreeting, send: @escaping @Sendable (CompanionMessage) async throws -> Void,
                    onClosed: (@Sendable () -> Void)? = nil, now: Date = Date()) -> Int? {
        followFlightWithCode(now: now)
        guard currentRole == .master, !isPairing, var flight = flightCode else {
            onClosed?()
            return nil
        }
        let id = flight.code.followerID(of: greeting.id), kind = greeting.device == "pad" ? "iPad" : "iPhone"
        if flight.admitted[id] == nil {
            guard codeDoor.admits(at: now) else {
                lifecycle("Master: turned a device away, the code is no longer on screen")
                session.decline(makeOutbox(generation: 0, send: send, onClosed: onClosed), now: now)
                return nil
            }
            flight.admitted[id] = kind
            keep(flightCode: flight)
            session.invite([id], keep: codeMayKeep, now: now)
        }
        return adoptMasterConnection(identity: CompanionPeerIdentity(deviceID: id, name: kind, isByCode: true),
                                     send: send, onClosed: onClosed)
    }

    /// One connection made with a code, either side, from its first message to its last.
    private nonisolated func read(_ wire: CompanionCodeWire, generation: Int) async {
        do {
            let end = try await CompanionFrameReader.read {
                try await wire.receive()
            } handle: { message in
                await self.handleReceivedMessage(message, generation: generation)
            }
            if end == .flooding { await followerFlooded(generation) }
        } catch {
            AppLog.companion.debugLine("Receive error by code: \(error)")
        }
        await handleDisconnection(generation: generation, reason: .receiveEnded)
    }

    /// The code is one flight's: over ten minutes after it, or when another one starts.
    private func followFlightWithCode(now: Date = Date()) {
        if flightCode == nil { restoreFlightCode() }
        guard var flight = flightCode else { return }
        guard flight.follow(flightID: currentFlightID, now: now) else { return endCode() }
        if flight != flightCode { keep(flightCode: flight) }
        codeEnding?.cancel()
        guard let endsAt = flight.endsAt else { return }
        codeEnding = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0, endsAt.timeIntervalSinceNow) + 1))
            if !Task.isCancelled { self?.followFlightWithCode() }
        }
    }

    /// The code is over, and those who came in with it go. What it had switched on for itself goes off.
    private func endCode() {
        guard flightCode != nil else { return }
        forgetFlightCode()
        lifecycle("Master: the code is over")
        session.endByCode()
        if currentRole == .master, !listensToPairedDevices { endSession() }
    }

    private func forgetFlightCode() {
        codeEnding?.cancel()
        codeListener?.stop()
        codeListener = nil
        codeDoor = CompanionCodeDoor()
        keep(flightCode: nil)
    }

    private func keep(flightCode kept: CompanionFlightCode?) {
        flightCode = kept
        codeStore.set(kept.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.flightCodeKey)
    }

    /// After a relaunch in flight: the guests still have the code, and come back with it.
    private func restoreFlightCode() {
        guard let current = currentFlightID, let data = codeStore.data(forKey: Self.flightCodeKey) else { return }
        guard let kept = try? JSONDecoder().decode(CompanionFlightCode.self, from: data), kept.flightID == current else {
            return codeStore.removeObject(forKey: Self.flightCodeKey)
        }
        flightCode = kept
        startCodeListener()
        if connectionState == .disconnected { startListening() }
    }

    /// Follower: the code was scanned. False when a flight runs on this device, which nothing covers.
    @discardableResult
    func join(_ code: CompanionCode, now: Date = Date()) -> Bool {
        guard appState?.isFlightActive != true else { return false }
        // Sent away, the same number would be refused again: whoever scans once more is a new guest, let in only while
        // the pilot shows the code. "Ask again" keeps the number, and the pilot's no.
        let again = joinedCode?.code == code && turnedAway == nil ? joinedCode : nil
        forgetFlightCode()
        endSession()
        keep(joinedCode: again ?? CompanionJoinedCode(code: code, id: CompanionCodeGreeting.freshID(), joinedAt: now))
        codeSeekingSince = now
        connectToPairedDevice()
        return true
    }

    /// This device follows with the code no more, and is as it was before it.
    func leaveCode() {
        guard joinedCode != nil else { return }
        keep(joinedCode: nil)
        endSession()
        autoConnectIfReady()
    }

    private func keep(joinedCode kept: CompanionJoinedCode?) {
        joinedCode = kept
        codeStore.set(kept.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.joinedCodeKey)
    }

    private func restoreJoinedCode(now: Date = Date()) {
        guard let data = codeStore.data(forKey: Self.joinedCodeKey),
              let kept = try? JSONDecoder().decode(CompanionJoinedCode.self, from: data),
              (0...CompanionJoinedCode.longest).contains(now.timeIntervalSince(kept.joinedAt)) else { return }
        joinedCode = kept
    }

    private func seek(_ joined: CompanionJoinedCode, generation: Int, now: Date = Date()) {
        guard now.timeIntervalSince(codeSeekingSince) < CompanionJoinedCode.seekingLimit else {
            lifecycle("Viewer: nobody answers to the code, given up")
            return leaveCode()
        }
        guard usesWiFiAware else { return }   // a test manager
        let seeker = CompanionCodeSeeker(code: joined.code,
                                         greeting: CompanionCodeGreeting(id: joined.id, device: Self.deviceKind))
        seeker.onEvent = { [weak self] in self?.lifecycle("Viewer: \($0)") }
        seeker.onDenied = { [weak self] in self?.noteLocalNetwork(denied: $0) }
        seeker.onConnection = { [weak self] wire in
            guard let self, self.adoptViewerConnection(identity: CompanionPeerIdentity(deviceID: joined.code.leaderID, name: nil, isByCode: true),
                                                       generation: generation, send: { try await wire.send($0) },
                                                       onClosed: { wire.close() }) else { return wire.close() }
            Task { await self.read(wire, generation: generation) }
        }
        codeSeeker = seeker
        seeker.start()
    }

    /// The pilot's side said goodbye without a no (a pairing there, the app gone for a moment): look again, for a while.
    private func lookAgainWithTheCode() {
        guard joinedCode != nil else { return }
        let ended = connectionGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, self.connectionGeneration == ended, self.connectionState == .disconnected else { return }
            self.autoConnectIfReady()
        }
    }

    private static var deviceKind: String { UIDevice.current.userInterfaceIdiom == .pad ? "pad" : "phone" }

    // MARK: - Pairing mode (6.1.0)

    /// True while a pairing screen is up (`CompanionPairingView`, either role).
    ///
    /// The pairing views publish (`DevicePairingView`, iPad) or subscribe (`DevicePicker`, iPhone)
    /// `_aerocheck._udp` themselves, and Wi-Fi Aware takes one publisher and one subscriber per service
    /// on a device (`serviceAlreadyPublishing` / `serviceAlreadySubscribing`). With a device already
    /// paired, auto-connect kept our own listener or browser on that service under the pairing screen.
    /// The 6.1.0 device check fits that: the iPhone saw the iPad, the iPad never got the request (the
    /// daemon skips a pairing session when "pairing mode is not active"). And an iPhone whose browse
    /// fails goes `.reconnecting`, which swaps the root to `CompanionFlightView` and takes Settings and
    /// the pairing screen down with it. The June pairing started with nothing paired, so nothing of
    /// ours ran then.
    ///
    /// So while this is set nothing of ours holds the service: `beginPairing()` ends the session, and
    /// `autoConnectIfReady`, `startListening`, `connectToPairedDevice` and `adoptMasterConnection`
    /// start nothing (which covers launch, foreground, flight start, the Companion screen, the re-arm
    /// after a drop and the viewer's retries). `endPairing()` hands back to auto-connect.
    ///
    /// Not `@Published`: no view shows it, so none has to re-render for it.
    private(set) var isPairing = false

    /// "Let a passenger follow": Companion mode on, and the device paired next is let in to look for this flight, with
    /// no second question. The pairing screen comes up right after. (6.12.0)
    func invitePassenger(mayKeep: Bool) {
        guard let appState else { return }
        passengerInvitation = CompanionPassengerInvitation(baseline: pairedDeviceIDs, mayKeep: mayKeep,
                                                           modeBefore: appState.settings.enableCompanionMode,
                                                           followsBefore: appState.settings.followsAnotherDevice)
        leadThePassenger()
        lifecycle("Master: a passenger is invited, may keep the flight: \(mayKeep)")
    }

    /// Whether "Let a passenger follow" has a place in Menu: on any device that runs a flight, an iPhone paired with the
    /// pilot's iPad included, since the code changes neither its settings nor its side.
    var canInvitePassenger: Bool { joinedCode == nil }

    private func leadThePassenger() {
        guard let appState, !appState.settings.enableCompanionMode || settledRole == .viewer else { return }
        appState.settings.enableCompanionMode = true
        if settledRole == .viewer { appState.settings.followsAnotherDevice = false }
        appState.saveSettings()
    }

    /// Apple's screen closed and nothing is paired at all: Companion mode and the side as they were.
    private func undoTheInvitation(_ invitation: CompanionPassengerInvitation) {
        guard let appState, !hasPairedDevices else { return }
        appState.settings.enableCompanionMode = invitation.modeBefore
        appState.settings.followsAnotherDevice = invitation.followsBefore
        appState.saveSettings()
    }

    /// One passenger per tap. A device paired before adds no record, so it asks as it always did.
    private func letTheInvitedPassengerIn(now: Date = Date()) {
        guard let invitation = passengerInvitation else { return }
        let invited = invitation.invited(among: pairedDeviceIDs, now: now)
        guard !invited.isEmpty else { return }
        passengerInvitation = nil
        leadThePassenger()   // the record came after the pairing screen, and that was undone
        session.invite(invited, keep: invitation.mayKeep, now: now)
        lifecycle("Master: the invited passenger is paired, let in to look")
        refreshPendingAuthorization()
        autoConnectIfReady()
    }

    /// The pairing screen appeared: stop whatever of ours runs on the service and hold auto-connect.
    /// A connected peer is told, as on Disconnect, and comes back on its own next auto-connect.
    func beginPairing() {
        guard !isPairing else { return }
        isPairing = true
        // Left from a pairing that came to nothing: this one is for another device.
        if passengerInvitation?.closesAt != nil { passengerInvitation = nil }
        let running = sessionOnTheService
        endSession()
        lifecycle("Pairing mode on: \(running.map { "\($0) stopped" } ?? "nothing of ours was running"), auto-connect on hold")
    }

    /// The pairing screen went away (paired, cancelled or torn down): auto-connect resumes, as the
    /// Companion screen it returns to does on appear.
    func endPairing() {
        guard isPairing else { return }
        isPairing = false
        if let invitation = passengerInvitation {
            passengerInvitation?.closesAt = Date().addingTimeInterval(CompanionPassengerInvitation.grace)
            undoTheInvitation(invitation)
        }
        autoConnectIfReady()
        lifecycle("Pairing mode off: \(sessionOnTheService.map { "\($0) resumed" } ?? "nothing to resume")")
    }

    /// What of ours holds the Wi-Fi Aware service right now, for the pairing log. Fixed text.
    private var sessionOnTheService: String? {
        guard connectionState != .disconnected else { return nil }
        switch currentRole {
        case .master: return "background listener"
        case .viewer: return "background browser"
        case .none: return nil
        }
    }

    private func startConnectionHealthTimer() {
        connectionHealthTimer?.invalidate()
        // .common mode so it keeps firing during scroll/gesture tracking. (cf. PR-21)
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkConnectionHealth() }
        }
        RunLoop.main.add(timer, forMode: .common)
        connectionHealthTimer = timer
    }

    private func stopConnectionHealthTimer() {
        connectionHealthTimer?.invalidate()
        connectionHealthTimer = nil
    }

    /// Bidirectional heartbeat + staleness, every 2 s. UDP is connectionless, so (a) the viewer must keep
    /// sending or the master's flow goes idle and it can't tell we're alive, and (b) send-failure can't
    /// detect a drop (UDP sends never fail). So: the viewer pings each tick (the master streams 1 Hz the
    /// other way), and EITHER side drops the link if the peer's traffic goes silent for too long. (v4.1)
    ///
    /// `now` for the tests; the timer passes the clock.
    func checkConnectionHealth(now: Date = Date()) {
        if currentRole == .master, connectionState == .connected {
            session.checkHealth(now: now)   // each follower on its own, and the battery's idle saving
            refreshPendingAuthorization()
            return
        }
        // The viewer's connection waiting for the iPad's first frame is checked too: it is not
        // `.connected` yet (see `adoptViewerConnection`).
        guard hasViewerConnection else { stopConnectionHealthTimer(); return }
        sendPing()          // keep the UDP flow open + prove liveness to the master
        sendViewerHello()
        // A new connection that has not heard from the iPad yet gets less: see `firstFrameLimit`.
        let limit = viewerHeardFromIPad ? CompanionTiming.linkSilenceLimit : CompanionTiming.firstFrameLimit
        if let last = lastReceivedAt, now.timeIntervalSince(last) > limit {
            handleDisconnection(generation: connectionGeneration,
                                reason: viewerHeardFromIPad ? .silence(Int(now.timeIntervalSince(last))) : .noFirstFrame)
        }
    }

    /// Viewer → master keep-alive. Also the FIRST one (sent on connect) is what opens the UDP flow so the
    /// master's listener actually accepts the connection (it never fires until it receives a datagram).
    private func sendPing() {
        guard let payload = try? JSONEncoder().encode(CompanionCommand.ping) else { return }
        sendMessage(CompanionMessage(type: .command, payload: payload))
    }

    /// Viewer → master: this device's version and kind, without which it is taken for an older build; and
    /// its own entitlement, which only an iPad before 6.12.0 still reads. (SA-26; 6.12.0)
    private func sendViewerHello() {
        guard currentRole == .viewer else { return }
        let hello = CompanionViewerHello(isSubscribed: entitlementProvider?() ?? false,
                                         proto: CompanionProtocol.current, app: Self.appVersion,
                                         device: Self.deviceKind)
        guard let payload = try? JSONEncoder().encode(hello) else { return }
        sendMessage(CompanionMessage(type: .viewerHello, payload: payload))
    }

    /// Sends that keep failing mean the peer is gone: its link ends once they have failed for
    /// `linkSilenceLimit`. Internal, with `now`, for the tests.
    func noteSendFailure(generation: Int, error: any Error, now: Date = Date()) {
        guard let outbox = outbox(of: generation) else { return }
        guard let since = outbox.failingSince else {
            outbox.failingSince = now
            lifecycle("\(logSide): a send failed (\(Self.errorCode(error)))")
            return
        }
        if now.timeIntervalSince(since) > CompanionTiming.linkSilenceLimit {
            handleDisconnection(generation: generation, reason: .sendFailing)
        }
    }

    // MARK: - Viewer (iPhone) Methods

    /// Connect to a paired master device via Wi-Fi Aware
    func connectToPairedDevice() {
        // The pairing screen subscribes to the service itself (see `isPairing`). This also covers the
        // retry after a failed browse and the Companion screen's Connect to iPad button.
        guard !isPairing else {
            AppLog.companion.publicLine("Viewer: browse held, pairing in progress")
            return
        }
        // A device with a flight of its own never shows another one's. (6.12.0)
        guard appState?.isFlightActive != true else {
            AppLog.companion.publicLine("Viewer: browse held, a flight runs on this device")
            return
        }
        // The browse before this one, and the connection it made if it made one: stopped here, and the
        // next browse waits for it to end (below).
        let previous = browserTask
        previous?.cancel()
        codeSeeker?.stop()
        codeSeeker = nil
        viewerRetryTask?.cancel()
        viewerRetryTask = nil
        // A connection still waiting for the iPad's first frame (looking afresh after Forget, Allow
        // Again, the background) was that browse's: it goes with it.
        if viewerOutbox != nil { cleanupConnection() }

        // Supersede any prior attempt so its in-flight teardown/retry can't race this one. (PR-15)
        connectionGeneration += 1
        let myGeneration = connectionGeneration

        currentRole = .viewer
        // `.reconnecting` (the Companion screen) within the grace after a drop, `.connecting` (the
        // phone's own screens) otherwise. (6.1.0)
        connectionState = viewerLookingState()
        browseStarts += 1
        lifecycle("Viewer: looking for the iPad")
        armBrowseWatchdog(generation: myGeneration)

        if let joinedCode {
            seek(joinedCode, generation: myGeneration)
            return
        }

        // A test manager: looking, and finding nothing, the state the phone is in until the iPad answers.
        guard usesWiFiAware else { return }
        // Wi-Fi Aware browsing requires iOS 26+. Below that, stay inert. (ARCH-09)
        guard #available(iOS 26.0, *) else {
            connectionState = .disconnected
            diag("Viewer: aborted — Wi-Fi Aware needs iOS 26")
            return
        }

        // Wi-Fi Aware takes one subscriber per service on a device, and a cancelled browse holds it until
        // its task has ended. The next browse started in the same instant, as the iPad's listener did
        // before 6.1.0 (`startListening`), and could wait behind the old one for an iPad it never found:
        // one way to a phone that found the iPad again only once its app was restarted (6.2.0 device
        // check). So it waits for the old browse to end, up to 3 s. (6.2.0)
        guard let previous else {
            browse(generation: myGeneration)
            return
        }
        Task { @MainActor [weak self] in
            let ended = await Self.waitForEnd(of: previous, upTo: .seconds(3))
            guard let self, self.connectionGeneration == myGeneration, self.currentRole == .viewer,
                  self.isLookingForTheIPad, !self.isPairing else { return }
            if !ended { self.lifecycle("Viewer: the previous browse did not end within 3 s, looking anyway") }
            self.browse(generation: myGeneration)
        }
    }

    /// The browse itself, and the connection it makes. (`connectToPairedDevice` decides when.)
    @available(iOS 26.0, *)
    private func browse(generation myGeneration: Int) {
        // The iPads the pilot forgot on this phone are passed over. (S9-09)
        let forgotten = forgottenDevices.ids

        browserTask = Task { [weak self] in
            do {
                let browser = NetworkBrowser(
                    // Browse for any paired master — .allPairedDevices for the connection phase (sample-matched).
                    for: .wifiAware(.connecting(to: .allPairedDevices, from: .aerocheck))
                )
                // A browse that cannot run says so in the log; the watchdog starts another. (6.2.0)
                browser.onStateUpdate { _, state in
                    let event: String
                    switch state {
                    case .ready: event = "Viewer: the browse is ready"
                    case .waiting(let error): event = "Viewer: the browse is waiting (\(Self.errorCode(error)))"
                    case .failed(let error): event = "Viewer: the browse failed (\(Self.errorCode(error)))"
                    default: return
                    }
                    Task { @MainActor in self?.lifecycle(event) }
                }

                // Browse for the master device
                let endpoint = try await browser.run { waEndpoints in
                    if let endpoint = waEndpoints.first(where: { !forgotten.contains($0.device.id) }) {
                        return .finish(endpoint)
                    }
                    return .continue
                }
                // The endpoint names the iPad it runs to; `pairedDevices.first` was whichever came
                // first in an unordered list. (S9-28)
                let identity = CompanionPeerIdentity(endpoint.device)

                // Create connection to the master — JSON messages over UDP (matches the listener + service).
                let connection = NetworkConnection(to: endpoint, using: .parameters {
                    Coder(receiving: CompanionMessage.self, sending: CompanionMessage.self, using: NetworkJSONCoder()) {
                        UDP()
                    }
                }
                .wifiAware { $0.performanceMode = .realtime }
                .serviceClass(.interactiveVideo))

                // Its state, from before the first send starts it: failed is a drop at once, and its
                // datagram size is logged once it is ready. (6.2.0)
                connection.onStateUpdate { ready, state in
                    let status = Self.connectionStatus(of: state)
                    let datagram = status == .ready ? ready.maximumDatagramSize : nil
                    Task { @MainActor in
                        if let datagram { self?.noteMaximumDatagramSize(datagram, generation: myGeneration) }
                        self?.connectionStatusChanged(status, generation: myGeneration)
                    }
                }

                // Capture send capability
                let send: @Sendable (CompanionMessage) async throws -> Void = { msg in
                    try await connection.send(msg)
                }

                // Adopted only if this browse is still the current one (see `adoptViewerConnection`).
                let stillCurrent = await MainActor.run { () -> Bool in
                    self?.adoptViewerConnection(identity: identity, generation: myGeneration, send: send) ?? false
                }
                // Superseded mid-establish — drop this stale connection instead of entering its receive
                // loop (which would keep feeding the manager messages from a connection the user dropped).
                guard stillCurrent else { return }

                // Receive typed messages until the connection ends (the Coder decodes each one).
                do {
                    var messages = connection.messages.makeAsyncIterator()
                    _ = try await CompanionFrameReader.read {
                        try await messages.next()?.0
                    } handle: { message in
                        // False once a newer connection took over: stop reading this one. (S9-28)
                        self?.handleReceivedMessage(message, generation: myGeneration) ?? false
                    }
                } catch {
                    if !Task.isCancelled {
                        AppLog.companion.debugLine("Receive error: \(error)")
                    }
                }

                // Connection ended
                await MainActor.run {
                    self?.handleDisconnection(generation: myGeneration, reason: .receiveEnded)
                }
            } catch {
                // Cancelled: what cancelled it (a newer browse, the watchdog, Disconnect) sees to what
                // comes next. It also came here, and scheduled a retry of its own. (6.2.0)
                if Task.isCancelled { return }
                await MainActor.run {
                    guard let self, self.connectionGeneration == myGeneration, self.currentRole == .viewer else { return }
                    self.viewerFailedAttempts += 1
                    let delay = self.viewerRetryDelay()
                    self.lifecycle("Viewer: browse failed (\(Self.errorCode(error))), retry in \(Int(delay)) s")
                    // Still looking: the Companion screen only within the grace after a drop. A first
                    // browse that failed used to swap the root to the Companion screen. (6.1.0)
                    self.connectionState = self.viewerLookingState()
                    // Auto-retry after delay, only while this attempt is still the current one. (PR-15)
                    self.scheduleViewerRetry(after: delay, generation: myGeneration)
                }
            }
        }

        AppLog.companion.debugLine("Browsing for paired master device...")
    }

    /// Viewer: still looking for the iPad (a browse, a connection waiting for its first frame, or the
    /// pause before the next try).
    private var isLookingForTheIPad: Bool {
        connectionState == .connecting || connectionState == .reconnecting
    }

    /// Viewer: a connection is adopted, heard from or not. Until the iPad's first frame the state is not
    /// `.connected` (see `adoptViewerConnection`), and the health check and the send failures follow the
    /// connection all the same.
    private var hasViewerConnection: Bool {
        currentRole == .viewer && viewerOutbox != nil
    }

    /// Viewer: look for the iPad again after `delay`, while still looking and nothing newer happened
    /// (each start, drop and Disconnect bumps the generation). (PR-15; one at a time 6.2.0)
    private func scheduleViewerRetry(after delay: TimeInterval, generation: Int) {
        viewerRetryTask?.cancel()
        viewerRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, self.connectionGeneration == generation,
                  self.currentRole == .viewer, self.isLookingForTheIPad else { return }
            self.connectToPairedDevice()
        }
    }

    /// Viewer: a browse that finds no iPad within `CompanionTiming.browseWatchdog` is started afresh.
    /// Nothing did before: a browse that hung went on waiting for as long as the phone stayed in the
    /// foreground, and only the app coming back from the background, Forget, Allow Again or Companion
    /// mode toggled started another. (6.2.0)
    private func armBrowseWatchdog(generation: Int) {
        browseWatchdogTask?.cancel()
        browseWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(CompanionTiming.browseWatchdog))
            guard !Task.isCancelled else { return }
            self?.browseWatchdogFired(generation: generation)
        }
    }

    /// See `armBrowseWatchdog`. Internal, for the tests, which do not wait 15 s. Nothing once the
    /// browse found the iPad (a connection is adopted) or something newer happened.
    func browseWatchdogFired(generation: Int) {
        guard generation == connectionGeneration, currentRole == .viewer, !hasViewerConnection,
              isLookingForTheIPad, !isPairing else { return }
        viewerFailedAttempts += 1
        let delay = viewerRetryDelay()
        lifecycle("Viewer: no iPad found within \(Int(CompanionTiming.browseWatchdog)) s, "
                  + "looking afresh in \(Int(delay)) s")
        browserTask?.cancel()   // the next browse waits for it to end
        scheduleViewerRetry(after: delay, generation: generation)
    }

    /// Viewer: the pause before looking again, after that many attempts in a row that never heard from
    /// the iPad (`viewerFailedAttempts`): 2, 4, 8, then every 16 s. After a link that dropped, the
    /// first: 2 s. While a flight is waited for, 4 s at most. (6.12.0)
    nonisolated static func viewerRetryDelay(afterFailures failures: Int, inFlight: Bool = false) -> TimeInterval {
        min(inFlight ? 4 : 16, 2 * pow(2, Double(max(0, failures - 1))))
    }

    private func viewerRetryDelay() -> TimeInterval {
        Self.viewerRetryDelay(afterFailures: viewerFailedAttempts,
                              inFlight: viewerLostAFlight && viewerLookingState() == .reconnecting)
    }

    /// Viewer: take the connection a browse made as the current one, unless that browse was superseded
    /// while it ran (`generation` no longer current): false, and the connection is dropped. Re-checked
    /// here, BEFORE adopting: `browser.run` and the connection's set-up can suspend for a long time, and
    /// adopting a connection after disconnect() or a newer browse would resurrect a link the user just
    /// tore down, re-arming the send handler and the health timer and flipping the UI back to
    /// .connected. (v4.1.0 pre-tag fix, M2)
    ///
    /// A connection is not a link yet: the phone stays as it was while it looked (`.connecting`, or
    /// `.reconnecting` within the grace after a drop) until the iPad's first frame makes it `.connected`
    /// (`handleReceivedMessage`). It went `.connected` here, before a word from the iPad, so a
    /// connection to a listener that had gone showed "connected", its data stale, for five seconds, then
    /// the link lost, and again two seconds later; past the grace, the root swapped the Companion screen
    /// in and out with it. (6.2.0)
    func adoptViewerConnection(identity: CompanionPeerIdentity, generation: Int,
                               send: @escaping @Sendable (CompanionMessage) async throws -> Void,
                               onClosed: (@Sendable () -> Void)? = nil) -> Bool {
        guard connectionGeneration == generation, currentRole == .viewer else { return false }
        // Found: the first-frame limit takes over from the browse's watchdog.
        browseWatchdogTask?.cancel()
        browseWatchdogTask = nil
        viewerOutbox = makeOutbox(generation: generation, send: send, onClosed: onClosed)
        leaderLink = CompanionLeaderLink(generation: generation, identity: identity)
        connectedDeviceName = identity.name
        followedDeviceName = identity.name
        viewerHeardFromIPad = false
        lastReceivedAt = Date()
        startConnectionHealthTimer()
        // Open the UDP flow immediately — until the master receives a datagram from us, its listener
        // never accepts and it never streams back. (v4.1)
        sendPing()
        // And say at once what we may be sent, rather than on the first health tick 2 s later, as the
        // hello's own comment already promised. (v6.0 review, security)
        sendViewerHello()
        lifecycle("Viewer: connection made, waiting for the iPad to answer", detail: identity.name)
        return true
    }

    /// Send a command to the master device. One this follower may not send stays here: the iPad would drop
    /// it. (6.12.0)
    func sendCommand(_ command: CompanionCommand) {
        guard canSend(command) else { return }

        do {
            let payload = try JSONEncoder().encode(command)
            let message = CompanionMessage(type: .command, payload: payload)
            sendMessage(message)
        } catch {
            AppLog.companion.debugLine("Failed to encode command: \(error)")
        }
    }

    /// Viewer: whether a command would go out now: a link that is up, and heard from lately, and this follower
    /// allowed it. The screens ask before they offer a tap, so none is swallowed. (UX11-15, 6.12.0)
    func canSend(_ command: CompanionCommand) -> Bool {
        connectionState == .connected && hasViewerConnection && leaderLink?.status?.maySend(command) == true
            && !CompanionLinkAge.isLost(connected: true, receivedAt: lastReceivedDataAt, now: Date())
    }

    // MARK: - Common Methods

    /// Disconnect from the current companion
    func disconnect() {
        forgetFlightCode()
        keep(joinedCode: nil)
        endSession()
        lifecycle("Disconnected by the user")
    }

    /// End whatever runs: the connection (the peer is told), the iPad's listener, the iPhone's browse,
    /// and any re-arm or retry still pending (each checks the generation bumped here). Disconnect, and
    /// the start of a pairing.
    private func endSession() {
        // Supersede the current connection so any in-flight teardown/reconnect is invalidated. (PR-15)
        connectionGeneration += 1

        // Say goodbye: each follower is told; and the iPad, the viewer's connection still waiting for its
        // first frame included, since it may have taken it already.
        session.endAll()
        var goodbyeClosesTheBrowse = false
        if currentRole == .viewer, let send = viewerOutbox?.deliver, let connection = browserTask {
            // The phone's connection lives in its browse task, and cancelling that task here, as this did,
            // closed the connection before the goodbye (queued in the outbox) went out: the iPad heard
            // nothing, kept a dead link and only let it go after 10 s of silence (6.1.0 final-fixes capture,
            // 23:06). The goodbye now goes out on its own, and the connection closes once it has, or after
            // half a second at most. (6.1.0) The task stays the browse of record meanwhile, so a browse
            // started before it ended waits for it. (6.2.0)
            goodbyeClosesTheBrowse = true
            Task {
                let sent = await Self.sayGoodbye(CompanionMessage(type: .disconnect, payload: Data()), on: send,
                                                 thenClose: connection, upTo: .milliseconds(500))
                if !sent { AppLog.companion.publicNotice("Viewer: the goodbye did not go out within 0.5 s") }
            }
        } else {
            sendMessage(CompanionMessage(type: .disconnect, payload: Data()))
        }

        cleanupConnection()   // also releases the GPS provider + clears peer-fix state (shared-GPS)
        listenerFailures = 0
        viewerLinkLostAt = nil
        endViewerRetries()
        codeSeeker?.stop()
        codeSeeker = nil
        stopListening()
        stopUpdates()
        // Cancelled but kept: the next browse waits for it to end (`connectToPairedDevice`).
        if !goodbyeClosesTheBrowse { browserTask?.cancel() }
        connectionState = .disconnected
        connectedDeviceName = nil
        currentRole = .none
        turnedAway = nil
        followedDeviceName = nil
        lastReceivedData = nil
        lastFlightPlanSnapshot = nil
        lastReceivedChecklist = nil
        passengerRecord = PassengerRecord()
        passengerClosing = nil
    }

    /// Leave companion mode entirely: turn the setting OFF (so auto-connect can't re-arm it seconds
    /// later) and tear down the link. Used by the viewer's hold-to-exit and the "switch to standalone"
    /// banner button. (companion v2 — leave-companion fix)
    func switchToStandalone() {
        if joinedCode != nil { return leaveCode() }
        appState?.settings.enableCompanionMode = false
        appState?.saveSettings()
        disconnect()
    }

    // MARK: - Connection Lifecycle

    /// Viewer: no retry pending, no browse watchdog, the back-off from nothing: the phone stops looking
    /// until it is used again.
    private func endViewerRetries() {
        viewerRetryTask?.cancel()
        viewerRetryTask = nil
        browseWatchdogTask?.cancel()
        browseWatchdogTask = nil
        viewerFailedAttempts = 0
    }

    /// A connection's state changed (`onStateUpdate`, either role). Failed is a drop now: neither side
    /// looked, and a dead connection went on as a link until ten seconds of silence (five for the viewer's
    /// new one). Waiting is logged only. Ready and cancelled change nothing here: the receive loop's end
    /// reports a closed connection. Internal for the tests. (6.2.0)
    func connectionStatusChanged(_ status: CompanionConnectionStatus, generation: Int) {
        guard outbox(of: generation) != nil else { return }
        switch status {
        case .preparing, .ready, .cancelled:
            return
        case .waiting(let code):
            // Logged only: Network reports a connection waiting while its path is set up or comes back,
            // and a drop at each of those moments would drop more links, not fewer. One whose path never
            // comes back ends by its silence (`linkSilenceLimit`, `firstFrameLimit`).
            lifecycle("\(logSide): the connection has no path for now (\(code))")
        case .failed(let code):
            lifecycle("\(logSide): the connection failed (\(code))")
            handleDisconnection(generation: generation, reason: .connectionFailed)
        }
    }

    /// The Network state as `connectionStatusChanged` takes it.
    @available(iOS 26.0, *)
    nonisolated static func connectionStatus<P: NetworkProtocolOptions>(
        of state: NetworkChannel<P>.State
    ) -> CompanionConnectionStatus {
        switch state {
        case .setup, .preparing: return .preparing
        case .ready: return .ready
        case .waiting(let error): return .waiting(errorCode(error))
        case .failed(let error): return .failed(errorCode(error))
        case .cancelled: return .cancelled
        @unknown default: return .preparing
        }
    }

    /// A connection's largest datagram, once it is ready. Internal for the tests. (6.2.0)
    func noteMaximumDatagramSize(_ size: Int, generation: Int) {
        outbox(of: generation)?.noteMaximumDatagramSize(size)
    }

    /// "Master" or "Viewer", for the log.
    private var logSide: String { currentRole == .master ? "Master" : "Viewer" }

    /// Viewer: the link dropped. The Companion screen stays up (`.reconnecting`) for `CompanionTiming.grace` while
    /// the phone looks again, then the phone goes back to its own screens and keeps looking. (6.1.0)
    private func startViewerGrace() {
        let lostAt = Date()
        viewerLinkLostAt = lostAt
        viewerLostAFlight = lastReceivedData.map {
            $0.isFlightActive && CompanionFollowedLink($0).access.follows
        } ?? false
        let grace = CompanionTiming.grace(inFlight: viewerLostAFlight)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(grace))
            guard let self, self.viewerLinkLostAt == lostAt else { return }
            self.viewerLinkLostAt = nil
            guard self.currentRole == .viewer, self.connectionState == .reconnecting else { return }
            self.connectionState = .connecting
            self.lifecycle("Viewer: no iPad for \(Int(grace)) s, "
                           + "back to the phone's own screens, still looking")
        }
    }

    /// What the viewer's state reads while it looks for the iPad: `.reconnecting` within the grace after
    /// a drop, which the root shows the Companion screen for, `.connecting` otherwise.
    nonisolated static func viewerLookingState(linkLostAt: Date?, now: Date, inFlight: Bool = false) -> CompanionConnectionState {
        guard let linkLostAt, now.timeIntervalSince(linkLostAt) < CompanionTiming.grace(inFlight: inFlight) else {
            return .connecting
        }
        return .reconnecting
    }

    private func viewerLookingState() -> CompanionConnectionState {
        Self.viewerLookingState(linkLostAt: viewerLinkLostAt, now: Date(), inFlight: viewerLostAFlight)
    }

    // MARK: - Foreground and background (6.1.0)

    /// The app went to the background: coming back checks the link (`appBecameActive`).
    func appWentToBackground() {
        wasInBackground = true
    }

    /// The app is active again: at launch, back from the background, or a system sheet gone. With
    /// nothing running, auto-connect, as always. Back from the background, also: a live link is checked
    /// at once rather than at the next tick, and a listener or a browse that was running is started
    /// afresh, since one left over a suspension can be dead without saying so.
    func appBecameActive() {
        let fromBackground = wasInBackground
        wasInBackground = false
        if fromBackground {
            codeSeekingSince = Date()
            // One left over a suspension can be dead without saying so. With somebody in, it proved itself.
            if codeListener != nil, !session.followers.contains(where: \.isByCode) {
                codeListener?.stop()
                codeListener = nil
                startCodeListener()
            }
        }
        switch connectionState {
        case .disconnected:
            autoConnectIfReady()
        case .connected:
            if fromBackground { checkConnectionHealth() }
        case .connecting, .reconnecting:
            // Control Center closed: Airplane Mode may have just been switched off there, and the app never went to the
            // background. Only with a link lost: at launch this comes right after the first browse. (6.12.0)
            let radioMayBeBack = connectionState == .reconnecting && !hasViewerConnection
            guard fromBackground || radioMayBeBack, !isPairing else { return }
            switch currentRole {
            case .master:
                lifecycle("Master: back from the background, listening afresh")
                startListening()
            case .viewer:
                lifecycle("Viewer: back \(fromBackground ? "from the background" : "in front"), looking afresh")
                viewerFailedAttempts = 0
                connectToPairedDevice()
            case .none:
                break
            }
        case .pairing:
            break
        }
    }

    /// Why a connection went by itself, for the log: fixed text, never a device name. (What the session ends
    /// is a `CompanionFollowerEnd`.)
    enum LinkEnd: Equatable {
        /// Nothing heard from the peer for that many seconds.
        case silence(Int)
        /// Viewer: a new connection that never heard from the iPad (`firstFrameLimit`).
        case noFirstFrame
        case sendFailing
        /// The connection's receive loop ended (closed, cancelled or failed).
        case receiveEnded
        /// The connection said it failed (6.2.0).
        case connectionFailed

        var text: String {
            switch self {
            case .silence(let seconds): return "nothing heard for \(seconds) s"
            case .noFirstFrame: return "the iPad never answered"
            case .sendFailing: return "sends failing"
            case .receiveEnded: return "the connection closed"
            case .connectionFailed: return "the connection failed"
            }
        }
    }

    /// A link ended without the user asking: the viewer reconnects; on the master that follower goes, and
    /// only once nobody is left does it listen afresh (`followerEnded`).
    ///
    /// Internal for the tests. A teardown from a connection already superseded (by a newer connection,
    /// a Disconnect, a pairing) is ignored, or a stale receive loop ending would clobber the live
    /// connection's state and spawn a duplicate reconnect. (PR-15)
    func handleDisconnection(generation: Int, reason: LinkEnd) {
        guard currentRole == .master ? session.isConnected(generation) : generation == connectionGeneration else {
            AppLog.companion.debugLine("Ignoring teardown from stale connection (gen \(generation))")
            return
        }
        if currentRole == .master {
            lifecycle("Master: a link is down, \(reason.text)")
            session.connectionLost(generation)
            return
        }

        cleanupConnection()

        if currentRole == .viewer && connectionState != .disconnected {
            // A connection that never heard from the iPad was no link: it keeps the grace it was made in,
            // if any, rather than start one, and the next try waits longer each time (`viewerRetryDelay`).
            // After a link, the first pause, 2 s. (6.2.0)
            let wasLink = viewerHeardFromIPad
            viewerHeardFromIPad = false
            viewerFailedAttempts = wasLink ? 1 : viewerFailedAttempts + 1
            // By code a search costs nothing to start again: at once after an unlock.
            let delay = wasLink && joinedCode != nil ? 0.3 : viewerRetryDelay()
            lifecycle("Viewer: link down, \(reason.text); looking for the iPad again in \(Int(delay)) s")
            // The dropped connection's frames, and its receive loop's own teardown, are stale from here,
            // and it is closed now (the next browse waits for it to end). Its frames still counted until
            // the next browse, two seconds later. (6.2.0)
            connectionGeneration += 1
            let retry = connectionGeneration
            browserTask?.cancel()
            // The Companion screen stays up, its "connection lost" banner on, while the phone looks
            // again: within the grace, the browse keeps `.reconnecting`, which the root shows it for.
            // (6.1.0)
            if wasLink { startViewerGrace() }
            connectionState = viewerLookingState()
            // Auto-reconnect, only while nothing newer happened. (PR-15)
            scheduleViewerRetry(after: delay, generation: retry)
        }
    }

    /// Master: nobody follows any more: wait for the next device. A new generation, so nothing pending from
    /// before starts a second listener.
    private func listenAgain() {
        cleanupConnection()
        connectionGeneration += 1
        let rearm = connectionGeneration
        connectionState = .connecting
        // Re-arm a FRESH listener. Keeping the old one running wedges it — after a drop it won't
        // accept the viewer's reconnect (observed on device: only an iPad app restart recovered).
        // startListening() cancels + recreates the listener, after a short pause: it is not cancelled
        // from inside its own teardown, a goodbye just queued still goes out, and the old publish has
        // a moment to go. (v4.1; the pause 6.1.0)
        lifecycle("Master: nobody follows, listening again")
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            guard self.connectionGeneration == rearm, self.currentRole == .master,
                  self.connectionState == .connecting else { return }
            self.startListening()
        }
    }

    private func cleanupConnection() {
        viewerOutbox?.close()
        viewerOutbox = nil
        leaderLink = nil
        pendingAuthorization = nil
        connectedDeviceName = nil
        stopConnectionHealthTimer()
        stopUpdates()
        // Reset the shared-GPS state on EVERY teardown (graceful or not), so a stale peer fix can't keep
        // the source election pinned to .peer, can't masquerade as a usable fix to the flight-start guard
        // (hasUsablePeerFix), and the viewer's background GPS provider isn't stranded. (shared-GPS)
        stopProvidingGPS()
        receivedPeerGPS = nil
        lastPeerGPSReceivedAt = nil
        effectiveGPSSource = .own
    }

    // MARK: - Who may follow (SEC-C40, 6.12.0)

    /// The pilot's answer about a device that asks to follow, or a change of mind about one that does. It
    /// counts for that device only, reconnections included; nothing for one that has gone. (S9-28)
    func answer(_ key: CompanionFollowerKey, _ answer: CompanionAnswer) {
        let name = session.followers.first { $0.key == key }?.name
        if session.answer(key, answer) {
            lifecycle("Master: the pilot answered: \(answer.text)", detail: name)
        } else {
            diag("Master: an answer for a device that has gone, or can't be given it, ignored")
        }
        refreshPendingAuthorization()
    }

    /// The device to ask the pilot about: the one waiting the longest, once its version is known (it decides
    /// what can be answered). One nothing can be granted to is not asked about; it is told why. In flight
    /// nobody is asked about here (`CompanionAskRule`): the device waits, and sees nothing.
    private func refreshPendingAuthorization() {
        let asksNow = appState.map {
            CompanionAskRule.asksAtOnce(isFlightActive: $0.isFlightActive, phase: $0.currentPhase)
        } ?? true
        let asking = !asksNow ? nil : session.followers
            .filter { $0.isAsking && $0.version != .unknown && ($0.canBeGuest || $0.canBeTrusted) }
            .filter { !setAside.contains($0.key) }
            .min { $0.waitingSince < $1.waitingSince }
            .map(CompanionAuthorizationRequest.init)
        if asking != pendingAuthorization { pendingAuthorization = asking }
    }

    /// The question went away without an answer (SwiftUI can drop a sheet it cannot present, or the screen
    /// under it went). The device still waits, so it is asked about again at the next health check.
    func authorizationPromptDismissed(_ request: CompanionAuthorizationRequest) {
        if pendingAuthorization == request { pendingAuthorization = nil }
    }

    /// The pilot closed the question: later. The device waits where the others are listed.
    func setAside(_ request: CompanionAuthorizationRequest) {
        setAside.insert(request.key)
        refreshPendingAuthorization()
    }

    /// "Answer" in Settings: the question the pilot closed, again.
    func askAgain(about key: CompanionFollowerKey) {
        setAside.remove(key)
        refreshPendingAuthorization()
    }

    /// The follower a paired device is, when it is connected.
    func follower(_ device: CompanionPairedDevice) -> CompanionFollower? {
        followers.first { follower in follower.identity.map { device.deviceIDs.contains($0.deviceID) } ?? false }
    }

    /// The devices answered about for this flight and not connected, in the paired list's names.
    private func refreshAwayDevices() {
        let connected = Set(session.followers.compactMap(\.identity?.deviceID))
        let roster = session.roster
        let away = (roster.guests.map { ($0.key, $0.value.access, $0.value.keep) }
            + roster.refused.map { ($0, CompanionLinkStatus.Access.refused, false) })
            .filter { !connected.contains($0.0) }
            .sorted { $0.0 < $1.0 }
            .map { id, access, keep in
                CompanionAwayDevice(deviceID: id, name: pairedDevices.first { $0.deviceIDs.contains(id) }?.displayName ?? flightCode?.admitted[id],
                                    access: access, keep: keep)
            }
        if away != awayDevices { awayDevices = away }
    }

    /// Follow flight starts and ends as they happen, not only when a device next connects: an answer
    /// for a flight that started and ended while the device was away must not carry into the next.
    private func watchFlight(of appState: AppState, token: Int) {
        guard token == flightWatchToken else { return }
        withObservationTracking {
            _ = appState.isFlightActive
        } onChange: { [weak self, weak appState] in
            Task { @MainActor in
                guard let self, let appState else { return }
                self.watchFlight(of: appState, token: token)
            }
        }
        let guests = Set(session.followers.filter(\.access.isGuest).map(\.key))
        session.followFlight()
        followFlightWithCode()
        keepToThisDevicesFlight(isRunning: appState.isFlightActive)
        // Let go with the flight, they wait like any device, and the pilot who has just parked isn't asked about each:
        // the next flight asks. They are in Settings meanwhile.
        if !appState.isFlightActive, !guests.isEmpty {
            setAside.formUnion(guests)
            refreshPendingAuthorization()
        }
    }

    /// A flight started here (the widget, a link) while following another device: that link ends, Companion
    /// mode stays on, and this device follows again once its own flight is over. (6.12.0)
    private func keepToThisDevicesFlight(isRunning: Bool) {
        guard isRunning != ownFlightRunning else { return }
        ownFlightRunning = isRunning
        setAside = []   // another flight, another answer
        if isRunning, currentRole == .viewer || joinedCode != nil {
            keep(joinedCode: nil)
            endSession()
            lifecycle("Viewer: a flight started on this device, no longer following")
        } else if !isRunning, deviceRole == .viewer {
            autoConnectIfReady()
        }
    }

    // MARK: - Message Sending

    /// Viewer: queue a message for the iPad.
    private func sendMessage(_ message: CompanionMessage) {
        viewerOutbox?.send(message)
    }

    // MARK: - Message Handling

    /// Handle one frame from the connection of `generation`. False, and the frame dropped, when that
    /// connection is over: the receive loop stops on false. (S9-28) False too after the peer's goodbye
    /// (`.disconnect`), whose connection is done. (6.1.0)
    @discardableResult
    func handleReceivedMessage(_ message: CompanionMessage, generation: Int) -> Bool {
        switch currentRole {
        case .master:
            return session.receive(message, on: generation)
        case .viewer where generation == connectionGeneration:
            return receiveFromLeader(message)
        case .viewer, .none:
            AppLog.companion.debugLine("Dropped a \(message.type.rawValue) frame from a superseded connection (gen \(generation))")
            return false
        }
    }

    /// Viewer: one frame from the iPad.
    private func receiveFromLeader(_ message: CompanionMessage) -> Bool {
        // Only what the device that runs the flight sends: a command or a position never comes from there.
        // (SEC11-12)
        guard CompanionFollowedLink.takes(message.type) else {
            AppLog.companion.debugLine("Viewer: dropped a \(message.type.rawValue) frame, not one the iPad sends")
            return true
        }
        lastReceivedAt = Date()   // any inbound traffic = the link is alive (connection-health watchdog)
        if !viewerHeardFromIPad, hasViewerConnection, message.type != .disconnect {
            // The iPad answers: the connection is a link now (`adoptViewerConnection`), and the phone is
            // back, the grace and the back-off over. (6.2.0)
            viewerHeardFromIPad = true
            viewerLinkLostAt = nil
            viewerFailedAttempts = 0
            codeSeekingSince = Date()
            connectionState = .connected
            lifecycle("Viewer: link up, the iPad answers", detail: connectedDeviceName)
        }
        switch message.type {
        case .flightData:
            if let flightData = try? JSONDecoder().decode(CompanionFlightData.self, from: message.payload) {
                let connection = connectionGeneration
                received(flightData)
                if connection != connectionGeneration { return false }   // turned away: this connection is over
            }

        case .flightPlanUpdate:
            if let snapshot = try? JSONDecoder().decode(CompanionFlightPlanSnapshot.self, from: message.payload) {
                lastFlightPlanSnapshot = snapshot
            }

        case .checklistUpdate:
            if let snapshot = try? JSONDecoder().decode(CompanionChecklistSnapshot.self, from: message.payload) {
                lastReceivedChecklist = snapshot
            }

        case .disconnect:
            viewerLinkEndedByIPad()
            lookAgainWithTheCode()
            return false   // stop reading the connection that said goodbye

        case .command, .peerGPS, .viewerHello, .unknown:
            break
        }
        return true
    }

    /// Viewer: the flight data, and with it what this device may do (`CompanionFollowedLink`).
    private func received(_ flightData: CompanionFlightData) {
        let status = CompanionFollowedLink(flightData)
        if status != leaderLink?.status {
            if status.access != leaderLink?.status?.access {
                lifecycle("Viewer: the iPad says \(status.access.rawValue)\(status.leaderIsOlder ? ", an older version" : "")")
            }
            leaderLink?.status = status
        }
        if status.access == .refused || status.access == .full { return wasTurnedAway(status.access) }
        if turnedAway != nil { turnedAway = nil }
        if let id = leaderLink?.identity.deviceID { closedTurnedAway[id] = nil }
        lastReceivedData = flightData
        keepPassengerRecord(flightData, access: status.access)
        guard status.access.follows else {
            // Not let in, or no longer: nothing of the flight stays on this screen.
            if lastFlightPlanSnapshot != nil { lastFlightPlanSnapshot = nil }
            if lastReceivedChecklist != nil { lastReceivedChecklist = nil }
            stopProvidingGPS()
            return
        }
        // When the master has no fix of its own, stream ours up so it can run the flight off our GPS; stop
        // once the master regains its own fix. The pilot's own device only. (shared-GPS; 6.12.0)
        if flightData.ownGPSAvailable || !status.mayLendPosition {
            stopProvidingGPS()
        } else {
            // The viewer isn't running its own flight, so its GPS may be idle — spin it up the
            // moment the master asks for a fix, otherwise there's nothing to share. (shared-GPS)
            ensureViewerLocationActive()
            sendPeerGPSIfAvailable()
        }
    }

    /// Viewer: what a guest's screen remembers of the flight while it runs, and shows once it is over. A guest who works
    /// has the pilot's pages; the record goes on, since the pilot can change that at any time. (6.12.0)
    private func keepPassengerRecord(_ flightData: CompanionFlightData, access: CompanionLinkStatus.Access) {
        if access.isGuest, flightData.isFlightActive {
            passengerLooks = access == .look
            if passengerClosing != nil { passengerClosing = nil }
            passengerRecord.add(flightData, plan: lastFlightPlanSnapshot, at: Date())
        } else {
            // The guests are let go with the flight: told that it ended, or it was abandoned, or this device was sent
            // away, and then nothing of it stays.
            if flightData.link?.over == true { flightEnded(summary: flightData.summary, review: flightData.review) }
            if passengerRecord != PassengerRecord() { passengerRecord = PassengerRecord() }
        }
    }

    /// Viewer: the leader says that the flight ended, again and again. The first time opens the closing screen; the
    /// next ones only bring what was missing, and nothing comes back once it was closed.
    private func flightEnded(summary: CompanionFlightSummary?, review: CompanionFlightReview?) {
        if let summary, summary.flightId == closedFlight { return }
        if passengerClosing != nil {
            if let summary, passengerClosing?.summary != summary { passengerClosing?.summary = summary }
            if let review, passengerClosing?.review != review { passengerClosing?.review = review }
            return
        }
        (passengerRecord.summary, passengerRecord.review) = (summary, review)
        passengerRecord.hasEnded = true
        closePassengerRecord()
    }

    /// The closing screen: a passenger's once the flight has landed, and any guest's who may keep it, the one who worked
    /// or came back late included. An abandoned flight has nothing to show.
    private func closePassengerRecord() {
        guard passengerRecord.summary != nil || (passengerRecord.isFlown && passengerLooks) else { return }
        passengerClosing = passengerRecord
    }

    /// Viewer: the closing screen, closed.
    func dismissPassengerClosing() {
        closedFlight = passengerClosing?.summary?.flightId ?? closedFlight
        passengerClosing = nil
        if lastReceivedData?.isFlightActive != true || connectionState == .disconnected { passengerRecord = PassengerRecord() }
    }

    /// Viewer: turned away. The other device closes after saying it; this one doesn't wait for a goodbye that may
    /// be lost, or it would look again at once, and be told again.
    private func wasTurnedAway(_ access: CompanionLinkStatus.Access) {
        if let leader = leaderLink?.identity, closedTurnedAway[leader.deviceID] != access || turnedAway?.isAsking == true {
            turnedAway = CompanionTurnedAway(deviceID: leader.deviceID, name: leader.name, access: access)
        }
        viewerLinkEndedByIPad()
    }

    /// "Try again" on the screen that says so.
    func askToFollowAgain() {
        guard turnedAway != nil else { return }
        turnedAway?.isAsking = true
        connectToPairedDevice()
    }

    /// Closed: back to this device's own screens, and quiet about it from now on.
    func closeTurnedAway() {
        guard let closed = turnedAway else { return }
        closedTurnedAway[closed.deviceID] = closed.access
        turnedAway = nil
        leaveCode()
    }

    /// Viewer: the iPad ended the link (Companion mode off or Disconnect there, its idle saving, a
    /// pairing, a Forget, "Not this flight"). The phone stops, and comes back when it is used: its app back
    /// in the foreground, Companion mode turned on, its Companion screen. Its browse and connection end here
    /// too, rather than stay open under the next one. (6.1.0)
    private func viewerLinkEndedByIPad() {
        connectionGeneration += 1   // the connection's own teardown is stale from here
        cleanupConnection()
        viewerLinkLostAt = nil
        endViewerRetries()
        browserTask?.cancel()   // kept: the next browse waits for it to end
        connectionState = .disconnected
        lifecycle("Viewer: link down, the iPad ended it; waiting to be used again")
    }

    /// What a command does on the master once it is allowed: the iPad's own action, as a tap there
    /// would do it. Apart from the checks above, so the debug viewer scene and the tests run exactly
    /// this. (v6.0 review, decision 2) `airports`: this iPad's store, for a field the phone diverts to.
    /// `radio`: the Cockpit's, for the phone's switch (6.4.3).
    static func apply(_ command: CompanionCommand, appState: AppState?, flightPlanManager: FlightPlanManager,
                      airports: AirportDataService? = nil, radio: CockpitRadio? = nil) {
        switch command {
        case .recordATO(let waypointIndex):
            flightPlanManager.recordATO(forWaypointAt: waypointIndex)

        case .updateGroundSpeed(let waypointIndex, let newGS):
            // A speed from the wire goes into the leg calculation: an impossible one is refused, as
            // the iPad's own waypoint editor refuses it.
            guard CompanionWireLimits.groundSpeedKnots.contains(newGS),
                  var plan = flightPlanManager.activeFlightPlan,
                  plan.waypoints.indices.contains(waypointIndex) else { return }
            plan.waypoints[waypointIndex].plannedGroundSpeed = newGS
            plan.calculateRouteData()
            flightPlanManager.updateFlightPlan(plan)

        case .advanceWaypoint:
            flightPlanManager.advanceToNextWaypoint()

        case .goToPreviousWaypoint:
            flightPlanManager.goToPreviousWaypoint()

        case .startChronometer:
            flightPlanManager.startChronometer()

        case .resetChronometer:
            flightPlanManager.resetChronometer()

        case .ping:
            break

        // Companion v2 — synced checklist: drive the iPad's shared checklist from the iPhone. The iPad
        // stays the source of truth; these mirror exactly what tapping on the iPad would do.
        case .advanceChecklistItem:
            if let appState {
                // Mirror FlightView.handleChecklistTap: on the LAST item, mark the phase complete
                // (so the viewer's NEXT button lights up); otherwise step to the next item. Using
                // only advanceHighlightedItem here meant tapping the last item was a no-op. (item 1b)
                let learning = appState.effectiveLearningMode
                let visibleCount = appState.activeChecklist.visibleItemCount(for: appState.currentPhase, learningMode: learning)
                let currentIndex = appState.getHighlightedItem(for: appState.currentPhase)
                if currentIndex >= visibleCount - 1 {
                    appState.markLastItemComplete(learningMode: learning)
                } else {
                    appState.advanceHighlightedItem(learningMode: learning)
                }
            }

        case .nextChecklistPhase:
            appState?.nextPhase()

        case .previousChecklistPhase:
            appState?.previousPhase()

        // NEXT, only out of the phase it was tapped in. (6.12.0)
        case .nextPhase(let phaseRawValue):
            guard let appState, appState.isFlightActive, appState.currentPhase.rawValue == phaseRawValue else { return }
            appState.nextPhase()

        // The phase list's pick: the Cockpit's own jump. The checks it passes were done only if the pilot said so;
        // whatever else the follower says, they are deferred, so none is lost. (6.12.0)
        case .jumpToPhase(let phaseRawValue, let openItems):
            guard let appState, appState.isFlightActive, let target = ChecklistPhase(rawValue: phaseRawValue),
                  target != appState.currentPhase else { return }
            appState.goToPhase(target, skipped: openItems == CompanionJump.Answer.done.rawValue ? .alreadyDone : .deferred)

        case .revealHiddenItems:
            // Hold-to-reveal on the viewer reveals hidden items on BOTH devices (single source of truth
            // in AppState; the iPad's FlightView binds to it). (item 1c)
            appState?.hiddenItemsRevealed = true

        // The phone's DEFER and its deferred list do exactly what the iPad's do. (v6.0 review, decision 2)
        case .deferChecklistItem:
            appState?.deferHighlightedItem()

        // The same two, bound to the item the phone showed: nothing if the iPad has moved on. (review ST11-02)
        case .checkChecklistItem(let phaseRawValue, let index):
            guard let appState, appState.currentPhase.rawValue == phaseRawValue,
                  appState.getHighlightedItem(for: appState.currentPhase) == index else { return }
            apply(.advanceChecklistItem, appState: appState, flightPlanManager: flightPlanManager)

        case .deferChecklistItemAt(let phaseRawValue, let index):
            guard let appState, appState.currentPhase.rawValue == phaseRawValue,
                  appState.getHighlightedItem(for: appState.currentPhase) == index else { return }
            appState.deferHighlightedItem()

        case .checkDeferredItem(let phaseRawValue, let itemId):
            if let phase = ChecklistPhase(rawValue: phaseRawValue) {
                appState?.checkDeferredItem(itemId, in: phase)
            }

        case .checkInDeferredCheck(let phaseRawValue):
            if let phase = ChecklistPhase(rawValue: phaseRawValue) {
                appState?.checkItem(inDeferredCheck: phase)
            }

        case .deferInDeferredCheck(let phaseRawValue):
            if let phase = ChecklistPhase(rawValue: phaseRawValue) {
                appState?.deferItem(inDeferredCheck: phase)
            }

        case .toggleChecklistItem(let phaseRawValue, let itemId):
            guard let appState, appState.currentPhase.rawValue == phaseRawValue else { return }
            let items = appState.activeChecklist.visibleItems(for: appState.currentPhase,
                                                              learningMode: appState.effectiveLearningMode)
            if let index = items.firstIndex(where: { $0.id == itemId }) {
                appState.toggleItem(at: index)
            }

        // ✓ DONE on the phone: the current memory check, or one deferred whole, as the iPad's own. (6.1)
        case .confirmMemoryCheck(let phaseRawValue):
            guard let appState, let phase = ChecklistPhase(rawValue: phaseRawValue),
                  phase == appState.currentPhase || appState.deferredChecks.contains(phase) else { return }
            appState.confirmMemoryCheck(phase)

        case .undoMemoryCheck(let phaseRawValue):
            guard let appState, let confirmation = appState.memoryConfirmation,
                  confirmation.phase.rawValue == phaseRawValue else { return }
            appState.undoMemoryConfirmation(confirmation.id)

        // ✓ DONE · NEXT on the phone: the iPad's own one tap. Only on the check being flown, so a tap
        // arriving after the iPad moved on does nothing. (6.1)
        case .confirmMemoryCheckAndNext(let phaseRawValue):
            guard let appState, appState.currentPhase.rawValue == phaseRawValue else { return }
            appState.confirmMemoryCheckAndAdvance()

        // The slot's tap from the phone: only while the iPad's slot still names that check and does that
        // (a tap arriving after it changed does nothing). SHOW CHECKLIST is the phone's own mode. (6.1)
        case .checkSlotTap(let phaseRawValue, let action):
            guard let appState, appState.isFlightActive else { return }
            let slot = CockpitCheckSlot.slot(for: appState)
            guard slot.phase.rawValue == phaseRawValue, slot.action.rawValue == action,
                  slot.action != .showChecklist else { return }
            CockpitCheckSlot.perform(slot.action, appState: appState, onShowChecklist: {})

        // The landed card answered from the phone: that card only. (6.1, M4)
        case .answerLandedCard(let cardId, let answer):
            guard let appState, appState.landedCard?.id == cardId,
                  let answer = LandedAnswer(rawValue: answer) else { return }
            appState.answerLandedCard(answer)

        // Divert from the phone: what the iPad's Divert sheet does with the same field, in flight only.
        // (6.2.0)
        case .divert(let field):
            guard let appState, appState.isFlightActive else { return }
            CompanionDivert.apply(field, flightPlanManager: flightPlanManager, airports: airports)

        case .resumeRoute:
            guard let appState, appState.isFlightActive else { return }
            flightPlanManager.resumeRoute()

        // NEW CIRCUIT from the phone: only while the iPad offers it, so a tap arriving after the pilot went
        // on here does nothing. (6.3.0)
        case .newCircuit:
            guard let appState, appState.offersNewCircuit else { return }
            appState.startNewCircuit()

        // NEXT tapped on the phone: the iPad's own tap, while its NEXT is still that frequency; its UNDO, of
        // that switch only. (6.4.3)
        case .switchRadio(let frequency):
            guard let appState, appState.isFlightActive else { return }
            radio?.tapNext(fromPhone: frequency)

        case .undoRadioSwitch(let frequency):
            radio?.undoPhoneSwitch(frequency)
        }
    }


    // MARK: - Data Creation Helpers

    private static let sortedKeysEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()


    /// The snapshot itself, apart from the connection, so the SA-26 redaction can be tested against a
    /// real checklist.
    static func checklistSnapshot(of appState: AppState, mayStreamItemText: Bool,
                                  shownByPro: Bool = false) -> CompanionChecklistSnapshot {
        let phase = appState.currentPhase
        // Effective learning mode includes a hold-to-reveal, so revealing on either device streams the
        // hidden items to the viewer (and vice-versa). (companion v2 — hidden-content parity)
        let learning = appState.effectiveLearningMode
        let visible = appState.activeChecklist.visibleItems(for: phase, learningMode: learning)

        // SA-26: the actual challenge/response text only when it may go (`CompanionTextRule`). The viewer
        // still gets the phase title, progress counters and highlight, so the second-screen layout is
        // intact; only the words are withheld.
        //
        // Defence in depth, NOT a server gap: the paid content is legitimately on the paying
        // device, which is the one deciding.
        let items = mayStreamItemText
            ? visible.map {
                CompanionChecklistItem(id: $0.id, challenge: $0.challenge, response: $0.response, isHeader: $0.isHeader)
            }
            : []
        let visibleCount = appState.activeChecklist.visibleItemCount(for: phase, learningMode: learning)
        let highlighted = appState.getHighlightedItem(for: phase)
        // How many memorizable items are still hidden (0 once revealed/learning mode) — drives the
        // viewer's "Hidden Checklist Content" placeholder, mirroring the iPad.
        let hiddenCount = max(0, appState.activeChecklist.items(for: phase).count - visible.count)
        return CompanionChecklistSnapshot(
            phaseTitle: phase.title,
            phaseRawValue: phase.rawValue,
            highlightedIndex: highlighted,
            visibleCount: visibleCount,
            completedCount: min(highlighted, visibleCount),
            items: items,
            hiddenItemCount: hiddenCount,
            // Withheld like the items: an item's id is built from its challenge text
            // ("3.I.Fuel selector"), so the ids alone would hand an unentitled viewer the challenges
            // of every deferred item. The count carries no text and always goes. (v6.0 review, security)
            deferredItemIds: mayStreamItemText ? (appState.deferredItems[phase] ?? []) : [],
            deferredItemCount: appState.deferredItemCount,
            // The list the viewer checks from, with the same SA-26 gate as the items.
            deferredGroups: mayStreamItemText ? appState.deferredChecklist.map { group in
                CompanionDeferredGroup(
                    phaseRawValue: group.phase.rawValue, phaseTitle: group.phase.title,
                    items: group.items.map {
                        CompanionChecklistItem(id: $0.id, challenge: $0.challenge, response: $0.response, isHeader: $0.isHeader)
                    })
            } : [],
            openItemCount: appState.openItems(in: phase).count,
            supportsDefer: true,
            deferredChecks: appState.deferredCheckList.map { check in
                CompanionDeferredCheck(
                    phaseRawValue: check.phase.rawValue, phaseTitle: check.phase.title,
                    remaining: check.remaining, total: check.total,
                    items: mayStreamItemText ? appState.checkItems(check.phase).map {
                        CompanionChecklistItem(id: $0.id, challenge: $0.challenge, response: $0.response, isHeader: $0.isHeader)
                    } : [],
                    highlightedIndex: appState.getHighlightedItem(for: check.phase),
                    deferredItemIds: mayStreamItemText ? (appState.deferredItems[check.phase] ?? []) : [],
                    fromMemory: appState.isMemoryCheck(check.phase, learningMode: appState.settings.learningMode))
            },
            memoryCheck: appState.isMemoryCheck(phase),
            memoryCheckDone: appState.isMemoryCheck(phase) && appState.currentCheckIsDone,
            supportsMemoryConfirm: true,
            memoryCheckNextRawValue: appState.memoryConfirmationMovesTo?.rawValue,
            // The slot and the landed card, drawn on the phone as here. No checklist text in either:
            // check names, counts and times only. (6.1, cues)
            // Sorted keys: JSONEncoder's key order changes from one encode to the next, so the same slot
            // gave different bytes, and every snapshot in flight looked changed. (6.1.0)
            checkSlotData: appState.isFlightActive ? try? Self.sortedKeysEncoder.encode(CockpitCheckSlot.slot(for: appState)) : nil,
            landedCard: appState.landedCard.map {
                CompanionLandedCard(id: $0.id, aerodrome: $0.aerodrome, touchdown: $0.touchdown,
                                    landingCheckSettled: appState.landingCheckSettled)
            },
            supportsFlightCues: true,
            offersNewCircuit: appState.offersNewCircuit,
            supportsItemBoundCheck: true,
            phaseList: CompanionPhaseList(
                statuses: ChecklistPhase.allCases.map { appState.getPhaseStatus($0).rawValue },
                undone: appState.phasesToCheck.map(\.rawValue),
                leavingUntouched: appState.checkIsUntouched(phase), asks: appState.settings.stepByStepHighlighting),
            shownByPro: shownByPro)
    }


    private func createCompanionFlightData(appState: AppState, locationManager: LocationManager, flightPlanManager: FlightPlanManager) -> CompanionFlightData {
        let location = locationManager.currentLocation

        return CompanionFlightData(
            isFlightActive: appState.isFlightActive,
            currentPhase: appState.currentPhase.shortTitle,
            currentPhaseRawValue: appState.currentPhase.rawValue,
            isCircuitMode: appState.isCircuitMode,
            engineStartTime: appState.engineStartTime,
            lineUpTime: appState.lineUpTime,
            landingTime: appState.landingTime,
            alwaysUseUTC: appState.settings.alwaysUseUTC,
            latitude: location?.coordinate.latitude,
            longitude: location?.coordinate.longitude,
            speedMPS: location?.speed ?? 0 >= 0 ? location?.speed : nil,
            altitudeFeet: location != nil ? location!.altitude * 3.28084 : nil,
            courseDegrees: location?.course ?? 0 >= 0 ? location?.course : nil,
            // As the iPad's strip shows it: a flight not recording is lost, whatever the signal. (6.3.0)
            gpsSignalStatus: StripReading.gpsStatus(isFlightActive: appState.isFlightActive,
                                                    isTracking: locationManager.isTracking,
                                                    signal: locationManager.gpsSignalStatus).description,
            // Whether the master has its OWN (real device) fix — drives the viewer's decision to source
            // GPS. Reads own-fix liveness, NOT `currentLocation`, which may already hold a borrowed peer
            // fix; otherwise borrowing would mark the master "has GPS" and stop the feed it depends on. (shared-GPS)
            ownGPSAvailable: locationManager.ownFixIsLive,
            gpsSource: effectiveGPSSource.rawValue,
            // The master's resolved cockpit theme, so the viewer renders the SAME day/sunlight/night
            // styling as the iPad rather than its own device theme. (companion v2 — theme parity)
            // Resolve against the DEVICE's real appearance (published from AppRootView) so the viewer
            // mirrors what the iPad displays. The window trait is force-dark, which made `.auto` always
            // stream night. (companion v2 — theme default fix)
            // `screenBrightness` matters here too: without it the parameter defaults to 0, the sunlight
            // boost never engages, and a master iPad on the high-contrast palette streamed `.day` to
            // the companion — two screens side by side disagreeing. (review, missed caller)
            cockpitThemeMode: appState.settings.cockpitThemeMode(systemIsDark: appState.deviceIsDark,
                                                                 screenBrightness: Double(UIScreen.main.brightness)).rawValue,
            currentWaypointIndex: flightPlanManager.activeFlightPlan?.currentWaypointIndex ?? 0,
            chronometerStartTime: flightPlanManager.activeFlightPlan?.chronometerStartTime,
            chronometerElapsed: flightPlanManager.chronometerElapsed,
            // The route's aircraft, or the flight's own: with no route a follower read "---".
            aircraftRegistration: [flightPlanManager.activeFlightPlan?.aircraftRegistration, appState.currentFlight?.aircraftRegistration]
                .compactMap { $0 }.first { !$0.isEmpty } ?? "",
            aircraftType: [flightPlanManager.activeFlightPlan?.aircraftModelName, appState.currentFlight?.aircraftType]
                .compactMap { $0 }.first { !$0.isEmpty } ?? "",
            timestamp: Date(),
            // The Cockpit's NOW and NEXT, the phone's NOW line. (6.2.0)
            nowFrequency: cockpitRadio?.now.map(CompanionFrequency.init),
            nextFrequency: cockpitRadio?.next.map(CompanionFrequency.init),
            // A tap on the phone's NEXT switches. (6.4.3)
            radioSwitch: cockpitRadio?.onTimeline == true ? true : nil
        )
    }

    // MARK: - Shared GPS (v4.1)

    /// Viewer: make sure our own GPS is delivering fixes so we have something to stream to a GPS-less
    /// master. The viewer isn't running a flight, so its location is otherwise idle. Starts a dedicated
    /// background-capable provider session (requests Always) so the feed can survive the viewer being
    /// backgrounded — best-effort, since the Wi-Fi Aware link itself may suspend. Idempotent. (shared-GPS)
    private func ensureViewerLocationActive() {
        locationManager?.startSharedGPSProvider()
    }

    /// Viewer: we no longer need to source GPS for the master (it regained its own fix, or we
    /// disconnected). Stop streaming and release the provider session. (shared-GPS)
    private func stopProvidingGPS() {
        isProvidingGPS = false
        locationManager?.stopSharedGPSProvider()
    }

    /// Viewer: stream this device's current fix up to the master, if it's usable. (shared-GPS)
    ///
    /// Only a fix from the satellites (`LocationManager.isSatelliteFix`): the master shows a borrowed fix
    /// as a good signal, so a Wi-Fi position sent from a phone indoors would turn a GPS-less iPad green.
    /// (6.1.1, Wi-Fi iPads)
    private func sendPeerGPSIfAvailable() {
        guard hasViewerConnection, connectionState == .connected,
              let loc = locationManager?.currentLocation, LocationManager.isSatelliteFix(loc) else { return }
        let accuracy = loc.horizontalAccuracy
        guard gpsElection.isValid(accuracy: accuracy, age: Date().timeIntervalSince(loc.timestamp)) else { return }
        let gps = CompanionPeerGPS(
            latitude: loc.coordinate.latitude,
            longitude: loc.coordinate.longitude,
            speedMPS: loc.speed >= 0 ? loc.speed : nil,
            altitudeMeters: loc.altitude,
            courseDegrees: loc.course >= 0 ? loc.course : nil,
            horizontalAccuracy: accuracy,
            signalStatus: locationManager?.gpsSignalStatus.description ?? "unknown",
            timestamp: loc.timestamp
        )
        guard let payload = try? JSONEncoder().encode(gps) else { return }
        sendMessage(CompanionMessage(type: .peerGPS, payload: payload))
        isProvidingGPS = true
    }

    /// Master: re-elect which GPS feeds the flight (own preferred, peer as fallback). (shared-GPS)
    private func updateEffectiveGPSSource() {
        // Assigned on change only: it was set at each 1 Hz tick of the stream, and five views observe the manager. (6.10.0)
        guard currentRole == .master else {
            if effectiveGPSSource != .own { effectiveGPSSource = .own }
            return
        }
        let now = Date()
        // Own validity reads own-fix LIVENESS, never `currentLocation` — once we borrow, currentLocation
        // holds the peer fix and would masquerade as "own", pinning the election to .own and starving the
        // very feed we depend on. `ownFixIsLive` reflects real device fixes only. (shared-GPS)
        let ownValid = locationManager?.ownFixIsLive ?? false
        // Peer freshness is judged by local receive time, not the peer's embedded timestamp (its clock). (shared-GPS)
        // SA-10: isPeerFixValid also checks the fix's GEOMETRY. Accuracy and age alone would let a
        // peer pair a plausible 10 m accuracy with an out-of-range or non-finite coordinate and be
        // elected, after which effectiveLocation builds a CLLocation straight from the wire values.
        let peerValid = gpsElection.isPeerFixValid(receivedPeerGPS,
                                                   age: lastPeerGPSReceivedAt.map { now.timeIntervalSince($0) })
        let elected = gpsElection.elect(ownValid: ownValid, peerValid: peerValid)
        if elected != effectiveGPSSource { effectiveGPSSource = elected }
    }

    /// True when a connected companion is currently supplying a usable fix this device could borrow —
    /// i.e. we are the master and hold a fresh, accurate peer fix. Lets the flight-start guard allow a
    /// GPS-less device (e.g. a Wi-Fi iPad) to launch off the companion's GPS. (shared-GPS)
    var hasUsablePeerFix: Bool {
        guard currentRole == .master, connectionState == .connected,
              let at = lastPeerGPSReceivedAt else { return false }
        // SA-10: this gates whether a GPS-less device may START a flight off the peer, so it must
        // apply the same geometry check as the election.
        return gpsElection.isPeerFixValid(receivedPeerGPS, age: Date().timeIntervalSince(at))
    }

    /// The location the flight owner should record/navigate from: its own fix, or a borrowed peer fix
    /// when its own GPS is unavailable. nil when neither is usable. Consumed by the flight pipeline in a
    /// later increment. (shared-GPS)
    var effectiveLocation: CLLocation? {
        switch effectiveGPSSource {
        case .own:
            return locationManager?.currentLocation
        case .peer:
            guard let p = receivedPeerGPS else { return nil }
            return CLLocation(
                coordinate: CLLocationCoordinate2D(latitude: p.latitude, longitude: p.longitude),
                altitude: p.altitudeMeters ?? 0,
                horizontalAccuracy: p.horizontalAccuracy,
                verticalAccuracy: -1,
                course: p.courseDegrees ?? -1,
                speed: p.speedMPS ?? -1,
                timestamp: p.timestamp
            )
        case .none:
            return nil
        }
    }

    /// The active plan as the phone gets it. Internal and static: the tests check the phone's DEST
    /// line against the iPad's through it.
    static func flightPlanSnapshot(of plan: FlightPlan) -> CompanionFlightPlanSnapshot {
        let waypoints = plan.waypoints.map { wp in
            CompanionWaypoint(
                id: wp.id,
                name: wp.name,
                latitude: wp.latitude,
                longitude: wp.longitude,
                altitude: wp.altitude,
                frequency: wp.frequency,
                magneticCourse: wp.magneticCourse,
                distance: wp.distance,
                plannedGroundSpeed: wp.plannedGroundSpeed,
                estimatedElapsedTime: wp.estimatedElapsedTime,
                legEETExtra: wp.legEETExtra,
                cumulativeEET: wp.cumulativeEET,
                estimatedTimeOver: wp.estimatedTimeOver,
                actualTimeOver: wp.actualTimeOver,
                remarks: wp.remarks
            )
        }

        let totalDistance = plan.waypoints.compactMap(\.distance).reduce(0, +)
        let totalEET = plan.waypoints.last?.cumulativeEET ?? 0

        return CompanionFlightPlanSnapshot(
            planId: plan.id,
            planName: plan.name,
            waypoints: waypoints,
            currentWaypointIndex: plan.currentWaypointIndex,
            totalDistance: totalDistance,
            totalEET: totalEET,
            plannedDepartureTime: plan.plannedDepartureTime,
            chronometerStartTime: plan.chronometerStartTime,
            diversion: plan.diversion.map { field in
                CompanionWaypoint(id: plan.id, name: field.ident, latitude: field.latitude,
                                  longitude: field.longitude, altitude: field.elevationFeet,
                                  frequency: field.frequency, magneticCourse: nil, distance: nil,
                                  plannedGroundSpeed: nil, estimatedElapsedTime: nil, legEETExtra: nil,
                                  cumulativeEET: nil, estimatedTimeOver: nil, actualTimeOver: nil,
                                  remarks: field.name)
            },
            supportsDivert: true
        )
    }
}

// MARK: - GPSSignalStatus Description

extension GPSSignalStatus: CustomStringConvertible {
    var description: String {
        switch self {
        case .good: return "good"
        case .degraded: return "degraded"
        case .lost: return "lost"
        }
    }
}

// MARK: - The Cockpit's radio on the wire (6.2.0)

extension CompanionFrequency {
    /// NOW or NEXT as the Cockpit's radio has it.
    init(_ item: PhaseFrequency) {
        self.init(station: item.stationWithNote, frequency: item.freq, listen: item.listen ? true : nil,
                  due: item.due ? true : nil, dueLeft: item.due ? item.dueLeft : nil)
    }
}

// MARK: - The leader's session, and this app (6.12.0)

extension CompanionConnectivityManager: CompanionLeaderHost {
    /// The flight in progress, as the pilot's answers count flights.
    var currentFlightID: UUID? {
        guard let appState, appState.isFlightActive else { return nil }
        return appState.currentFlight?.id
    }

    func flightWasFlown(_ id: UUID) -> Bool { appState?.flights.contains { $0.id == id } ?? false }

    func companionSummary(of id: UUID) -> CompanionFlightSummary? {
        appState?.flights.first { $0.id == id }.map(CompanionFlightSummary.init(flight:))
    }

    func companionReview(of id: UUID, withLine: Bool) -> CompanionFlightReview? {
        guard let flight = appState?.flights.first(where: { $0.id == id }) else { return nil }
        // Worked out from thousands of points and sent every two seconds: once for each state of the flight.
        if lastReview?.flight != id || lastReview?.modifiedAt != flight.modifiedAt {
            lastReview = (id, flight.modifiedAt, CompanionFlightReview(flight: flight))
        }
        var review = lastReview?.review
        if !withLine { review?.line = nil }
        return review
    }

    func companionFlightData() -> CompanionFlightData? {
        guard let appState, let locationManager, let flightPlanManager else { return nil }
        return createCompanionFlightData(appState: appState, locationManager: locationManager,
                                         flightPlanManager: flightPlanManager)
    }

    func companionPlan() -> CompanionFlightPlanSnapshot? {
        flightPlanManager?.activeFlightPlan.map(Self.flightPlanSnapshot)
    }

    func companionChecklist(for access: CompanionLinkStatus.Access) -> CompanionChecklistSnapshot? {
        guard let appState else { return nil }
        let mayStream = CompanionTextRule.streams(to: access, leaderIsEntitled: entitlementProvider?() ?? false,
                                                  isPremium: appState.activeAircraftIsPremium,
                                                  isFlightActive: appState.isFlightActive)
        return Self.checklistSnapshot(
            of: appState, mayStreamItemText: mayStream,
            shownByPro: CompanionTextRule.saysWhosePro(to: access, isPremium: appState.activeAircraftIsPremium, streams: mayStream))
    }

    func isOwnDevice(_ deviceID: UInt64) -> Bool { alwaysAllowedDevices.contains(deviceID) }
    func makeOwnDevice(_ deviceID: UInt64) { alwaysAllowedDevices.allow(deviceID) }

    func perform(_ command: CompanionCommand, from follower: CompanionFollower) {
        guard let flightPlanManager else { return }
        // A memory check shown on the phone as a list (6.1.0 device check): one way that happens is a
        // hold on the phone's hidden-items placeholder, which reveals on both devices until the next
        // check. Logged, so a capture can tell it from a lost update.
        if case .revealHiddenItems = command {
            lifecycle("Master: a follower revealed the hidden items of the current check", detail: follower.name)
        }
        Self.apply(command, appState: appState, flightPlanManager: flightPlanManager,
                   airports: airportDataService, radio: cockpitRadio)
    }

    /// Feed the borrowed fix into the flight pipeline the moment it lands (once per received fix), but only
    /// while the peer is elected. `injectCompanionLocation` does nothing if our own GPS is live. (shared-GPS)
    func companionFixArrived() {
        takeFreshestFix()
        updateEffectiveGPSSource()
        if effectiveGPSSource == .peer, let borrowed = effectiveLocation {
            locationManager?.injectCompanionLocation(borrowed)
        }
    }

    /// The freshest position among the pilot's own devices; none once the device that sent it has gone.
    private func takeFreshestFix() {
        let freshest = session.freshestFix
        guard freshest?.receivedAt != lastPeerGPSReceivedAt else { return }
        receivedPeerGPS = freshest?.fix
        lastPeerGPSReceivedAt = freshest?.receivedAt
        borrowedFromAnIPad = freshest?.device == "pad"
    }

    func followersChanged() {
        if followers != session.followers { followers = session.followers }
        let names = followers.map { $0.name ?? L10n.Companion.companionDevice }
        let shown = names.isEmpty ? nil : names.formatted(.list(type: .and))
        if connectedDeviceName != shown { connectedDeviceName = shown }
        takeFreshestFix()
        refreshAwayDevices()
        refreshPendingAuthorization()
    }

    /// The pilot's answers are kept with the flight they were given for, so a relaunch in flight finds them.
    func answersChanged(_ roster: CompanionFlightRoster) {
        if let flightID = roster.flightID, flightID == currentFlightID {
            appState?.keepCompanionAllowances(roster.allowances)
        }
        refreshAwayDevices()
    }

    /// One follower less. The others keep their links and the listener that made them: starting another
    /// would cancel the task every accepted connection runs in. (SEC11-01)
    func followerEnded(_ follower: CompanionFollower, reason: CompanionFollowerEnd, remaining: Int) {
        lifecycle("Master: a follower is gone, \(reason.text); \(remaining) still connected", detail: follower.name)
        if remaining == 0 { listenAgain() }
    }
}

extension CompanionFollowerEnd {
    /// For the log: fixed text, never a device name.
    var text: String {
        switch self {
        case .left: return "it left"
        case .silence(let seconds): return "nothing heard for \(seconds) s"
        case .idle(let minutes): return "idle \(minutes) min with no flight"
        case .refused: return "not this flight"
        case .forgotten: return "the device was forgotten"
        case .flooding: return "it sent too much"
        case .madeWay: return "it made way for a device already let in"
        case .connectionLost: return "its connection went"
        case .codeOver: return "the code is over"
        }
    }
}

private extension CompanionAnswer {
    /// For the log: fixed text.
    var text: String {
        switch self {
        case .look: return "a guest who looks, for this flight"
        case .work: return "a guest who works, for this flight"
        case .own: return "the pilot's own device"
        case .notThisFlight: return "not this flight"
        }
    }
}
