import XCTest
@testable import AeroCheck

/// Flying together over a link with no radio: a leader wired to one, two and three followers. (6.12.0)
///
/// The Simulator has no Wi-Fi Aware, so the rules live in `CompanionLeaderSession`, which only knows a
/// `CompanionTransport`. Here each follower is a fake one: every envelope it gets is encoded and decoded as
/// the real connection does it, and what it knows of the flight comes from those frames alone.
@MainActor
final class CompanionSessionTests: XCTestCase {

    // MARK: - The two ends

    /// A follower at the other end of a fake connection.
    private final class Follower: CompanionTransport {
        private(set) var data: CompanionFlightData?
        private(set) var link: CompanionFollowedLink?
        private(set) var checklist: CompanionChecklistSnapshot?
        private(set) var plan: CompanionFlightPlanSnapshot?
        private(set) var heard: [CompanionMessage.MessageType] = []
        private(set) var isClosed = false

        func send(_ message: CompanionMessage) {
            XCTAssertFalse(isClosed, "nothing is sent on a closed connection")
            do {
                let message = try JSONDecoder().decode(CompanionMessage.self, from: JSONEncoder().encode(message))
                XCTAssertTrue(CompanionFollowedLink.takes(message.type))
                heard.append(message.type)
                switch message.type {
                case .flightData:
                    let data = try JSONDecoder().decode(CompanionFlightData.self, from: message.payload)
                    self.data = data
                    link = CompanionFollowedLink(data)
                case .checklistUpdate:
                    checklist = try JSONDecoder().decode(CompanionChecklistSnapshot.self, from: message.payload)
                case .flightPlanUpdate:
                    plan = try JSONDecoder().decode(CompanionFlightPlanSnapshot.self, from: message.payload)
                default: break
                }
            } catch { XCTFail("unreadable frame: \(error)") }
        }

        func close() { isClosed = true }
        func forget() { heard = [] }
        func count(_ type: CompanionMessage.MessageType) -> Int { heard.filter { $0 == type }.count }
    }

    /// The device that runs the flight, its content fixed by the test.
    private final class Host: CompanionLeaderHost {
        var currentFlightID: UUID?
        var own: Set<UInt64> = []
        var index = 0
        var isEntitled = true
        var isPremium = false
        var plan: CompanionFlightPlanSnapshot?
        var flown: Set<UUID> = []
        func flightWasFlown(_ id: UUID) -> Bool { flown.contains(id) }
        func companionSummary(of id: UUID) -> CompanionFlightSummary? {
            CompanionFlightSummary(flightId: id, date: Date(), registration: "HB-TST", type: "Test", from: "LSZQ", to: nil, blockOff: nil,
                                   takeOff: nil, landing: nil, blockOn: nil, landings: 1, touchAndGoes: 0)
        }
        func companionReview(of id: UUID, withLine: Bool) -> CompanionFlightReview? {
            CompanionFlightReview(takeOff: nil, landing: nil, distanceMetres: 1_000, highestMetres: nil, fastestMPS: nil,
                                  line: withLine ? CompanionFlightLine(start: Date(), step: 1, points: []) : nil)
        }
        private(set) var performed: [String] = []
        private(set) var fixes = 0
        private(set) var ended: [(UInt64?, CompanionFollowerEnd, Int)] = []

        func companionFlightData() -> CompanionFlightData? {
            CompanionFlightData(
                isFlightActive: currentFlightID != nil, currentPhase: "CLIMB", currentPhaseRawValue: 8,
                isCircuitMode: false, engineStartTime: nil, lineUpTime: nil, landingTime: nil, alwaysUseUTC: true,
                latitude: 47.1, longitude: 7.2, speedMPS: 50, altitudeFeet: 3_500, courseDegrees: 90,
                gpsSignalStatus: "good", ownGPSAvailable: true, gpsSource: "own", cockpitThemeMode: "night",
                currentWaypointIndex: 1, chronometerStartTime: nil, chronometerElapsed: 12,
                aircraftRegistration: "HB-TST", aircraftType: "Test", timestamp: Date())
        }

        func companionPlan() -> CompanionFlightPlanSnapshot? { plan }

        func companionChecklist(for access: CompanionLinkStatus.Access) -> CompanionChecklistSnapshot? {
            let words = CompanionTextRule.streams(to: access, leaderIsEntitled: isEntitled, isPremium: isPremium,
                                                  isFlightActive: currentFlightID != nil)
            let item = CompanionChecklistItem(id: "a", challenge: "Flaps", response: "UP", isHeader: false)
            return CompanionChecklistSnapshot(
                phaseTitle: "Climb", phaseRawValue: 8, highlightedIndex: index, visibleCount: 1,
                completedCount: index, items: words ? [item] : [], hiddenItemCount: 0,
                deferredGroups: words ? [CompanionDeferredGroup(phaseRawValue: 4, phaseTitle: "Taxi", items: [item])] : [],
                supportsDefer: true,
                deferredChecks: [CompanionDeferredCheck(phaseRawValue: 5, phaseTitle: "Run Up", remaining: 1, total: 1,
                                                        items: words ? [item] : [], highlightedIndex: 0, deferredItemIds: [])],
                memoryCheckNextRawValue: 9,
                landedCard: CompanionLandedCard(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                                                aerodrome: "LSZQ", touchdown: Date(timeIntervalSince1970: 0),
                                                landingCheckSettled: false),
                offersNewCircuit: true)
        }

        func isOwnDevice(_ deviceID: UInt64) -> Bool { own.contains(deviceID) }
        func makeOwnDevice(_ deviceID: UInt64) { own.insert(deviceID) }
        func perform(_ command: CompanionCommand, from follower: CompanionFollower) {
            performed.append("\(follower.identity?.deviceID ?? 0) \(command)")
            if case .advanceChecklistItem = command { index += 1 }
        }
        func companionFixArrived() { fixes += 1 }
        func followersChanged() {}
        private(set) var kept: CompanionFlightAllowances?
        func answersChanged(_ roster: CompanionFlightRoster) { kept = roster.allowances }
        func followerEnded(_ follower: CompanionFollower, reason: CompanionFollowerEnd, remaining: Int) {
            ended.append((follower.identity?.deviceID, reason, remaining))
        }
    }

    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    private func makeLeader(own: Set<UInt64> = [], flying: Bool = true, ceiling: Int = 3) -> (CompanionLeaderSession, Host) {
        let host = Host()
        host.own = own
        host.currentFlightID = flying ? UUID() : nil
        addTeardownBlock { @MainActor in _ = host }   // the session keeps it weakly
        return (CompanionLeaderSession(host: host, app: "6.12.0", ceiling: ceiling), host)
    }

    /// Connect device `id` as connection `connection` (the id, unless told otherwise), its hello sent.
    @discardableResult
    private func connect(_ id: UInt64?, to leader: CompanionLeaderSession, connection: Int? = nil,
                         proto: Int? = CompanionProtocol.current, at now: Date? = nil) -> Follower {
        let follower = Follower()
        let connection = connection ?? Int(id ?? 0)
        let taken = leader.open(connection: connection,
                                identity: id.map { CompanionPeerIdentity(deviceID: $0, name: "Device \($0)") },
                                transport: follower, now: now ?? start)
        if taken { leader.receive(hello(proto), on: connection, now: now ?? start) }
        return follower
    }

    private func hello(_ proto: Int?) -> CompanionMessage {
        message(.viewerHello, CompanionViewerHello(isSubscribed: true, proto: proto,
                                                   app: proto == nil ? nil : "6.12.0", device: "phone"))
    }

    private func message(_ type: CompanionMessage.MessageType, _ value: some Encodable) -> CompanionMessage {
        CompanionMessage(type: type, payload: try! JSONEncoder().encode(value))
    }

    private func command(_ command: CompanionCommand) -> CompanionMessage { message(.command, command) }

    private func fix(latitude: Double = 46.9) -> CompanionMessage {
        message(.peerGPS, CompanionPeerGPS(latitude: latitude, longitude: 7.4, speedMPS: 50, altitudeMeters: 900,
                                           courseDegrees: 90, horizontalAccuracy: 5, signalStatus: "good", timestamp: start))
    }

    // MARK: - One, two and three followers

    func testOneOwnDeviceIsStreamedToAtOnceAsBefore() {
        let (leader, _) = makeLeader(own: [7])
        let phone = connect(7, to: leader)
        XCTAssertEqual(phone.data?.aircraftRegistration, "HB-TST", "no tick needed")
        XCTAssertEqual(phone.link?.access, .own)
        XCTAssertEqual(phone.checklist?.items.count, 1)
        XCTAssertEqual(phone.checklist?.memoryCheckNextRawValue, 9, "everything, as before")
        XCTAssertNotNil(phone.checklist?.landedCard)
    }

    func testThreeFollowersEachHearTheFlightAndWhatAnyOfThemDid() {
        let (leader, host) = makeLeader(own: [1])
        let followers = [connect(1, to: leader), connect(2, to: leader), connect(3, to: leader)]
        leader.answer(.device(2), .work(keep: false), now: start)
        leader.answer(.device(3), .look(keep: true), now: start)
        leader.tick(now: at(1))
        XCTAssertEqual(followers.map { $0.link?.access }, [.own, .work, .look])
        XCTAssertEqual(followers.map { $0.data?.aircraftRegistration }, ["HB-TST", "HB-TST", "HB-TST"])
        XCTAssertEqual(followers.map { $0.link?.followers }, [3, 3, 3])
        XCTAssertEqual(followers.map { $0.link?.keep }, [false, false, true])

        leader.receive(command(.advanceChecklistItem), on: 2, now: at(1.2))
        XCTAssertEqual(host.performed.count, 1)
        XCTAssertEqual(followers.map { $0.checklist?.highlightedIndex }, [1, 1, 1], "all three, at link speed")
    }

    func testOneFollowerLeavingOrGoingSilentLeavesTheOthers() {
        let (leader, host) = makeLeader(own: [1, 2, 3])
        let first = connect(1, to: leader), second = connect(2, to: leader), third = connect(3, to: leader)
        XCTAssertFalse(leader.receive(CompanionMessage(type: .disconnect, payload: Data()), on: 1, now: at(1)))
        XCTAssertTrue(first.isClosed)
        XCTAssertEqual(host.ended.first?.1, .left)
        XCTAssertEqual(host.ended.first?.2, 2, "two still connected")

        leader.receive(command(.ping), on: 2, now: at(9))
        leader.checkHealth(now: at(11))
        XCTAssertTrue(third.isClosed, "silent for eleven seconds")
        XCTAssertFalse(second.isClosed)
        second.forget()
        leader.tick(now: at(12))
        XCTAssertEqual(second.count(.flightData), 1, "still streamed to")
    }

    func testAnUnchangedChecklistGoesAgainEveryFewSecondsToEach() {
        let (leader, host) = makeLeader(own: [1, 2])
        let first = connect(1, to: leader)
        let second = connect(2, to: leader, at: at(2))
        [first, second].forEach { $0.forget() }
        leader.tick(now: at(2.5))
        XCTAssertEqual([first, second].map { $0.count(.checklistUpdate) }, [0, 0], "unchanged, not due")
        leader.tick(now: at(3))
        XCTAssertEqual([first, second].map { $0.count(.checklistUpdate) }, [1, 0], "each on its own clock")
        host.index = 1
        leader.tick(now: at(4))
        XCTAssertEqual([first, second].map { $0.count(.checklistUpdate) }, [2, 1], "changed: both")
    }

    // MARK: - No take-over (SEC11-01)

    func testANewConnectionNeverReplacesAnotherDevices() {
        let (leader, _) = makeLeader(own: [1])
        let phone = connect(1, to: leader)
        connect(2, to: leader)
        XCTAssertFalse(phone.isClosed)
        XCTAssertEqual(leader.followers.map(\.access), [.own, .waiting])
        phone.forget()
        leader.tick(now: at(1))
        XCTAssertEqual(phone.count(.flightData), 1, "the pilot's phone is still streamed to")
    }

    func testTheSameDeviceComingBackReplacesItsOwnOldConnectionOnly() {
        let (leader, host) = makeLeader(own: [1, 2])
        let old = connect(1, to: leader), other = connect(2, to: leader)
        let back = connect(1, to: leader, connection: 11, at: at(4))
        XCTAssertTrue(old.isClosed)
        XCTAssertFalse(other.isClosed)
        XCTAssertEqual(back.link?.access, .own)
        XCTAssertEqual(leader.followers.count, 2)
        XCTAssertFalse(leader.receive(command(.nextChecklistPhase), on: 1, now: at(5)), "the old one's frames count no more")
        XCTAssertTrue(host.performed.isEmpty)
        leader.connectionLost(1)
        XCTAssertTrue(leader.isConnected(11), "nor does its late end")
    }

    func testAFourthDeviceIsToldFull() {
        let (leader, _) = makeLeader(own: [1, 2, 3, 4])
        let three = [connect(1, to: leader), connect(2, to: leader), connect(3, to: leader)]
        let fourth = connect(4, to: leader)
        XCTAssertEqual(fourth.link?.access, .full)
        XCTAssertEqual(fourth.heard, [.flightData, .disconnect], "and why, before the goodbye an older build stops on")
        XCTAssertTrue(fourth.isClosed)
        XCTAssertTrue(three.allSatisfy { !$0.isClosed })
    }

    func testThePilotsOwnDeviceIsNotKeptOutByDevicesStillAsking() {
        let (leader, host) = makeLeader(own: [4])
        connect(1, to: leader)
        leader.answer(.device(1), .look(keep: false), now: start)
        let longest = connect(2, to: leader, at: at(1)), other = connect(3, to: leader, at: at(2))
        let own = connect(4, to: leader, at: at(3))
        XCTAssertEqual(own.link?.access, .own)
        XCTAssertEqual(longest.link?.access, .full, "the one asking for longest makes way")
        XCTAssertFalse(other.isClosed)
        XCTAssertEqual(host.ended.map(\.1), [.madeWay])
        XCTAssertEqual(connect(5, to: leader, at: at(4)).link?.access, .full, "one that only asks displaces nobody")
    }

    func testTheCeilingFollowsTheSystemsButNeverPassesThree() {
        XCTAssertEqual([0, 1, 2, 3, 8].map { CompanionLeaderSession(app: nil, ceiling: $0).ceiling }, [1, 1, 2, 3, 3])
    }

    // MARK: - Nothing before the yes (SEC11-26)

    func testADeviceThatAsksGetsNothingOfTheFlight() {
        let (leader, host) = makeLeader()
        host.plan = CompanionFlightPlanSnapshot(planId: UUID(), planName: "Jura", waypoints: [], currentWaypointIndex: 0,
                                                totalDistance: 0, totalEET: 0, plannedDepartureTime: nil, chronometerStartTime: nil)
        let guest = connect(2, to: leader)
        for second in 1...6 {
            leader.receive(command(.ping), on: 2, now: at(Double(second)))
            leader.tick(now: at(Double(second)))
        }
        XCTAssertEqual(guest.link?.access, .waiting)
        XCTAssertEqual(guest.data?.isFlightActive, false)
        XCTAssertNil(guest.data?.latitude)
        XCTAssertEqual(guest.data?.aircraftRegistration, "")
        XCTAssertEqual(guest.data?.currentPhaseRawValue, 0)
        XCTAssertEqual(guest.data?.cockpitThemeMode, "day")
        XCTAssertNil(guest.checklist)
        XCTAssertNil(guest.plan)
        XCTAssertEqual(guest.count(.flightData), 4, "at once, then every two seconds: enough to keep the link")

        leader.answer(.device(2), .look(keep: false), now: at(7))
        XCTAssertEqual(guest.data?.aircraftRegistration, "HB-TST", "the yes shows the flight at once")
        XCTAssertNotNil(guest.checklist)
        XCTAssertEqual(guest.plan?.planName, "Jura")
    }

    func testARefusalLastsTheFlightHoweverOftenItComesBack() {
        let (leader, host) = makeLeader()
        let guest = connect(2, to: leader)
        leader.answer(.device(2), .notThisFlight, now: at(1))
        XCTAssertEqual(guest.link?.access, .refused)
        XCTAssertTrue(guest.isClosed)
        for attempt in 1...3 {
            let again = connect(2, to: leader, connection: 20 + attempt, at: at(Double(attempt) * 10))
            XCTAssertEqual(again.link?.access, .refused)
            XCTAssertTrue(again.isClosed)
        }
        XCTAssertTrue(leader.isEmpty)

        host.currentFlightID = nil
        leader.tick(now: at(100))
        XCTAssertEqual(connect(2, to: leader, connection: 30, at: at(101)).link?.access, .waiting, "the next flight may be asked about")
    }

    func testAnAllowHoldsAcrossADropAndEndsWithTheFlight() {
        let (leader, host) = makeLeader(flying: false)
        connect(2, to: leader)
        leader.answer(.device(2), .work(keep: true), now: start)
        host.currentFlightID = UUID()
        leader.tick(now: at(1))
        let back = connect(2, to: leader, connection: 12, at: at(20))
        XCTAssertEqual(back.link?.access, .work, "given on the ground, it is that flight's")
        XCTAssertEqual(back.link?.keep, true)

        host.currentFlightID = nil
        leader.tick(now: at(30))
        XCTAssertEqual(back.link?.access, .waiting, "still connected, it asks again")
        XCTAssertEqual(back.data?.aircraftRegistration, "")
        host.currentFlightID = UUID()
        leader.tick(now: at(31))
        XCTAssertEqual(leader.followers.first?.access, .waiting, "nor does it come back with the next flight")
    }

    /// Guests are let go with the flight, and until the next one they are told that it ended: not after an abandoned one, nor
    /// whoever the pilot had sent away or never let in.
    func testTheFlightsEndIsSaidToItsGuestsUntilTheNext() {
        for flown in [true, false] {
            let (leader, host) = makeLeader()
            for device: UInt64 in [2, 3] { connect(device, to: leader) }
            connect(4, to: leader)
            leader.answer(.device(2), .look(keep: false), now: at(1))
            leader.answer(.device(4), .work(keep: true), now: at(1))
            let flight = host.currentFlightID!
            if flown { host.flown = [flight] }
            leader.receive(CompanionMessage(type: .disconnect, payload: Data()), on: 2, now: at(2))
            host.currentFlightID = nil
            leader.tick(now: at(10))
            // Dropped at that very moment: it hears it when it is back.
            let back = connect(2, to: leader, connection: 22, at: at(20))
            XCTAssertEqual(back.link?.access, .waiting)
            XCTAssertEqual(back.data?.link?.over, flown ? true : nil)
            let asking = connect(3, to: leader, connection: 33, at: at(21))
            XCTAssertNil(asking.data?.link?.over, "never let in")
            // The logbook line goes to the one who may keep the flight, and to no other.
            let keeper = connect(4, to: leader, connection: 44, at: at(22))
            XCTAssertEqual(keeper.data?.summary?.flightId, flown ? flight : nil)
            XCTAssertNil(back.data?.summary)
            // The figures go to every guest of the flight; its line, which shows where the pilot flew, with the tick only.
            XCTAssertEqual(back.data?.review?.distanceMetres, flown ? 1_000 : nil)
            XCTAssertNil(back.data?.review?.line)
            XCTAssertEqual(keeper.data?.review?.line != nil, flown)
            XCTAssertNil(asking.data?.review)
            XCTAssertNil(asking.data?.summary)
            leader.tick(now: at(300))
            XCTAssertEqual(back.data?.link?.over, flown ? true : nil)
            host.currentFlightID = UUID()
            leader.tick(now: at(302))
            XCTAssertNil(back.data?.link?.over)
        }
    }

    func testAnAnswerReachesTheDeviceItWasGivenToAndNoOther() {
        let (leader, _) = makeLeader()
        connect(2, to: leader)
        leader.receive(CompanionMessage(type: .disconnect, payload: Data()), on: 2, now: at(1))
        connect(3, to: leader, at: at(2))
        XCTAssertFalse(leader.answer(.device(2), .own, now: at(3)), "it has gone")
        XCTAssertEqual(leader.followers.map(\.access), [.waiting])
        // Back while the question is still up: it is the same device, so the answer counts.
        connect(2, to: leader, connection: 22, at: at(4))
        XCTAssertTrue(leader.answer(.device(2), .look(keep: false), now: at(5)))
        XCTAssertEqual(leader.followers.map(\.access), [.waiting, .look])
    }

    func testADropKeepsADevicesPlaceInTheQueue() {
        let (leader, _) = makeLeader()
        connect(2, to: leader)
        connect(3, to: leader, at: at(5))
        connect(2, to: leader, connection: 22, at: at(9))
        XCTAssertEqual(leader.followers.first { $0.identity?.deviceID == 2 }?.waitingSince, start)
    }

    func testADeviceWiFiAwareWontNameMayLookForThatConnectionOnly() {
        let (leader, _) = makeLeader()
        let unnamed = connect(nil, to: leader, connection: 50)
        XCTAssertFalse(leader.answer(.connection(50), .own, now: start))
        XCTAssertFalse(leader.answer(.connection(50), .work(keep: false), now: start))
        XCTAssertTrue(leader.answer(.connection(50), .look(keep: false), now: start))
        XCTAssertEqual(unnamed.link?.access, .look)
        XCTAssertEqual(connect(nil, to: leader, connection: 51).link?.access, .waiting, "the next one is asked about")
        XCTAssertTrue(leader.roster.guests.isEmpty)
    }

    func testOnceNoLongerThePilotsOwnItAsksAgain() {
        let (leader, host) = makeLeader(own: [1, 2])
        let first = connect(1, to: leader), second = connect(2, to: leader)
        host.own = [2]
        leader.noLongerOwn([1], now: at(1))
        XCTAssertEqual([first, second].map { $0.link?.access }, [.waiting, .own])
    }

    // MARK: - What each may send (SEC11-12)

    /// Every command there is, by who may send it. A new one has to be placed here too.
    private let commands: [(CompanionCommand, work: Bool)] = [
        (.advanceChecklistItem, true), (.deferChecklistItem, true),
        (.checkChecklistItem(phaseRawValue: 8, index: 0), true), (.deferChecklistItemAt(phaseRawValue: 8, index: 0), true),
        (.toggleChecklistItem(phaseRawValue: 8, itemId: "a"), true), (.checkDeferredItem(phaseRawValue: 4, itemId: "a"), true),
        (.checkInDeferredCheck(phaseRawValue: 5), true), (.deferInDeferredCheck(phaseRawValue: 5), true),
        (.confirmMemoryCheck(phaseRawValue: 8), true), (.undoMemoryCheck(phaseRawValue: 8), true),
        (.revealHiddenItems, true), (.startChronometer, true), (.recordATO(waypointIndex: 1), true),
        (.checkSlotTap(phaseRawValue: 8, action: "confirmFromMemory"), true),
        (.checkSlotTap(phaseRawValue: 8, action: "confirmFreda"), true),
        (.checkSlotTap(phaseRawValue: 8, action: "advance"), false),
        (.checkSlotTap(phaseRawValue: 8, action: "advanceAndConfirm"), false),
        (.checkSlotTap(phaseRawValue: 8, action: "goToLanding"), false),
        (.checkSlotTap(phaseRawValue: 8, action: "something new"), false),
        (.confirmMemoryCheckAndNext(phaseRawValue: 8), false), (.nextChecklistPhase, false),
        (.previousChecklistPhase, false), (.newCircuit, false), (.answerLandedCard(cardId: UUID(), answer: "yes"), false),
        (.divert(field: CompanionDivertField(ident: "LSZB", name: "Bern", latitude: 46.9, longitude: 7.5,
                                             elevationFeet: nil, frequency: nil)), false),
        (.resumeRoute, false), (.switchRadio(frequency: "120.155"), false), (.undoRadioSwitch(frequency: "120.155"), false),
        (.resetChronometer, false), (.advanceWaypoint, false), (.goToPreviousWaypoint, false),
        (.updateGroundSpeed(waypointIndex: 1, newGS: 90), false),
    ]

    func testEachKindOfFollowerSendsItsOwnCommandsOnly() {
        for (command, work) in commands {
            let (leader, host) = makeLeader(own: [1])
            let own = connect(1, to: leader), works = connect(2, to: leader), looks = connect(3, to: leader)
            leader.answer(.device(2), .work(keep: false), now: start)
            leader.answer(.device(3), .look(keep: false), now: start)
            for connection in [1, 2, 3] { XCTAssertTrue(leader.receive(self.command(command), on: connection, now: at(1))) }
            XCTAssertEqual(host.performed.map { $0.prefix(1) }, work ? ["1", "2"] : ["1"], "\(command)")
            XCTAssertEqual(leader.droppedFrames, work ? 1 : 2, "\(command)")
            // And the follower's own screen knows it before the tap.
            XCTAssertEqual([own, works, looks].map { $0.link?.maySend(command) }, [true, work, false], "\(command)")
        }
    }

    func testADeviceThatAsksMaySendNothing() {
        let (leader, host) = makeLeader()
        connect(2, to: leader)
        for (command, _) in commands { leader.receive(self.command(command), on: 2, now: at(1)) }
        leader.receive(fix(), on: 2, now: at(1))
        XCTAssertTrue(host.performed.isEmpty)
        XCTAssertNil(leader.freshestFix)
        XCTAssertEqual(leader.droppedFrames, commands.count + 1)
    }

    func testOnlyThePilotsOwnDevicesLendTheirPositionTheFreshestFirst() {
        let (leader, host) = makeLeader(own: [1, 2])
        [1, 2, 3].forEach { connect($0, to: leader) }
        leader.answer(.device(3), .work(keep: false), now: start)
        leader.receive(fix(latitude: 46.1), on: 1, now: at(1))
        leader.receive(fix(latitude: 46.2), on: 2, now: at(2))
        leader.receive(fix(latitude: 46.3), on: 3, now: at(3))
        XCTAssertEqual(leader.freshestFix?.fix.latitude, 46.2, "a guest's goes nowhere")
        XCTAssertEqual(leader.freshestFix?.receivedAt, at(2))
        XCTAssertEqual(host.fixes, 2)
        leader.receive(fix(latitude: 4.0e9), on: 2, now: at(4))
        XCTAssertEqual(leader.freshestFix?.fix.latitude, 46.2, "an impossible one is dropped")
        leader.receive(CompanionMessage(type: .disconnect, payload: Data()), on: 2, now: at(5))
        XCTAssertEqual(leader.freshestFix?.fix.latitude, 46.1, "it goes with its device")
    }

    func testFramesAFollowerNeverSendsAreDropped() {
        let (leader, host) = makeLeader(own: [1])
        connect(1, to: leader)
        for type in [CompanionMessage.MessageType.flightData, .flightPlanUpdate, .checklistUpdate, .unknown] {
            XCTAssertTrue(leader.receive(CompanionMessage(type: type, payload: Data("{}".utf8)), on: 1, now: at(1)))
        }
        XCTAssertEqual(leader.droppedFrames, 4)
        XCTAssertTrue(host.performed.isEmpty)
    }

    // MARK: - Frames per second (SEC11-12)

    func testTheFrameBudget() {
        var budget = CompanionFrameBudget()
        XCTAssertEqual((0..<40).map { _ in budget.take(at: 0) }, Array(repeating: .pass, count: 40), "forty at once")
        XCTAssertEqual(budget.take(at: 0), .drop)
        XCTAssertEqual(budget.take(at: 0.06), .pass, "and twenty a second after that")

        // An ordinary follower for a minute: a ping, a hello, its position, two taps a second.
        var ordinary = CompanionFrameBudget()
        for tick in 0..<240 { XCTAssertEqual(ordinary.take(at: Double(tick) * 0.25), .pass) }

        // A hundred a second.
        var flood = CompanionFrameBudget()
        var first: TimeInterval?
        for tick in 0..<1_200 where first == nil {
            if flood.take(at: Double(tick) / 100) == .flooding { first = Double(tick) / 100 }
        }
        XCTAssertEqual(first ?? 0, 10.5, accuracy: 0.2, "ten seconds over the budget")

        // Bursts with quiet between them are not a flood.
        var bursts = CompanionFrameBudget()
        for second in stride(from: 0.0, to: 60, by: 5) {
            for _ in 0..<60 { XCTAssertNotEqual(bursts.take(at: second), .flooding) }
        }
        XCTAssertGreaterThan(bursts.dropped, 0)
    }

    func testAPeerThatFloodsIsOutForTheFlightAlone() {
        let (leader, host) = makeLeader(own: [1, 2])
        let other = connect(1, to: leader), flooding = connect(2, to: leader)
        leader.flooded(2, now: at(1))
        XCTAssertTrue(flooding.isClosed)
        XCTAssertFalse(other.isClosed)
        XCTAssertEqual(host.ended.map(\.1), [.flooding])
        XCTAssertEqual(connect(2, to: leader, connection: 22, at: at(2)).link?.access, .refused, "the pilot's own or not")
    }

    // MARK: - Who is older

    func testAnOlderDeviceCanOnlyBeThePilotsOwn() {
        let (leader, _) = makeLeader()
        let old = connect(2, to: leader, proto: nil)
        XCTAssertEqual(leader.followers.first?.version, .older)
        XCTAssertFalse(leader.answer(.device(2), .look(keep: false), now: start))
        XCTAssertFalse(leader.answer(.device(2), .work(keep: false), now: start))
        XCTAssertEqual(old.data?.isFlightActive, false, "which it shows as no flight started")
        XCTAssertTrue(leader.answer(.device(2), .own, now: start))
        XCTAssertEqual(old.data?.aircraftRegistration, "HB-TST")
        XCTAssertNotNil(old.checklist)
    }

    func testADeviceThatNeverSaysItsVersionIsOlderAfterThreeSeconds() {
        let (leader, _) = makeLeader()
        let quiet = Follower()
        leader.open(connection: 9, identity: CompanionPeerIdentity(deviceID: 9, name: nil), transport: quiet, now: start)
        leader.tick(now: at(2))
        XCTAssertEqual(leader.followers.first?.version, .unknown, "its hello may have been lost")
        leader.tick(now: at(3))
        XCTAssertEqual(leader.followers.first?.version, .older)
        leader.receive(hello(2), on: 9, now: at(4))
        XCTAssertEqual(leader.followers.first?.version, .current, "a late hello still counts")
        XCTAssertEqual(leader.followers.first?.app, "6.12.0")
    }

    func testAFollowerOfAnOlderDeviceWorksAsBefore() throws {
        let old = try JSONDecoder().decode(CompanionFlightData.self, from: Data(#"{"isFlightActive":true}"#.utf8))
        let link = CompanionFollowedLink(old)
        XCTAssertTrue(link.leaderIsOlder)
        XCTAssertTrue(commands.allSatisfy { link.maySend($0.0) }, "the other device asks its own pilot")
        XCTAssertTrue(link.mayLendPosition)
    }

    func testAnAccessThisBuildDoesntKnowReadsAsLooking() throws {
        func link(_ json: String) throws -> CompanionFollowedLink {
            CompanionFollowedLink(try JSONDecoder().decode(CompanionFlightData.self, from: Data(json.utf8)))
        }
        XCTAssertEqual(try link(#"{"proto":3,"link":{"access":"steers"}}"#).access, .look)
        XCTAssertEqual(try link(#"{"proto":2}"#).access, .waiting, "no word on the access: nothing is assumed")
        XCTAssertEqual(try link(#"{"proto":2,"link":{"access":"own","followers":-4}}"#).followers, nil)
    }

    /// A type a later release adds. The envelope threw on it, inside the connection's own decoder.
    func testAMessageTypeFromALaterReleaseIsReadAndDropped() throws {
        let later = Data(#"{"schemaVersion":1,"type":"sharedNotes","body":{"x":1}}"#.utf8)
        let message = try JSONDecoder().decode(CompanionMessage.self, from: later)
        XCTAssertEqual(message.type, .unknown)
        XCTAssertThrowsError(try JSONDecoder().decode(CompanionMessage.self, from: Data(#"{"type":"command"}"#.utf8)),
                             "a type it knows still needs its payload")
    }

    // MARK: - What a guest gets of the checklist

    func testWhatEachKindOfFollowerGetsOfTheChecklist() {
        let (leader, _) = makeLeader(own: [1])
        let own = connect(1, to: leader), works = connect(2, to: leader), looks = connect(3, to: leader)
        leader.answer(.device(2), .work(keep: false), now: start)
        leader.answer(.device(3), .look(keep: false), now: start)
        XCTAssertEqual([own, works, looks].map { $0.checklist?.items.count }, [1, 1, 1], "the check in progress")
        XCTAssertEqual([own, works, looks].map { $0.checklist?.deferredGroups.count }, [1, 1, 0])
        XCTAssertEqual([own, works, looks].map { $0.checklist?.deferredChecks.first?.items.count }, [1, 1, 0])
        XCTAssertEqual(looks.checklist?.deferredChecks.first?.phaseTitle, "Run Up", "its name still shows")
        XCTAssertEqual([own, works, looks].map { $0.checklist?.landedCard != nil }, [true, false, false])
        XCTAssertEqual([own, works, looks].map { $0.checklist?.offersNewCircuit }, [true, false, false])
        XCTAssertEqual([own, works, looks].map { $0.checklist?.memoryCheckNextRawValue }, [9, nil, nil],
                       "a guest confirms a check, and doesn't go on to the next")
    }

    func testTheTextRule() {
        func streams(_ access: CompanionLinkStatus.Access, entitled: Bool, premium: Bool, flying: Bool) -> Bool {
            CompanionTextRule.streams(to: access, leaderIsEntitled: entitled, isPremium: premium, isFlightActive: flying)
        }
        for access in [CompanionLinkStatus.Access.waiting, .refused, .full, .update] {
            XCTAssertFalse(streams(access, entitled: true, premium: false, flying: true), "\(access): not even a free one's")
        }
        for access in [CompanionLinkStatus.Access.own, .work, .look] {
            XCTAssertTrue(streams(access, entitled: false, premium: false, flying: false), "a free aircraft's always")
            XCTAssertFalse(streams(access, entitled: false, premium: true, flying: true), "the leader's own Pro decides")
            XCTAssertTrue(streams(access, entitled: true, premium: true, flying: true))
        }
        XCTAssertTrue(streams(.own, entitled: true, premium: true, flying: false))
        XCTAssertFalse(streams(.look, entitled: true, premium: true, flying: false), "a guest's stops with the flight")
        XCTAssertFalse(streams(.work, entitled: true, premium: true, flying: false))
        // A guest is told whose Pro shows them the words; nobody else, and not over a free aircraft's or none at all.
        for (access, premium, shown, says) in [(CompanionLinkStatus.Access.look, true, true, true), (.work, true, true, true), (.own, true, true, false),
                                               (.look, false, true, false), (.look, true, false, false)] {
            XCTAssertEqual(CompanionTextRule.saysWhosePro(to: access, isPremium: premium, streams: shown), says, "\(access) \(premium) \(shown)")
        }
        let snapshot = CompanionChecklistSnapshot(phaseTitle: "", phaseRawValue: 0, highlightedIndex: 0, visibleCount: 0, completedCount: 0,
                                                  items: [], hiddenItemCount: 0, shownByPro: true)
        XCTAssertTrue(snapshot.limited(to: .look).shownByPro)
    }

    // MARK: - Letting go

    func testALinkUpTenMinutesWithNoFlightIsLetGoOneByOne() {
        let (leader, host) = makeLeader(own: [1, 2], flying: false)
        let first = connect(1, to: leader)
        leader.checkHealth(now: start)
        let second = connect(2, to: leader, at: at(300))
        leader.receive(command(.ping), on: 1, now: at(300))
        leader.checkHealth(now: at(300))
        leader.receive(command(.ping), on: 1, now: at(601))
        leader.receive(command(.ping), on: 2, now: at(601))
        leader.checkHealth(now: at(601))
        XCTAssertEqual(first.heard.last, .disconnect, "told, so it stops until it is used again")
        XCTAssertFalse(second.isClosed, "connected five minutes ago")
        XCTAssertEqual(host.ended.map(\.1), [.idle(minutes: 10)])
    }

    func testAFlightKeepsTheLinksUp() {
        let (leader, _) = makeLeader(own: [1])
        let phone = connect(1, to: leader)
        for minute in 0...30 {
            leader.receive(command(.ping), on: 1, now: at(Double(minute) * 60))
            leader.checkHealth(now: at(Double(minute) * 60))
        }
        XCTAssertFalse(phone.isClosed)
    }

    func testForgetEndsTheAnswerAndTheConnection() {
        let (leader, host) = makeLeader()
        let guest = connect(2, to: leader), other = connect(3, to: leader)
        leader.answer(.device(2), .work(keep: false), now: start)
        leader.forget([2], now: at(1))
        XCTAssertTrue(guest.isClosed)
        XCTAssertFalse(other.isClosed)
        XCTAssertEqual(host.ended.map(\.1), [.forgotten])
        XCTAssertTrue(leader.roster.guests.isEmpty)
        XCTAssertTrue(leader.roster.refused.isEmpty)
    }

    // MARK: - Answers that outlive a connection

    /// The checkpoint's list gives the same answers back, and one entry it can't read costs that entry alone.
    func testTheAnswersComeBackFromTheCheckpoint() throws {
        let (leader, host) = makeLeader()
        for id in [UInt64.max, 2, 3] { connect(id, to: leader, connection: Int(truncatingIfNeeded: id)) }
        leader.answer(.device(.max), .work(keep: true), now: start)
        leader.answer(.device(2), .look(keep: false), now: start)
        leader.answer(.device(3), .notThisFlight, now: start)
        let kept = try XCTUnwrap(host.kept)
        let read = try JSONDecoder().decode(CompanionFlightAllowances.self, from: JSONEncoder().encode(kept))
        XCTAssertEqual(read, kept)
        let back = CompanionFlightRoster(read, flightID: UUID())
        XCTAssertEqual(back.guests[.max]?.access, .work)
        XCTAssertEqual(back.guests[.max]?.keep, true)
        XCTAssertEqual(back.guests[2]?.access, .look)
        XCTAssertEqual(back.refused, [3])

        let odd = #"[{"device":"2","access":"look","keep":false},{"device":"4","access":"pilot","keep":true},7]"#
        XCTAssertEqual(try JSONDecoder().decode(CompanionFlightAllowances.self, from: Data(odd.utf8)).devices.map(\.device), ["2"])
        XCTAssertEqual(try JSONDecoder().decode(CompanionFlightAllowances.self, from: Data("{}".utf8)).devices, [])
    }

    /// Let in while it was away: it sees the flight once its hello says it can be a guest, never before.
    func testADeviceLetInWhileAwayIsStreamedToAfterItsHello() {
        let (leader, _) = makeLeader()
        connect(7, to: leader)
        leader.answer(.device(7), .notThisFlight, now: start)
        XCTAssertFalse(leader.answer(.device(9), .look(keep: false), now: at(1)), "a device never answered about")
        XCTAssertFalse(leader.answer(.device(7), .own, now: at(1)), "the pilot's own is said to a device that is there")
        XCTAssertTrue(leader.answer(.device(7), .work(keep: true), now: at(1)))

        let back = Follower()
        XCTAssertTrue(leader.open(connection: 20, identity: CompanionPeerIdentity(deviceID: 7, name: nil),
                                  transport: back, now: at(2)))
        XCTAssertEqual(back.link?.access, .waiting)
        XCTAssertNil(back.data?.latitude)
        leader.receive(hello(CompanionProtocol.current), on: 20, now: at(3))
        XCTAssertEqual(back.link?.access, .work)
        XCTAssertEqual(back.link?.keep, true)

        // The same with a build before 6.12.0: it waits, for good.
        leader.answer(.device(7), .notThisFlight, now: at(4))
        leader.answer(.device(7), .look(keep: false), now: at(5))
        let older = connect(7, to: leader, connection: 21, proto: nil, at: at(6))
        XCTAssertEqual(leader.follower(on: 21)?.access, .waiting)
        XCTAssertNil(older.data?.latitude)
    }

    /// Let in already, it takes the place of one that asks, before its hello too.
    func testADeviceLetInWhileAwayHasItsPlace() {
        let (leader, host) = makeLeader(own: [1, 2])
        connect(7, to: leader)
        leader.answer(.device(7), .notThisFlight, now: start)
        leader.answer(.device(7), .look(keep: false), now: start)
        for id in [1, 2, 3] as [UInt64] { connect(id, to: leader) }
        connect(7, to: leader, connection: 20, at: at(1))
        XCTAssertEqual(leader.follower(on: 20)?.access, .look)
        XCTAssertEqual(host.ended.map(\.1), [.refused, .madeWay])
    }

    func testEndingTellsEveryone() {
        let (leader, _) = makeLeader(own: [1, 2])
        let all = [connect(1, to: leader), connect(2, to: leader)]
        leader.endAll()
        XCTAssertTrue(all.allSatisfy { $0.isClosed && $0.heard.last == .disconnect })
        XCTAssertTrue(leader.isEmpty)
    }
}
