import Foundation

// Flying together, apart from the radio. (6.12.0)
//
// The device that runs the flight leads; up to three others follow. This file has the rules of that link:
// who may connect, what each follower receives, what each may send, and how long an answer holds. It knows
// nothing of Wi-Fi Aware: a connection is a `CompanionTransport`, so a leader and several followers can be
// wired together in a unit test, which the Simulator's missing Wi-Fi Aware would otherwise rule out.

// MARK: - The transport

/// One connection to a follower, as the session needs it. The real one is a Wi-Fi Aware connection with
/// its outbox; the tests' is a fake.
@MainActor
protocol CompanionTransport: AnyObject {
    /// Queue a message. Messages go out in the order they were sent.
    func send(_ message: CompanionMessage)
    /// Close the connection, what is queued going out first.
    func close()
}

/// Who a follower is, across its reconnections: the paired device, or the connection when Wi-Fi Aware won't
/// say which device it is. An answer is given to one of these, so it can never reach another device that
/// connected meanwhile, and still counts for the same device after a short drop.
enum CompanionFollowerKey: Hashable {
    case device(UInt64)
    case connection(Int)
}

// MARK: - Frames per second

/// The most a peer may send: 20 frames a second, 40 at once. A follower sends a ping and a hello every two
/// seconds, its position once a second, and the pilot's taps. Counted where the frames are read, before
/// they reach the main actor, so a peer that floods the link can't slow the Cockpit down.
struct CompanionFrameBudget {
    enum Verdict: Equatable {
        case pass
        case drop
        /// Over the budget for ten seconds: the peer is closed and stays out for the flight.
        case flooding
    }

    static let perSecond: Double = 20
    static let burst: Double = 40
    static let floodAfter: TimeInterval = 10
    /// A peer that dropped nothing for this long is back within its budget.
    static let calmAfter: TimeInterval = 2

    private var tokens = Self.burst
    private var last: TimeInterval?
    private var overSince: TimeInterval?
    private var lastDrop: TimeInterval = 0
    private(set) var dropped = 0

    /// One frame arrived at `now`, in seconds on any clock that only goes forward.
    mutating func take(at now: TimeInterval) -> Verdict {
        if let last { tokens = min(Self.burst, tokens + max(0, now - last) * Self.perSecond) }
        last = now
        if now - lastDrop > Self.calmAfter { overSince = nil }
        guard tokens < 1 else {
            tokens -= 1
            return .pass
        }
        dropped += 1
        lastDrop = now
        guard let overSince else {
            overSince = now
            return .drop
        }
        return now - overSince >= Self.floodAfter ? .flooding : .drop
    }
}

// MARK: - What each follower may send

/// Who may send a command. A follower's screen offers only what it may do; this is the check on the device
/// that runs the flight, which trusts no screen.
enum CompanionCommandRight {
    case anyone
    /// The pilot's own device, and a guest who works with the pilot.
    case work
    /// The pilot's own device only.
    case own

    func isGranted(to access: CompanionLinkStatus.Access) -> Bool {
        switch self {
        case .anyone: return true
        case .work: return access == .work || access == .own
        case .own: return access == .own
        }
    }
}

extension CompanionCommand {
    var right: CompanionCommandRight {
        switch self {
        case .ping:
            return .anyone
        case .advanceChecklistItem, .deferChecklistItem, .checkChecklistItem, .deferChecklistItemAt,
             .toggleChecklistItem, .checkDeferredItem, .checkInDeferredCheck, .deferInDeferredCheck,
             .confirmMemoryCheck, .undoMemoryCheck, .revealHiddenItems,
             .startChronometer, .recordATO:
            return .work
        case .checkSlotTap(_, let action):
            // The slot confirms a check, or goes on to the next one. Going on is a change of phase, which a
            // guest never makes. An action this build doesn't know counts as one.
            switch CheckSlot.Action(rawValue: action) {
            case .confirmFromMemory, .confirmFreda, .showChecklist: return .work
            case .advance, .advanceAndConfirm, .goToLanding, nil: return .own
            }
        case .confirmMemoryCheckAndNext, .nextChecklistPhase, .previousChecklistPhase, .newCircuit,
             .answerLandedCard, .divert, .resumeRoute, .switchRadio, .undoRadioSwitch, .resetChronometer,
             .advanceWaypoint, .goToPreviousWaypoint, .updateGroundSpeed, .jumpToPhase, .nextPhase:
            return .own
        }
    }
}

// MARK: - What each follower receives

/// Whether the checklist's words go to a follower. (SA-26, S9-30; 6.12.0)
///
/// Bundled aircraft: always, once the pilot said yes. A Pro aircraft: only from a device itself entitled to
/// them, the one thing it can check. The pilot's own device then gets them as before; a guest gets them
/// while the flight runs, no longer. What a follower says about its own subscription decides nothing.
enum CompanionTextRule {
    static func streams(to access: CompanionLinkStatus.Access, leaderIsEntitled: Bool, isPremium: Bool,
                        isFlightActive: Bool) -> Bool {
        guard access.follows else { return false }
        guard isPremium else { return true }
        return leaderIsEntitled && (access == .own || isFlightActive)
    }

    /// Whether a guest is told whose Pro shows them the words: on a Pro aircraft, when they get them. The pilot's own
    /// device isn't told what its owner knows.
    static func saysWhosePro(to access: CompanionLinkStatus.Access, isPremium: Bool, streams: Bool) -> Bool {
        access.isGuest && isPremium && streams
    }
}

extension CompanionChecklistSnapshot {
    /// The snapshot as a follower of that kind gets it. The pilot's own device: all of it. A guest: without
    /// what only the pilot answers (the landed card, NEW CIRCUIT, the phase list, the one tap that goes on to
    /// the next check). A guest who looks: the check in progress alone, no words of what was deferred.
    func limited(to access: CompanionLinkStatus.Access) -> CompanionChecklistSnapshot {
        guard access != .own else { return self }
        let looks = access != .work
        return CompanionChecklistSnapshot(
            phaseTitle: phaseTitle, phaseRawValue: phaseRawValue, highlightedIndex: highlightedIndex,
            visibleCount: visibleCount, completedCount: completedCount, items: items,
            hiddenItemCount: hiddenItemCount, deferredItemIds: deferredItemIds,
            deferredItemCount: deferredItemCount, deferredGroups: looks ? [] : deferredGroups,
            openItemCount: openItemCount, supportsDefer: supportsDefer,
            deferredChecks: looks ? deferredChecks.map(\.withoutWords) : deferredChecks,
            memoryCheck: memoryCheck, memoryCheckDone: memoryCheckDone,
            supportsMemoryConfirm: supportsMemoryConfirm, memoryCheckNextRawValue: nil,
            checkSlotData: checkSlotData, landedCard: nil, supportsFlightCues: supportsFlightCues,
            offersNewCircuit: false, supportsItemBoundCheck: supportsItemBoundCheck, shownByPro: shownByPro)
    }
}

private extension CompanionDeferredCheck {
    var withoutWords: CompanionDeferredCheck {
        CompanionDeferredCheck(phaseRawValue: phaseRawValue, phaseTitle: phaseTitle, remaining: remaining,
                               total: total, items: [], highlightedIndex: highlightedIndex, deferredItemIds: [],
                               fromMemory: fromMemory)
    }
}

// MARK: - The pilot's answers

/// What the pilot answers to a device that asks to follow.
enum CompanionAnswer: Equatable {
    /// A guest who looks, for this flight.
    case look(keep: Bool)
    /// A guest who works with the pilot, for this flight.
    case work(keep: Bool)
    /// "It's my own device": from now on, without asking.
    case own
    /// Not this flight, however often it comes back.
    case notThisFlight
}

/// When a device that asks may put its question on the pilot's screen: at once on the ground (no flight,
/// Preflight, At the Hangar), and in flight never: nothing comes up over the Cockpit, whoever is in range.
/// (t4 A)
enum CompanionAskRule {
    static func asksAtOnce(isFlightActive: Bool, phase: ChecklistPhase) -> Bool {
        !isFlightActive || phase == .preflight || phase == .hangar
    }
}

/// The pilot's answer about one device, as the flight's checkpoint keeps it: a relaunch in flight would
/// otherwise put every guest back to waiting, and let a device kept out ask again. No name in it: the paired
/// devices have it. The pilot's own devices aren't here, they are kept with this device's settings.
struct CompanionFlightAllowance: Codable, Equatable {
    enum Access: String, Codable { case look, work, refused }

    /// `WAPairedDevice.ID`, as text: JSON numbers above `Int64.max` don't survive every reader.
    let device: String
    let access: Access
    let keep: Bool

    init(device: UInt64, access: Access, keep: Bool = false) {
        self.device = String(device)
        self.access = access
        self.keep = keep
    }
}

/// The list as the checkpoint has it. An entry this build can't read is left out, so that device asks again:
/// it must never cost the flight its checkpoint.
struct CompanionFlightAllowances: Codable, Equatable {
    private struct Lossy: Decodable {
        let value: CompanionFlightAllowance?
        init(from decoder: Decoder) throws { value = try? CompanionFlightAllowance(from: decoder) }
    }

    var devices: [CompanionFlightAllowance]

    init(_ devices: [CompanionFlightAllowance]) { self.devices = devices }

    init(from decoder: Decoder) throws {
        devices = ((try? decoder.singleValueContainer().decode([Lossy].self)) ?? []).compactMap(\.value)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(devices)
    }
}

/// The guests let in for this flight, and the devices kept out of it. Given with no flight in progress, an
/// answer holds for the next flight started, and ends with that one.
struct CompanionFlightRoster: Equatable {
    struct Guest: Equatable {
        var works: Bool
        /// May keep the flight's logbook line.
        var keep: Bool
        /// Let in while it wasn't connected (after End, or from the checkpoint): it sees the flight once its
        /// hello says a version that can be a guest.
        var awaitsHello = false

        var access: CompanionLinkStatus.Access { works ? .work : .look }
    }

    private(set) var guests: [UInt64: Guest] = [:]
    private(set) var refused: Set<UInt64> = []
    /// The flight the answers belong to; nil while none was in progress since they were given.
    private(set) var flightID: UUID?

    init() {}

    /// From the checkpoint of `flightID`.
    init(_ allowances: CompanionFlightAllowances, flightID: UUID) {
        self.flightID = flightID
        for allowance in allowances.devices {
            guard let id = UInt64(allowance.device) else { continue }
            switch allowance.access {
            case .look, .work:
                guests[id] = Guest(works: allowance.access == .work, keep: allowance.keep, awaitsHello: true)
            case .refused:
                refused.insert(id)
            }
        }
    }

    /// For the checkpoint, in a fixed order.
    var allowances: CompanionFlightAllowances {
        CompanionFlightAllowances(
            guests.sorted { $0.key < $1.key }.map {
                CompanionFlightAllowance(device: $0.key, access: $0.value.works ? .work : .look, keep: $0.value.keep)
            } + refused.sorted().map { CompanionFlightAllowance(device: $0, access: .refused) })
    }

    func knows(_ deviceID: UInt64) -> Bool { guests[deviceID] != nil || refused.contains(deviceID) }

    /// Keep in step with the flight in progress (nil: none). True when the answers ended.
    @discardableResult
    mutating func follow(flightID current: UUID?) -> Bool {
        guard let flightID else {
            self.flightID = current   // given before a flight: they are this one's now
            return false
        }
        guard current != flightID else { return false }
        let hadAnswers = !guests.isEmpty || !refused.isEmpty
        guests = [:]
        refused = []
        self.flightID = current
        return hadAnswers
    }

    mutating func admit(_ deviceID: UInt64, as guest: Guest) {
        refused.remove(deviceID)
        guests[deviceID] = guest
    }

    mutating func refuse(_ deviceID: UInt64) {
        guests[deviceID] = nil
        refused.insert(deviceID)
    }

    /// Its hello came, and it can be a guest.
    mutating func heardHello(from deviceID: UInt64) {
        if guests[deviceID]?.awaitsHello == true { guests[deviceID]?.awaitsHello = false }
    }

    /// Back to no answer at all: the device became the pilot's own, or was forgotten.
    mutating func clear(_ deviceID: UInt64) {
        guests[deviceID] = nil
        refused.remove(deviceID)
    }
}

// MARK: - A follower, as the leader sees it

struct CompanionFollower: Identifiable, Equatable {
    enum Version: Equatable {
        /// Its hello hasn't come yet.
        case unknown
        /// Before 6.12.0: the pilot's own second screen, never a guest.
        case older
        case current
    }

    let key: CompanionFollowerKey
    /// Nil when Wi-Fi Aware won't say.
    let identity: CompanionPeerIdentity?
    var access: CompanionLinkStatus.Access
    var keep = false
    var version: Version = .unknown
    var app: String?
    /// "phone" or "pad", as the hello says.
    var device: String?
    /// Since when it has been asking, kept when it drops and comes back.
    var waitingSince: Date

    var id: CompanionFollowerKey { key }
    var name: String? { identity?.name }
    var isAsking: Bool { access == .waiting }

    /// The pilot can let it in as a guest: a current build. An older one can only be the pilot's own.
    var canBeGuest: Bool { version == .current }
    /// The pilot can let it work, or make it their own: only a device that can be recognised. One Wi-Fi Aware
    /// won't name may look, for this connection.
    var canBeTrusted: Bool { identity != nil }
    /// It scanned this flight's code, which says nothing of whose it is: a guest, never the pilot's own.
    var isByCode: Bool { identity?.isByCode == true }
}

/// Why a follower's connection ended.
enum CompanionFollowerEnd: Equatable {
    /// It said goodbye.
    case left
    case silence(Int)
    /// The code it came in with is over, with its flight.
    case codeOver
    case idle(minutes: Int)
    /// The pilot's "Not this flight", or End.
    case refused
    case forgotten
    /// Over the frame budget for ten seconds.
    case flooding
    /// It made way for a device the pilot had let in already.
    case madeWay
    /// The connection itself went: closed, failed, its sends failing.
    case connectionLost
}

// MARK: - What the session asks of the app

@MainActor
protocol CompanionLeaderHost: AnyObject {
    /// The flight in progress; nil when there is none.
    var currentFlightID: UUID? { get }
    /// The flight is in the logbook: ended, not abandoned.
    func flightWasFlown(_ id: UUID) -> Bool
    /// That flight as the logbook has it now, for a guest who may keep it.
    func companionSummary(of id: UUID) -> CompanionFlightSummary?
    /// The same flight in figures, with its line for a guest who may keep it.
    func companionReview(of id: UUID, withLine: Bool) -> CompanionFlightReview?
    /// The stream's content as it stands. The session adds what is each follower's own.
    func companionFlightData() -> CompanionFlightData?
    func companionPlan() -> CompanionFlightPlanSnapshot?
    /// The checklist for a follower of that kind, its words left out when they may not go.
    func companionChecklist(for access: CompanionLinkStatus.Access) -> CompanionChecklistSnapshot?
    /// The devices the pilot calls their own.
    func isOwnDevice(_ deviceID: UInt64) -> Bool
    func makeOwnDevice(_ deviceID: UInt64)
    /// A command this follower may send: do it.
    func perform(_ command: CompanionCommand, from follower: CompanionFollower)
    /// A follower's position came in and is now the freshest.
    func companionFixArrived()
    /// The list of followers changed, or one of them did.
    func followersChanged()
    /// The answers given for this flight changed, or ended.
    func answersChanged(_ roster: CompanionFlightRoster)
    /// A follower's connection ended; `remaining` are still connected.
    func followerEnded(_ follower: CompanionFollower, reason: CompanionFollowerEnd, remaining: Int)
}

// MARK: - The leader's session

/// The device that runs the flight, and the devices that follow it. One record per connection: nothing a
/// follower is allowed, was sent, or sent itself is shared with another. (6.12.0)
@MainActor
final class CompanionLeaderSession {
    /// The most followers at once. The system may take fewer.
    nonisolated static let mostFollowers = 3
    /// A link up this long with no flight is let go: the radio is kept busy for nothing.
    nonisolated static let idleLimit: TimeInterval = 600

    private struct Peer {
        let connection: Int
        let transport: any CompanionTransport
        var follower: CompanionFollower
        let connectedAt: Date
        var lastHeard: Date
        var idleSince: Date?
        var sentPlan: CompanionFlightPlanSnapshot?
        var planSentAt: Date?
        var sentChecklist: CompanionChecklistSnapshot?
        var checklistSentAt: Date?
        var withheldSentAt: Date?
        var fix: CompanionPeerGPS?
        var fixReceivedAt: Date?

        /// The stream starts afresh: what was sent under the last answer counts no more.
        mutating func forgetWhatWasSent() {
            (sentPlan, planSentAt, sentChecklist, checklistSentAt, withheldSentAt) = (nil, nil, nil, nil, nil)
        }
    }

    weak var host: (any CompanionLeaderHost)?
    /// This build's version, as followers are told.
    let app: String?
    let ceiling: Int
    private(set) var roster: CompanionFlightRoster {
        didSet { if roster != oldValue { host?.answersChanged(roster) } }
    }
    /// Frames dropped since the session started: of a type or a command that peer may not send.
    private(set) var droppedFrames = 0
    /// In the order they connected.
    private var peers: [Peer] = []

    /// The guests a flight's end let go, and until when they are told that it ended. By device: one that drops at that
    /// moment hears it when it is back.
    private var farewells: [CompanionFollowerKey: Farewell] = [:]
    private struct Farewell {
        let flight: UUID
        let until: Date
        /// The pilot had ticked "May keep the flight".
        let keep: Bool
    }
    /// As long as a link is held with no flight: the link has no resend, and a guest's phone may be in a pocket when the
    /// aircraft is parked. The next flight ends it.
    nonisolated static let farewellTime = idleLimit

    init(host: (any CompanionLeaderHost)? = nil, app: String?, ceiling: Int = CompanionLeaderSession.mostFollowers,
         roster: CompanionFlightRoster = CompanionFlightRoster()) {
        self.host = host
        self.app = app
        self.ceiling = min(max(1, ceiling), Self.mostFollowers)
        self.roster = roster
    }

    /// The answers of a flight restored from its checkpoint, before any device connects.
    func restore(_ allowances: CompanionFlightAllowances, flightID: UUID) {
        roster = CompanionFlightRoster(allowances, flightID: flightID)
    }

    var followers: [CompanionFollower] { peers.map(\.follower) }
    var isEmpty: Bool { peers.isEmpty }
    /// `ceiling` is the paired devices', the most Wi-Fi Aware connects on this device. Those who came in by code are on another
    /// link: they count towards the three only.
    func isFull(byCode: Bool = false) -> Bool {
        peers.count >= Self.mostFollowers || (!byCode && peers.filter { !$0.follower.isByCode }.count >= ceiling)
    }

    func isConnected(_ connection: Int) -> Bool { index(of: connection) != nil }
    func follower(on connection: Int) -> CompanionFollower? { index(of: connection).map { peers[$0].follower } }
    func transport(on connection: Int) -> (any CompanionTransport)? { index(of: connection).map { peers[$0].transport } }

    private func index(of connection: Int) -> Int? { peers.firstIndex { $0.connection == connection } }
    private func index(of key: CompanionFollowerKey) -> Int? { peers.firstIndex { $0.follower.key == key } }

    // MARK: Connecting

    /// A device connected. False when it is turned away: it was told why, and its connection closed.
    ///
    /// Nobody takes another device's place (SEC11-01): the one connection a new one replaces is the same
    /// device's own, left over from before a drop. When three are connected a fourth hears "full", unless
    /// the pilot had let it in already and one of the three is still waiting for an answer: that one makes
    /// way, or old pairings left on around a club's iPad could keep the pilot's own phone out.
    @discardableResult
    func open(connection: Int, identity: CompanionPeerIdentity?, transport: any CompanionTransport,
              now: Date = Date()) -> Bool {
        followFlight(now: now)
        let deviceID = identity?.deviceID
        if let deviceID, roster.refused.contains(deviceID) {
            turnAway(transport, .refused, now: now)
            return false
        }
        let key = deviceID.map(CompanionFollowerKey.device) ?? .connection(connection)
        var waitingSince = now
        if let old = index(of: key) {
            waitingSince = peers[old].follower.waitingSince
            peers.remove(at: old).transport.close()
        }
        let access = standingAccess(of: deviceID)
        let isLetIn = access.follows || deviceID.map { roster.guests[$0] != nil } == true
        if isFull(byCode: identity?.isByCode == true) {
            guard isLetIn, let waiting = longestWaiting else {
                turnAway(transport, .full, now: now)
                return false
            }
            end(at: waiting, reason: .madeWay, telling: .full, now: now)
        }
        var follower = CompanionFollower(key: key, identity: identity, access: access, waitingSince: waitingSince)
        follower.keep = deviceID.flatMap { roster.guests[$0]?.keep } ?? false
        peers.append(Peer(connection: connection, transport: transport, follower: follower, connectedAt: now,
                          lastHeard: now))
        stream(at: peers.count - 1, now: now)
        host?.followersChanged()
        return true
    }

    private var longestWaiting: Int? {
        peers.indices.filter { peers[$0].follower.isAsking }
            .min { peers[$0].follower.waitingSince < peers[$1].follower.waitingSince }
    }

    private func standingAccess(of deviceID: UInt64?) -> CompanionLinkStatus.Access {
        guard let deviceID else { return .waiting }
        if host?.isOwnDevice(deviceID) == true { return .own }
        guard let guest = roster.guests[deviceID], !guest.awaitsHello else { return .waiting }
        return guest.access
    }

    /// Say why, say goodbye (an older build stops retrying on that alone), and close.
    private func turnAway(_ transport: any CompanionTransport, _ access: CompanionLinkStatus.Access, now: Date) {
        send(CompanionFlightData.withheld(access, app: app, at: now), as: .flightData, on: transport)
        transport.send(CompanionMessage(type: .disconnect, payload: Data()))
        transport.close()
    }

    // MARK: Ending

    /// The connection went by itself.
    func connectionLost(_ connection: Int) {
        guard let index = index(of: connection) else { return }
        end(at: index, reason: .connectionLost, telling: nil, now: Date())
    }

    /// The peer sent more than its budget for ten seconds: out, for the flight.
    func flooded(_ connection: Int, now: Date = Date()) {
        guard let index = index(of: connection) else { return }
        if case .device(let id) = peers[index].follower.key { roster.refuse(id) }
        end(at: index, reason: .flooding, telling: .refused, now: now)
    }

    /// The pilot forgot these devices: their answers go, and their connections.
    func forget(_ deviceIDs: [UInt64], now: Date = Date()) {
        for id in deviceIDs {
            roster.clear(id)
            guard let index = index(of: .device(id)) else { continue }
            end(at: index, reason: .forgotten, telling: .refused, now: now)
        }
    }

    /// The flight's code is over: those who came in with it are told goodbye.
    func endByCode(now: Date = Date()) {
        while let index = peers.firstIndex(where: \.follower.isByCode) {
            end(at: index, reason: .codeOver, telling: nil, now: now)
        }
    }

    /// A device whose code no longer lets anybody in: told no, and closed.
    func decline(_ transport: any CompanionTransport, now: Date = Date()) { turnAway(transport, .refused, now: now) }

    /// Everyone is told goodbye: Companion mode off, a pairing.
    func endAll() {
        let all = peers
        peers = []
        for peer in all {
            peer.transport.send(CompanionMessage(type: .disconnect, payload: Data()))
            peer.transport.close()
        }
        if !all.isEmpty { host?.followersChanged() }
    }

    private func end(at index: Int, reason: CompanionFollowerEnd, telling access: CompanionLinkStatus.Access?,
                     now: Date) {
        let peer = peers.remove(at: index)
        if let access {
            turnAway(peer.transport, access, now: now)
        } else {
            switch reason {
            case .idle, .codeOver: peer.transport.send(CompanionMessage(type: .disconnect, payload: Data()))
            default: break
            }
            peer.transport.close()
        }
        host?.followersChanged()
        host?.followerEnded(peer.follower, reason: reason, remaining: peers.count)
    }

    // MARK: The pilot's answers

    /// Whether this answer can be given to that follower.
    static func isPossible(_ answer: CompanionAnswer, for follower: CompanionFollower) -> Bool {
        switch answer {
        case .look: return follower.canBeGuest
        case .work: return follower.canBeGuest && follower.canBeTrusted
        case .own: return follower.canBeTrusted && !follower.isByCode
        case .notThisFlight: return true
        }
    }

    /// The pilot's answer to a device that asks, or a change of mind about one that follows, or that was
    /// answered and isn't connected now. False when the device has gone, or can't be given that.
    @discardableResult
    func answer(_ key: CompanionFollowerKey, _ answer: CompanionAnswer, now: Date = Date()) -> Bool {
        followFlight(now: now)
        guard let index = index(of: key) else { return answerAway(key, answer) }
        guard Self.isPossible(answer, for: peers[index].follower) else { return false }
        let deviceID = peers[index].follower.identity?.deviceID
        switch answer {
        case .look(let keep), .work(let keep):
            var works = false
            if case .work = answer { works = true }
            if let deviceID {
                roster.admit(deviceID, as: CompanionFlightRoster.Guest(works: works, keep: keep))
            }
            peers[index].follower.keep = keep
            setAccess(works ? .work : .look, at: index, now: now)
        case .own:
            guard let deviceID else { return false }
            roster.clear(deviceID)
            host?.makeOwnDevice(deviceID)
            peers[index].follower.keep = false
            setAccess(.own, at: index, now: now)
        case .notThisFlight:
            if let deviceID { roster.refuse(deviceID) }
            end(at: index, reason: .refused, telling: .refused, now: now)
            return true
        }
        host?.followersChanged()
        return true
    }

    /// A change of mind about a device that isn't connected: a guest that dropped, or one kept out ("Let it look"
    /// after End). It counts when the device comes back. A device never answered has nothing to change: the
    /// question went with its connection. (S9-28)
    private func answerAway(_ key: CompanionFollowerKey, _ answer: CompanionAnswer) -> Bool {
        guard case .device(let id) = key, roster.knows(id) else { return false }
        switch answer {
        case .look(let keep):
            roster.admit(id, as: CompanionFlightRoster.Guest(works: false, keep: keep, awaitsHello: true))
        case .work(let keep):
            roster.admit(id, as: CompanionFlightRoster.Guest(works: true, keep: keep, awaitsHello: true))
        case .notThisFlight:
            roster.refuse(id)
        case .own:
            return false
        }
        host?.followersChanged()
        return true
    }

    /// The pilot just paired a passenger's device, which is their yes for this flight: it may look, nobody is asked. It
    /// usually isn't connected yet, and sees nothing until its hello says a version that can be a guest.
    func invite(_ deviceIDs: Set<UInt64>, keep: Bool, now: Date = Date()) {
        followFlight(now: now)
        for id in deviceIDs.sorted() where host?.isOwnDevice(id) != true {
            if index(of: .device(id)) != nil, answer(.device(id), .look(keep: keep), now: now) { continue }
            roster.admit(id, as: CompanionFlightRoster.Guest(works: false, keep: keep, awaitsHello: true))
        }
        host?.followersChanged()
    }

    /// The pilot no longer calls these devices their own: connected ones ask again.
    func noLongerOwn(_ deviceIDs: [UInt64], now: Date = Date()) {
        reconsider(now: now) { follower in
            guard follower.access == .own, let id = follower.identity?.deviceID else { return false }
            return deviceIDs.contains(id)
        }
    }

    private func setAccess(_ access: CompanionLinkStatus.Access, at index: Int, now: Date) {
        if peers[index].follower.access != access {
            peers[index].follower.access = access
            if access == .waiting { peers[index].follower.waitingSince = now }
            if access != .own {   // only the pilot's own device lends its position
                peers[index].fix = nil
                peers[index].fixReceivedAt = nil
            }
            peers[index].forgetWhatWasSent()
        }
        stream(at: index, now: now)
    }

    /// Follow the flight in progress. When one ends, its guests are asked about again, and the devices kept
    /// out of it may ask.
    func followFlight(now: Date = Date()) {
        let ending = roster.flightID
        if let current = host?.currentFlightID, current != ending { farewells = [:] }
        let named = roster.guests.map { (CompanionFollowerKey.device($0.key), $0.value.keep) }
        let connected = peers.map(\.follower).filter(\.access.isGuest).map { ($0.key, $0.keep) }
        let guests = Dictionary(named + connected, uniquingKeysWith: { first, _ in first })
        guard roster.follow(flightID: host?.currentFlightID) else { return }
        // Before they are let go: the first thing they hear says why.
        if let ending, host?.flightWasFlown(ending) == true {
            for (key, keep) in guests {
                farewells[key] = Farewell(flight: ending, until: now.addingTimeInterval(Self.farewellTime), keep: keep)
            }
        }
        reconsider(now: now) { $0.access.isGuest }
    }

    private func reconsider(now: Date, _ matches: (CompanionFollower) -> Bool) {
        let indices = peers.indices.filter { matches(peers[$0].follower) }
        guard !indices.isEmpty else { return }
        for index in indices {
            peers[index].follower.keep = false
            setAccess(standingAccess(of: peers[index].follower.identity?.deviceID), at: index, now: now)
        }
        host?.followersChanged()
    }

    // MARK: Receiving

    /// One frame from a follower. False when its connection is done, and is not to be read any further.
    ///
    /// Only what a follower sends is taken (SEC11-12), and of that only what this one may: the rest is
    /// dropped and counted, never asked about. The connection itself is the ask.
    @discardableResult
    func receive(_ message: CompanionMessage, on connection: Int, now: Date = Date()) -> Bool {
        guard let index = index(of: connection) else { return false }
        peers[index].lastHeard = now
        switch message.type {
        case .command:
            // A command this build can't read comes from a later release.
            guard let command = try? JSONDecoder().decode(CompanionCommand.self, from: message.payload) else { return true }
            if case .ping = command { return true }
            let follower = peers[index].follower
            guard follower.access.follows, command.right.isGranted(to: follower.access) else {
                droppedFrames += 1
                return true
            }
            host?.perform(command, from: follower)
            // Every follower sees what the tap did at link speed, not at the next tick. (review ST11-02)
            sendChecklists(now: now)
        case .peerGPS:
            guard peers[index].follower.access == .own else {
                droppedFrames += 1
                return true
            }
            guard let fix = try? JSONDecoder().decode(CompanionPeerGPS.self, from: message.payload),
                  fix.hasValidGeometry else { return true }
            peers[index].fix = fix
            peers[index].fixReceivedAt = now
            host?.companionFixArrived()
        case .viewerHello:
            guard let hello = try? JSONDecoder().decode(CompanionViewerHello.self, from: message.payload) else { return true }
            heard(hello, at: index, now: now)
        case .disconnect:
            end(at: index, reason: .left, telling: nil, now: now)
            return false
        case .flightData, .flightPlanUpdate, .checklistUpdate, .unknown:
            droppedFrames += 1
        }
        return true
    }

    private func heard(_ hello: CompanionViewerHello, at index: Int, now: Date) {
        let before = peers[index].follower
        peers[index].follower.version = (hello.proto ?? 0) >= CompanionProtocol.current ? .current : .older
        peers[index].follower.app = hello.app
        peers[index].follower.device = hello.device
        if peers[index].follower.isAsking, peers[index].follower.version == .current,
           let id = peers[index].follower.identity?.deviceID, let guest = roster.guests[id] {
            roster.heardHello(from: id)
            peers[index].follower.keep = guest.keep
            setAccess(guest.access, at: index, now: now)
        }
        versionChanged(at: index, from: before, now: now)
    }

    /// An older build that was let in as a guest (it was updated back, or lost its hello) can't be one.
    private func versionChanged(at index: Int, from before: CompanionFollower, now: Date) {
        if peers[index].follower.version == .older, peers[index].follower.access.isGuest {
            setAccess(.waiting, at: index, now: now)
        }
        if peers[index].follower != before { host?.followersChanged() }
    }

    // MARK: Sending

    /// One second of the stream. Each follower gets the flight data, and the checklist and the plan when they
    /// changed or are due again (a datagram lost on the way is not resent).
    func tick(now: Date = Date()) {
        followFlight(now: now)
        for index in peers.indices where peers[index].follower.version == .unknown {
            guard now.timeIntervalSince(peers[index].connectedAt) >= CompanionTiming.helloLimit else { continue }
            let before = peers[index].follower
            peers[index].follower.version = .older
            versionChanged(at: index, from: before, now: now)
        }
        for index in peers.indices { stream(at: index, now: now) }
    }

    /// The checklist to every follower now: a tap, here or on another follower, changed it.
    func sendChecklists(now: Date = Date()) {
        for index in peers.indices where peers[index].follower.access.follows { sendChecklist(at: index, now: now) }
    }

    private func stream(at index: Int, now: Date) {
        guard peers[index].follower.access.follows else {
            // Nothing before the yes (SEC11-26): only that it waits. A quarter second of slack, or a tick a
            // hair early would make it every third one.
            let due = peers[index].withheldSentAt.map {
                now.timeIntervalSince($0) >= CompanionTiming.waitingInterval - 0.25
            } ?? true
            guard due else { return }
            let reason: CompanionLinkStatus.Access = peers[index].follower.version == .older ? .update : .waiting
            var data = CompanionFlightData.withheld(reason, app: app, at: now)
            if let farewell = farewells[peers[index].follower.key], now < farewell.until {
                data.link?.over = true
                data.review = host?.companionReview(of: farewell.flight, withLine: farewell.keep)
                // Read each time: the landing's aerodrome can be found a moment after END FLIGHT.
                if farewell.keep {
                    data.link?.keep = true
                    data.summary = host?.companionSummary(of: farewell.flight)
                }
            }
            send(data, as: .flightData, on: peers[index].transport)
            peers[index].withheldSentAt = now
            return
        }
        if var data = host?.companionFlightData() {
            let follower = peers[index].follower
            data.proto = CompanionProtocol.current
            data.app = app
            data.link = CompanionLinkStatus(access: follower.access, keep: follower.keep ? true : nil,
                                            followers: peers.filter { $0.follower.access.follows }.count)
            send(data, as: .flightData, on: peers[index].transport)
        }
        sendChecklist(at: index, now: now)
        sendPlan(at: index, now: now)
    }

    private func sendChecklist(at index: Int, now: Date) {
        let access = peers[index].follower.access
        guard let snapshot = host?.companionChecklist(for: access)?.limited(to: access),
              snapshot != peers[index].sentChecklist || Self.isDue(peers[index].checklistSentAt, now: now),
              send(snapshot, as: .checklistUpdate, on: peers[index].transport) else { return }
        peers[index].sentChecklist = snapshot
        peers[index].checklistSentAt = now
    }

    private func sendPlan(at index: Int, now: Date) {
        guard let snapshot = host?.companionPlan(),
              snapshot != peers[index].sentPlan || Self.isDue(peers[index].planSentAt, now: now),
              send(snapshot, as: .flightPlanUpdate, on: peers[index].transport) else { return }
        peers[index].sentPlan = snapshot
        peers[index].planSentAt = now
    }

    private static func isDue(_ sentAt: Date?, now: Date) -> Bool {
        sentAt.map { now.timeIntervalSince($0) >= CompanionTiming.snapshotRefresh } ?? true
    }

    @discardableResult
    private func send(_ value: some Encodable, as type: CompanionMessage.MessageType,
                      on transport: any CompanionTransport) -> Bool {
        do {
            transport.send(CompanionMessage(type: type, payload: try JSONEncoder().encode(value)))
            return true
        } catch {
            AppLog.companion.debugLine("Failed to encode a \(type.rawValue): \(error)")
            return false
        }
    }

    // MARK: Health

    /// Every two seconds: a follower silent for too long goes, alone; and a link up for ten minutes with no
    /// flight is let go, the follower told, so it stays off until it is used again.
    func checkHealth(now: Date = Date()) {
        followFlight(now: now)
        let isFlying = host?.currentFlightID != nil
        for connection in peers.map(\.connection) {
            guard let index = index(of: connection) else { continue }
            let silence = now.timeIntervalSince(peers[index].lastHeard)
            if silence > CompanionTiming.linkSilenceLimit {
                end(at: index, reason: .silence(Int(silence)), telling: nil, now: now)
                continue
            }
            guard !isFlying else {
                peers[index].idleSince = nil
                continue
            }
            guard let since = peers[index].idleSince else {
                peers[index].idleSince = now
                continue
            }
            if now.timeIntervalSince(since) > Self.idleLimit {
                end(at: index, reason: .idle(minutes: Int(Self.idleLimit / 60)), telling: nil, now: now)
            }
        }
    }

    // MARK: A borrowed position

    /// The freshest position one of the pilot's own devices sent, when it arrived on this clock, and what that
    /// device is ("phone", "pad"). A guest's is never taken: a borrowed position goes into the recorded track.
    var freshestFix: (fix: CompanionPeerGPS, receivedAt: Date, device: String?)? {
        peers.compactMap { peer in
            peer.fix.flatMap { fix in peer.fixReceivedAt.map { (fix: fix, receivedAt: $0, device: peer.follower.device) } }
        }
        .max { $0.receivedAt < $1.receivedAt }
    }
}

// MARK: - The follower's side

/// What a follower knows of its link from the flight data it hears: what it may do, and whether the other
/// device runs an older AéroCheck. (6.12.0)
struct CompanionFollowedLink: Equatable {
    let access: CompanionLinkStatus.Access
    /// Before 6.12.0: it streams everything and asks its pilot before a command, as it always did.
    let leaderIsOlder: Bool
    let app: String?
    let keep: Bool
    let followers: Int?

    init(_ data: CompanionFlightData) {
        app = data.app
        keep = data.link?.keep ?? false
        followers = data.link?.followers
        guard (data.proto ?? 0) >= CompanionProtocol.current else {
            leaderIsOlder = true
            access = .own
            return
        }
        leaderIsOlder = false
        // A build that says its version and not the access is one this build can't place: it waits.
        access = data.link?.access ?? .waiting
    }

    func maySend(_ command: CompanionCommand) -> Bool {
        if case .ping = command { return true }
        return access.follows && command.right.isGranted(to: access)
    }

    /// Only the pilot's own device lends its position.
    var mayLendPosition: Bool { access == .own }

    /// What a follower takes from the device it follows. (SEC11-12)
    static func takes(_ type: CompanionMessage.MessageType) -> Bool {
        switch type {
        case .flightData, .flightPlanUpdate, .checklistUpdate, .disconnect: return true
        case .command, .peerGPS, .viewerHello, .unknown: return false
        }
    }
}
