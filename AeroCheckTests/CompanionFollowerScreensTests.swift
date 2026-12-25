import XCTest
@testable import AeroCheck

/// What a follower's screen offers, and what it says when it shows no flight. (6.12.0, A.7 step 5)
///
/// The band's roles and the phase list's question are pure; the rest goes through two real managers, one leading and
/// one following, wired to each other with no radio between them.
@MainActor
final class CompanionFollowerScreensTests: XCTestCase {

    // MARK: - A leader and a follower

    /// The device that runs the flight and one that follows it, each its own manager, every frame handed over as the
    /// radio would.
    private final class Pair {
        let leader: CompanionConnectivityManager
        let follower: CompanionConnectivityManager
        let flight: AppState
        let ownState: AppState
        let plans: FlightPlanManager
        /// Held here: the managers keep their data sources weakly.
        private let held: [AnyObject]
        private(set) var connection: Int?
        let id: UInt64

        init(leader: CompanionConnectivityManager, follower: CompanionConnectivityManager, flight: AppState,
             ownState: AppState, plans: FlightPlanManager, held: [AnyObject], id: UInt64) {
            (self.leader, self.follower, self.flight, self.ownState) = (leader, follower, flight, ownState)
            (self.plans, self.held, self.id) = (plans, held, id)
        }

        /// The follower connects. False when it was turned away.
        @MainActor @discardableResult
        func connect() -> Bool {
            follower.currentRole = .viewer
            let generation = follower.connectionGeneration
            let follower = self.follower
            connection = leader.adoptMasterConnection(
                identity: CompanionPeerIdentity(deviceID: id, name: "Friend's iPhone"),
                send: { message in await MainActor.run { _ = follower.handleReceivedMessage(message, generation: generation) } })
            let leader = self.leader, number = connection
            _ = follower.adoptViewerConnection(
                identity: CompanionPeerIdentity(deviceID: 1, name: "Pilot's iPad"), generation: generation,
                send: { message in
                    guard let number else { return }
                    await MainActor.run { _ = leader.handleReceivedMessage(message, generation: number) }
                })
            return connection != nil
        }
    }

    private func makePair(own: Bool = false, id: UInt64 = 7) -> Pair {
        let defaults = makeTestDefaults()
        if own { defaults.set([String(id)], forKey: CompanionAlwaysAllowedDevices.defaultsKey) }
        let leader = CompanionConnectivityManager(defaults: defaults, usesWiFiAware: false)
        let follower = CompanionConnectivityManager(defaults: makeTestDefaults(), usesWiFiAware: false)
        let flight = makeTestAppState(), ownState = makeTestAppState()
        let plans = makeTestPlanManager(), otherPlans = makeTestPlanManager()
        let locations = [LocationManager(), LocationManager()]
        leader.configure(appState: flight, locationManager: locations[0], flightPlanManager: plans)
        follower.configure(appState: ownState, locationManager: locations[1], flightPlanManager: otherPlans)
        leader.currentRole = .master
        flight.settings.selectedRemoteAircraftId = nil
        flight.settings.selectedAircraft = .wt9Dynamic   // bundled: nothing to resolve first
        flight.startFlight()
        addTeardownBlock { @MainActor in
            leader.disconnect()
            follower.disconnect()
            if flight.isFlightActive { flight.cancelFlight() }
        }
        return Pair(leader: leader, follower: follower, flight: flight, ownState: ownState, plans: plans,
                    held: [otherPlans] + locations, id: id)
    }

    private func eventually(within timeout: TimeInterval = 3, _ condition: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return false }
            try await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    // MARK: - The phase list and NEXT (t9)

    /// The follower asks exactly when the Cockpit does, about the same checks, whatever the phase, the pick and the
    /// circuits.
    func testTheFollowerAsksTheCockpitsQuestion() throws {
        let pair = makePair()
        for circuits in [false, true] {
            pair.flight.setCircuitMode(circuits)
            for current in ChecklistPhase.allCases where !current.isSkippedInCircuitMode(circuits) {
                pair.flight.currentPhase = current
                for ticked in [0, 1] {
                    pair.flight.currentHighlightedItem = [current: ticked]
                    let sent = try JSONDecoder().decode(
                        CompanionChecklistSnapshot.self,
                        from: JSONEncoder().encode(CompanionConnectivityManager.checklistSnapshot(of: pair.flight, mayStreamItemText: false)))
                    for target in ChecklistPhase.allCases where target != current {
                        let name = "\(current) to \(target), circuits \(circuits), \(ticked) ticked"
                        XCTAssertEqual(CompanionJump.isOffered(target, from: current, circuits: circuits, isOlder: false),
                                       !target.isSkippedInCircuitMode(circuits), name)
                        guard !target.isSkippedInCircuitMode(circuits) else { continue }
                        let question = CompanionJump.question(to: target, in: sent)
                        XCTAssertEqual(question != nil, pair.flight.jumpNeedsQuestion(to: target), name)
                        guard let question else { continue }
                        let untouched = pair.flight.checkIsUntouched(current)
                        XCTAssertEqual(question.checks, (untouched ? [current] : []) + pair.flight.checksPassed(jumpingTo: target), name)
                        XCTAssertEqual(question.leavingOpenItems, untouched ? 0 : pair.flight.openItems(in: current).count, name)
                    }
                }
            }
        }
    }

    /// "They were already done" marks them; anything else, a word this build doesn't know included, defers them.
    func testAJumpKeepsWhatItPasses() {
        for (answer, deferred) in [("done", false), ("defer", true), ("none", true), ("later", true)] {
            let pair = makePair()
            CompanionConnectivityManager.apply(.jumpToPhase(phaseRawValue: ChecklistPhase.taxi.rawValue, openItems: answer),
                                               appState: pair.flight, flightPlanManager: pair.plans)
            XCTAssertEqual(pair.flight.currentPhase, .taxi, answer)
            XCTAssertEqual(pair.flight.deferredChecks.contains(.engineStart), deferred, answer)
        }
        let pair = makePair()
        CompanionConnectivityManager.apply(.jumpToPhase(phaseRawValue: 99, openItems: "defer"), appState: pair.flight,
                                           flightPlanManager: pair.plans)
        XCTAssertEqual(pair.flight.currentPhase, .preflight, "no such phase")
    }

    /// NEXT tapped on two devices at once: one phase on, not two.
    func testNextCountsOnceOutOfThePhaseItWasTappedIn() {
        let pair = makePair()
        let next = CompanionCommand.nextPhase(phaseRawValue: ChecklistPhase.preflight.rawValue)
        for _ in 0..<2 { CompanionConnectivityManager.apply(next, appState: pair.flight, flightPlanManager: pair.plans) }
        XCTAssertEqual(pair.flight.currentPhase, .beforeEngineStart)
    }

    /// Only the pilot's own device goes to another check, and only it is sent the list.
    func testAGuestHasNoPhaseList() {
        let pair = makePair()
        let whole = CompanionConnectivityManager.checklistSnapshot(of: pair.flight, mayStreamItemText: true)
        XCTAssertEqual(whole.limited(to: .own).phaseList?.statuses.count, ChecklistPhase.allCases.count)
        for access: CompanionLinkStatus.Access in [.look, .work] {
            XCTAssertNil(whole.limited(to: access).phaseList)
            for command: CompanionCommand in [.jumpToPhase(phaseRawValue: 3, openItems: "none"), .nextPhase(phaseRawValue: 0)] {
                XCTAssertFalse(command.right.isGranted(to: access))
                XCTAssertTrue(command.right.isGranted(to: .own))
            }
        }
    }

    /// From a device before 6.12.0: no list in its snapshot, so its neighbours only, each its old command.
    func testAnOlderDeviceTakesItsNeighboursOnly() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(
            CompanionConnectivityManager.checklistSnapshot(of: makePair().flight, mayStreamItemText: true))) as? [String: Any])
        json.removeValue(forKey: "phaseList")
        let older = try JSONDecoder().decode(CompanionChecklistSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(older.phaseList)
        XCTAssertFalse(older.items.isEmpty, "the rest still reads")
        let offered = ChecklistPhase.allCases.filter {
            CompanionJump.isOffered($0, from: .climb, circuits: false, isOlder: true)
        }
        XCTAssertEqual(offered, [.lineUp, .cruise])
    }

    // MARK: - The four buttons

    private func checklist(_ phase: ChecklistPhase = .cruise, done: Int = 0, of count: Int = 3, memory: Bool = false,
                           newCircuit: Bool = false) -> CompanionChecklistSnapshot {
        CompanionChecklistSnapshot(
            phaseTitle: phase.title, phaseRawValue: phase.rawValue, highlightedIndex: done, visibleCount: count,
            completedCount: done, items: [], hiddenItemCount: 0, supportsDefer: true, memoryCheck: memory,
            supportsMemoryConfirm: true, supportsFlightCues: true, offersNewCircuit: newCircuit)
    }

    private func roles(_ page: CockpitPage, _ access: CompanionLinkStatus.Access, _ checklist: CompanionChecklistSnapshot?,
                       slot action: CheckSlot.Action? = .showChecklist, lost: Bool = false,
                       divert: Bool = true) -> [CompanionSlotRole]? {
        CompanionBandRoles.make(
            page: page, access: access, isLost: lost, checklist: checklist,
            slot: action.map { CheckSlot(phase: .cruise, line: .items(2), icon: .list, tone: .due, action: $0) },
            divertOffered: divert)
    }

    /// The Cockpit's places: the slot, CHECK or MARK, DEFER or Divert, More. (UX11-18)
    func testTheButtonsTakeTheCockpitsPlaces() {
        let open = checklist(), done = checklist(done: 3)
        XCTAssertEqual(roles(.checklist, .own, open), [.checkSlot(takesTap: true), .check, .deferItem(enabled: true), .more])
        XCTAssertEqual(roles(.checklist, .own, done), [.checkSlot(takesTap: true), .next, .deferItem(enabled: false), .more])
        XCTAssertEqual(roles(.checklist, .own, checklist(of: 0, memory: true))?[1], .memoryDone)
        XCTAssertEqual(roles(.route, .own, open), [.checkSlot(takesTap: true), .mark, .divert(enabled: true), .more])
        XCTAssertEqual(roles(.route, .own, open, divert: false)?[2], .divert(enabled: false))
        XCTAssertEqual(roles(.route, .own, open, slot: nil)?[0], .empty)
        for page in [CockpitPage.checklist, .route] {
            XCTAssertEqual(roles(page, .own, checklist(.afterLanding, done: 3, newCircuit: true))?[1], .newCircuit)
        }
        XCTAssertEqual(roles(.checklist, .own, checklist(.hangar, done: 3))?[1], .pilotGoesOn, "END FLIGHT is the pilot's")
        XCTAssertEqual(roles(.checklist, .own, nil)?[1], .empty, "no checklist yet")
    }

    /// A guest who works: CHECK, DEFER, MARK; never on to the next check, nor a diversion. One who looks: no button.
    func testAGuestsButtons() {
        XCTAssertEqual(roles(.checklist, .work, checklist()), [.checkSlot(takesTap: true), .check, .deferItem(enabled: true), .more])
        XCTAssertEqual(roles(.checklist, .work, checklist(done: 3))?[1], .pilotGoesOn)
        XCTAssertEqual(roles(.route, .work, checklist()), [.checkSlot(takesTap: true), .mark, .empty, .more])
        XCTAssertEqual(roles(.route, .work, checklist(), slot: .confirmFromMemory)?[0], .checkSlot(takesTap: true))
        XCTAssertEqual(roles(.route, .work, checklist(), slot: .advance)?[0], .checkSlot(takesTap: false))
        for access: CompanionLinkStatus.Access in [.look, .waiting, .refused, .full, .update] {
            XCTAssertNil(roles(.checklist, access, checklist()), "\(access)")
        }
    }

    /// While the link is lost every button that would send says so; More stays, for the nav log. (UX11-15)
    func testALostLinkSaysNotSentInEveryPlaceThatSends() {
        XCTAssertEqual(roles(.checklist, .own, checklist(), lost: true), [.notSent, .notSent, .notSent, .more])
        XCTAssertEqual(roles(.route, .own, checklist(), lost: true), [.notSent, .notSent, .notSent, .more])
        XCTAssertEqual(roles(.route, .work, checklist(), lost: true), [.notSent, .notSent, .empty, .more])
        XCTAssertNil(roles(.route, .look, checklist(), lost: true), "nothing to send, nothing to say")
    }

    /// Turning the page under the thumb: MARK and Divert take no tap for a moment.
    func testMarkTakesNoTapFromTheCheckBeforeIt() {
        XCTAssertTrue(CompanionBandRoles.holdsTaps(from: .check, to: .mark))
        XCTAssertTrue(CompanionBandRoles.holdsTaps(from: .deferItem(enabled: true), to: .divert(enabled: true)))
        XCTAssertFalse(CompanionBandRoles.holdsTaps(from: .mark, to: .check))
        XCTAssertFalse(CompanionBandRoles.holdsTaps(from: .divert(enabled: false), to: .divert(enabled: true)))
    }

    // MARK: - The age of what is shown

    func testTheLinkIsLostAfterFiveSecondsOrWithNoConnection() {
        let heard = Date(timeIntervalSince1970: 1_000)
        XCTAssertFalse(CompanionLinkAge.isLost(connected: true, receivedAt: heard, now: heard.addingTimeInterval(4)))
        XCTAssertTrue(CompanionLinkAge.isLost(connected: true, receivedAt: heard, now: heard.addingTimeInterval(6)))
        XCTAssertTrue(CompanionLinkAge.isLost(connected: false, receivedAt: heard, now: heard), "nothing goes out")
        XCTAssertEqual(CompanionLinkAge.seconds(since: heard, now: heard.addingTimeInterval(12.9)), 12)
        XCTAssertEqual(CompanionLinkAge.seconds(since: heard, now: heard.addingTimeInterval(-5)), 0, "the clock set back")
    }

    // MARK: - No flight to show, and why

    func testEachReasonHasItsOwnScreen() {
        func reason(_ access: CompanionLinkStatus.Access) -> CompanionNoFlight {
            var data = CompanionFlightData.withheld(access, app: nil, at: Date())
            data.link = CompanionLinkStatus(access: access)
            return CompanionNoFlight(status: CompanionFollowedLink(data), isConnected: true)
        }
        XCTAssertEqual([.waiting, .refused, .full, .update, .own].map(reason),
                       [.waiting, .refused, .full, .update, .noFlight(leaderIsOlder: false)])
        XCTAssertEqual(CompanionNoFlight(status: nil, isConnected: true), .connecting)
        let titles = [.waiting, .refused, .full, .update, .noFlight(leaderIsOlder: true), .connecting]
            .map { (reason: CompanionNoFlight) in reason.title("Pilot's iPad") }
        XCTAssertEqual(Set(titles).count, titles.count)
    }

    /// A guest who looks, a flight flown and ended on the leader: what its screen then has. The leader lets its guests go
    /// with the flight, so the end has to be said, or it reads as being sent away. (6.12.0, g7)
    func testTheEndOfTheFlightReachesAGuest() async throws {
        for (ends, name) in [(true, "ended"), (false, "abandoned")] {
            let pair = makePair()
            XCTAssertTrue(pair.connect())
            let asks = try await eventually { pair.leader.pendingAuthorization?.canBeGuest == true }
            XCTAssertTrue(asks, name)
            XCTAssertTrue({ pair.leader.answer(.device(pair.id), .look(keep: ends)); return true }(), name)
            let onTheGround = try await eventually { pair.follower.lastReceivedData?.isFlightActive == true }
            XCTAssertTrue(onTheGround, name)
            pair.flight.lineUpTime = Date().addingTimeInterval(-1_800)
            pair.flight.landingTime = Date()
            let landed = try await eventually { pair.follower.passengerRecord.isFlown }
            XCTAssertTrue(landed, name)
            XCTAssertNil(pair.follower.passengerClosing, name)
            if ends { pair.flight.endFlight() } else { pair.flight.cancelFlight() }
            let over = try await eventually { pair.follower.lastReceivedData?.isFlightActive == false }
            XCTAssertTrue(over, name)
            XCTAssertEqual(pair.follower.passengerClosing != nil, ends, name)
            if ends {
                // The line, as the logbook has it: the aircraft, and the landing.
                let summary = try XCTUnwrap(pair.follower.passengerClosing?.summary)
                XCTAssertEqual(summary, CompanionFlightSummary(flight: try XCTUnwrap(pair.flight.flights.first)))
                XCTAssertNotNil(summary.landing)
                XCTAssertTrue(pair.ownState.keepFollowedFlight(summary, as: .coPilot, pilotInCommand: "A. Pilot"))
                XCTAssertEqual(pair.ownState.flights.count, 1)
            }
            XCTAssertEqual(pair.follower.lastReceivedData?.aircraftRegistration, "", "\(name): and nothing more of the flight")
            // The pilot who has just parked is not asked about the devices the flight let go.
            XCTAssertNil(pair.leader.pendingAuthorization, name)
        }
    }

    /// With no route to name it, the aircraft is the flight's own: a follower read "---".
    func testAFlightWithoutARouteStillNamesItsAircraft() async throws {
        let pair = makePair()
        let registration = try XCTUnwrap(pair.flight.currentFlight?.aircraftRegistration)
        XCTAssertFalse(registration.isEmpty)
        pair.connect()
        _ = try await eventually { pair.leader.followers.first?.version == .current }
        pair.leader.answer(.device(7), .look(keep: false))
        let named = try await eventually { pair.follower.lastReceivedData?.aircraftRegistration == registration }
        XCTAssertTrue(named)
    }

    /// Connects, waits, is let in, is ended: each on the follower's side.
    func testAFollowerHearsTheAnswerAndTheEnd() async throws {
        let pair = makePair()
        XCTAssertTrue(pair.connect())
        let waits = try await eventually { pair.follower.leaderLink?.status?.access == .waiting }
        XCTAssertTrue(waits)
        XCTAssertFalse(pair.follower.canSend(.startChronometer))
        let asked = try await eventually { pair.leader.followers.first?.version == .current }
        XCTAssertTrue(asked)
        pair.leader.answer(.device(7), .work(keep: false))
        let follows = try await eventually { pair.follower.canSend(.startChronometer) }
        XCTAssertTrue(follows)
        XCTAssertFalse(pair.follower.canSend(.nextPhase(phaseRawValue: 0)), "a guest")

        pair.leader.answer(.device(7), .notThisFlight)
        let told = try await eventually { pair.follower.turnedAway != nil }
        XCTAssertTrue(told)
        XCTAssertEqual(pair.follower.turnedAway, CompanionTurnedAway(deviceID: 1, name: "Pilot's iPad", access: .refused))
        XCTAssertEqual(pair.follower.connectionState, .disconnected, "not looking again on its own")

        // Closed: the phone is its owner's again, and the next try, which it makes by itself, says nothing.
        pair.follower.closeTurnedAway()
        XCTAssertFalse(pair.connect(), "kept out")
        let over = try await eventually { pair.follower.connectionState == .disconnected }
        XCTAssertTrue(over)
        XCTAssertNil(pair.follower.turnedAway)
    }

    /// "Try again" is answered on the screen it was tapped on, a second no included; let in, the screen goes.
    func testTryAgainIsAnsweredWhereItWasAsked() async throws {
        let pair = makePair()
        pair.connect()
        _ = try await eventually { pair.leader.followers.first?.version == .current }
        pair.leader.answer(.device(7), .notThisFlight)
        _ = try await eventually { pair.follower.turnedAway != nil }

        pair.follower.askToFollowAgain()
        XCTAssertEqual(pair.follower.turnedAway?.isAsking, true)
        pair.connect()
        let saidAgain = try await eventually { pair.follower.turnedAway?.isAsking == false }
        XCTAssertTrue(saidAgain)

        pair.leader.answer(.device(7), .look(keep: false))   // the pilot takes the End back
        pair.follower.askToFollowAgain()
        XCTAssertTrue(pair.connect())
        let letIn = try await eventually { pair.follower.leaderLink?.status?.access == .look }
        XCTAssertTrue(letIn)
        XCTAssertNil(pair.follower.turnedAway)
    }

    /// The whole way: a pick on the pilot's own second screen moves the flight, and comes back in the next snapshot.
    func testAJumpFromTheOwnDeviceMovesTheFlight() async throws {
        let pair = makePair(own: true)
        pair.connect()
        let ready = try await eventually { pair.follower.lastReceivedChecklist?.phaseList != nil && pair.follower.canSend(.ping) }
        XCTAssertTrue(ready)
        pair.follower.sendCommand(.jumpToPhase(phaseRawValue: ChecklistPhase.taxi.rawValue, openItems: "done"))
        let moved = try await eventually {
            pair.follower.lastReceivedChecklist?.phaseRawValue == ChecklistPhase.taxi.rawValue
        }
        XCTAssertTrue(moved)
        XCTAssertEqual(pair.flight.currentPhase, .taxi)
        XCTAssertTrue(pair.flight.deferredChecks.isEmpty)
    }
}
