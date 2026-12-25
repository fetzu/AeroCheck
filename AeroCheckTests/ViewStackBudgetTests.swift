import CoreLocation
import SwiftUI
import UIKit
import XCTest
@testable import AeroCheck

/// The map and the Cockpit must render well inside the main-thread stack of an iPhone or iPad (1 MB).
///
/// Built as one inline value, the map took more than all of it (about 1.5 MB in a Debug build and a
/// little over 1 MB in Release, with Xcode 27 on iOS 27), and the app crashed on the stack guard
/// (EXC_BAD_ACCESS, code=2) whenever a map appeared (6.0.1, see `SeparateView`). The simulator gives
/// its main thread 8 MB, so the crash never shows there: these tests measure the stack a first render
/// uses instead (in the Debug build the tests run, the heavier of the two), and fail past half the
/// device's, which leaves room for the frames above the render and for the screens to grow.
@MainActor
final class ViewStackBudgetTests: XCTestCase {

    /// An iPhone's or iPad's main thread.
    private static let deviceMainThreadStack = 1 << 20
    private static let budget = deviceMainThreadStack / 2

    /// Plan › Map, as `GroundView` embeds it: the map, its controls and the bottom panel, on an iPad in
    /// portrait. This is the render that overflowed.
    func testPlanMapRendersWithinHalfTheDeviceStack() {
        let services = makeServices()
        let used = StackProbe.bytesUsed {
            render(NavigationMapView(isPresented: .constant(true), showsCloseButton: false, chrome: .plan,
                                     onShowRoutes: {}),
                   services: services, size: CGSize(width: 820, height: 1_180))
        }
        XCTAssertLessThan(used, Self.budget, "Plan › Map used \(used / 1_024) KB of stack")
    }

    /// Plan › Map with the aerodrome procedures on (6.2.0): their follower on the map's body, and the
    /// content passed to the representable.
    func testPlanMapWithTheAerodromeProceduresRendersWithinHalfTheDeviceStack() {
        let services = makeServices()
        services.appState.settings.showVFRCircuitsOnMap = true
        services.appState.settings.showVFRRoutesOnMap = true
        services.appState.settings.showNonPoweredCircuitsOnMap = true
        let used = StackProbe.bytesUsed {
            render(NavigationMapView(isPresented: .constant(true), showsCloseButton: false, chrome: .plan,
                                     onShowRoutes: {}),
                   services: services, size: CGSize(width: 820, height: 1_180))
        }
        XCTAssertLessThan(used, Self.budget, "Plan › Map with the procedures used \(used / 1_024) KB of stack")
    }

    /// The same map in landscape: the side column instead of the bottom panel.
    func testLandscapeMapRendersWithinHalfTheDeviceStack() {
        let services = makeServices()
        let used = StackProbe.bytesUsed {
            render(NavigationMapView(isPresented: .constant(true), showsCloseButton: false, chrome: .plan),
                   services: services, size: CGSize(width: 1_180, height: 820))
        }
        XCTAssertLessThan(used, Self.budget, "the landscape map used \(used / 1_024) KB of stack")
    }

    /// The Cockpit on its checklist, on an iPad in portrait: the header, the phase bar, the page bar
    /// and the checklist.
    func testCockpitChecklistRendersWithinHalfTheDeviceStack() {
        let services = makeServices()
        startFlight(services.appState, stepByStep: true)
        XCTAssertEqual(services.appState.currentPhase, .preflight)

        let used = StackProbe.bytesUsed {
            render(FlightView(), services: services, size: CGSize(width: 820, height: 1_180))
        }
        XCTAssertLessThan(used, Self.budget, "the Cockpit's checklist used \(used / 1_024) KB of stack")
    }

    /// The Cockpit on its map, in cruise with the checklist worked through: the Cockpit and the map in
    /// its page, as flown.
    func testCockpitMapRendersWithinHalfTheDeviceStack() {
        let services = makeServices()
        // Without step-by-step checking a phase counts as worked through, so the Cockpit shows the map.
        startFlight(services.appState, stepByStep: false)
        services.appState.goToPhase(.cruise)
        XCTAssertEqual(services.appState.currentPhase, .cruise)

        let used = StackProbe.bytesUsed {
            render(FlightView(), services: services, size: CGSize(width: 820, height: 1_180))
        }
        XCTAssertLessThan(used, Self.budget, "the Cockpit's map used \(used / 1_024) KB of stack")
    }

    /// The Cockpit on its map on an iPad on its side (6.2): the portrait frame, wider, the act band under
    /// the map, no side column.
    func testCockpitMapOnItsSideRendersWithinHalfTheDeviceStack() {
        let services = makeServices()
        startFlight(services.appState, stepByStep: false)
        services.appState.goToPhase(.cruise)

        let used = StackProbe.bytesUsed {
            render(FlightView(), services: services, size: CGSize(width: 1_180, height: 820))
        }
        XCTAssertLessThan(used, Self.budget, "the Cockpit's map on its side used \(used / 1_024) KB of stack")
    }

    /// The Cockpit on its chart with a state in the status slot (6.2, PR 4): UNDO with its countdown after a
    /// check done from memory, and CHART OFFLINE (no network here, no cache) with a route armed, on an iPad
    /// in portrait and on its side.
    func testCockpitMapWithAStatusShowingRendersWithinHalfTheDeviceStack() {
        for (size, name) in [(CGSize(width: 820, height: 1_180), "iPad portrait"),
                             (CGSize(width: 1_180, height: 820), "iPad on its side")] {
            let undo = makeServices()
            startFlight(undo.appState, stepByStep: true)
            undo.appState.settings.learningMode = false
            undo.appState.currentPhase = .landing
            undo.appState.confirmMemoryCheck()
            XCTAssertNotNil(NavUndoOffer.shown(in: undo.appState, flightPlanManager: undo.flightPlanManager, cockpitNav: nil, flightOnly: true), "UNDO offered")
            let withUndo = StackProbe.bytesUsed {
                render(FlightView(initialPage: .map), services: undo, size: size)
            }
            XCTAssertLessThan(withUndo, Self.budget, "the Cockpit's chart with UNDO, \(name), used \(withUndo / 1_024) KB of stack")

            let offline = makeServices()
            startFlight(offline.appState, stepByStep: false)
            offline.appState.goToPhase(.descent)
            armRoute(offline.flightPlanManager, waypoints: 6)
            let withState = StackProbe.bytesUsed {
                render(FlightView(initialPage: .map), services: offline, size: size)
            }
            XCTAssertLessThan(withState, Self.budget, "the Cockpit's chart with CHART OFFLINE, \(name), used \(withState / 1_024) KB of stack")
        }
    }

    /// The Cockpit on ROUTE in cruise with a route of six waypoints (6.2): the DEST line, the legs beside
    /// the radio, Emergency under them, the act band, on an iPad in portrait and on its side, and at a
    /// phone's width.
    func testCockpitRouteRendersWithinHalfTheDeviceStack() {
        for (size, name) in [(CGSize(width: 820, height: 1_180), "iPad portrait"),
                             (CGSize(width: 1_180, height: 820), "iPad on its side"),
                             (CGSize(width: 402, height: 874), "phone width")] {
            let services = makeServices()
            startFlight(services.appState, stepByStep: false)
            services.appState.goToPhase(.cruise)
            armRoute(services.flightPlanManager, waypoints: 6)

            let used = StackProbe.bytesUsed {
                render(FlightView(initialPage: .route), services: services, size: size)
            }
            XCTAssertLessThan(used, Self.budget, "the Cockpit's ROUTE (\(name)) used \(used / 1_024) KB of stack")
        }
    }

    /// The Cockpit in cruise with a route of six waypoints, on CHECKLIST and on MAP (6.2, the read band):
    /// NEXT with its figures in the strip and NOW | NEXT under it, over each page, on an iPad in portrait
    /// and on its side, and the phone's next line and NOW line at a phone's width.
    func testCockpitInCruiseWithARouteRendersWithinHalfTheDeviceStack() {
        for page in [CockpitPage.checklist, .map] {
            for (size, name) in [(CGSize(width: 820, height: 1_180), "iPad portrait"),
                                 (CGSize(width: 1_180, height: 820), "iPad on its side"),
                                 (CGSize(width: 402, height: 874), "phone width")] {
                let services = makeServices()
                startFlight(services.appState, stepByStep: false)
                services.appState.goToPhase(.cruise)
                armRoute(services.flightPlanManager, waypoints: 6)

                let used = StackProbe.bytesUsed {
                    render(FlightView(initialPage: page), services: services, size: size)
                }
                XCTAssertLessThan(used, Self.budget, "the Cockpit in cruise with a route, \(page), \(name), used \(used / 1_024) KB of stack")
            }
        }
    }

    /// The Cockpit on a phone on its side (6.2, PR 5): the page on the left, the column on the right with
    /// the header row, the picker, the strip, the next and NOW lines (one line under 400 pt tall) and the act
    /// band two by two, on CHECKLIST, MAP and ROUTE, at an iPhone 17's and a Pro Max's sizes.
    func testCockpitOnAPhoneOnItsSideRendersWithinHalfTheDeviceStack() {
        for page in [CockpitPage.checklist, .map, .route] {
            for (size, name) in [(CGSize(width: 796, height: 382), "iPhone 17, merged line"),
                                 (CGSize(width: 878, height: 420), "Pro Max, two lines")] {
                let services = makeServices()
                startFlight(services.appState, stepByStep: false)
                services.appState.goToPhase(.cruise)
                armRoute(services.flightPlanManager, waypoints: 6)

                let used = StackProbe.bytesUsed {
                    render(FlightView(initialPage: page), services: services, size: size)
                }
                XCTAssertLessThan(used, Self.budget, "the Cockpit on its side, \(page), \(name), used \(used / 1_024) KB of stack")
            }
        }
    }

    /// The Cockpit on its checklist in cruise with FREDA counting in the act band's first slot (6.2):
    /// the page the pilot picked over the map the flight shows.
    func testCockpitChecklistWithFredaCountingRendersWithinHalfTheDeviceStack() {
        let services = makeServices()
        startFlight(services.appState, stepByStep: true)
        services.appState.currentPhase = .cruise
        services.appState.markLastItemComplete(learningMode: services.appState.effectiveLearningMode)
        services.appState.evaluateFreda(now: Date())
        XCTAssertTrue(services.appState.freda.isRunning && !services.appState.fredaDue, "FREDA counting")

        let used = StackProbe.bytesUsed {
            render(FlightView(initialPage: .checklist), services: services, size: CGSize(width: 820, height: 1_180))
        }
        XCTAssertLessThan(used, Self.budget, "the Cockpit's checklist with FREDA counting used \(used / 1_024) KB of stack")
    }

    /// The Cockpit on its map in landing with the Memory test on: the check slot, then GO AROUND and
    /// TOUCH-AND-GO, in the act band. (6.1; the band 6.2)
    func testCockpitMapWithTheCheckSlotRendersWithinHalfTheDeviceStack() {
        let services = makeServices()
        startFlight(services.appState, stepByStep: true)
        services.appState.settings.learningMode = false
        services.appState.currentPhase = .landing
        XCTAssertTrue(services.appState.isMemoryCheck(.landing), "the WT9 lands from memory")

        let used = StackProbe.bytesUsed {
            render(FlightView(), services: services, size: CGSize(width: 820, height: 1_180))
        }
        XCTAssertLessThan(used, Self.budget, "the Cockpit's map with the check slot used \(used / 1_024) KB of stack")
    }

    /// The Cockpit on its map in cruise with FREDA due: the check slot's FREDA, and the map as flown in
    /// cruise. (6.1)
    func testCockpitMapWithFredaDueRendersWithinHalfTheDeviceStack() {
        let services = makeServices()
        startFlight(services.appState, stepByStep: true)
        services.appState.currentPhase = .cruise
        services.appState.markLastItemComplete(learningMode: services.appState.effectiveLearningMode)
        services.appState.evaluateFreda(now: Date().addingTimeInterval(FredaSchedule.interval + 1))
        XCTAssertTrue(services.appState.fredaDue)

        let used = StackProbe.bytesUsed {
            render(FlightView(), services: services, size: CGSize(width: 820, height: 1_180))
        }
        XCTAssertLessThan(used, Self.budget, "the Cockpit's map with FREDA due used \(used / 1_024) KB of stack")
    }

    /// The Cockpit on its checklist at line up with the Memory test on: ✓ DONE · NEXT in the thumb bar. (6.1)
    func testCockpitChecklistWithTheOneTapRendersWithinHalfTheDeviceStack() {
        let services = makeServices()
        startFlight(services.appState, stepByStep: true)
        services.appState.settings.learningMode = false
        services.appState.currentPhase = .lineUp
        XCTAssertNotNil(services.appState.memoryConfirmationMovesTo, "the WT9 lines up from memory")

        let used = StackProbe.bytesUsed {
            render(FlightView(), services: services, size: CGSize(width: 820, height: 1_180))
        }
        XCTAssertLessThan(used, Self.budget, "the Cockpit's checklist with the one tap used \(used / 1_024) KB of stack")
    }

    /// The Cockpit on its map from circuit height (6.1, cues): the landing check shown in the slot, GO
    /// AROUND and TOUCH-AND-GO beside it, from the approach phase.
    func testCockpitMapFromCircuitHeightRendersWithinHalfTheDeviceStack() {
        let services = makeServices()
        startFlight(services.appState, stepByStep: true)
        services.appState.settings.learningMode = false
        services.appState.currentPhase = .approach
        services.appState.noteFlightCue(FlightCueEvent(kind: .leg, time: Date().addingTimeInterval(-900), implied: false, aerodrome: nil))
        services.appState.noteFlightCue(FlightCueEvent(kind: .fired(.circuit), time: Date(), implied: false, aerodrome: nil))
        XCTAssertTrue(services.appState.landingCheckShown)

        let used = StackProbe.bytesUsed {
            render(FlightView(), services: services, size: CGSize(width: 820, height: 1_180))
        }
        XCTAssertLessThan(used, Self.budget, "the Cockpit's map from circuit height used \(used / 1_024) KB of stack")
    }

    /// The Cockpit with the landed card up over it (6.1, M4).
    func testCockpitWithTheLandedCardRendersWithinHalfTheDeviceStack() {
        let services = makeServices()
        startFlight(services.appState, stepByStep: true)
        services.appState.currentPhase = .landing
        services.appState.presentLandedCard(touchdown: Date().addingTimeInterval(-40), aerodrome: "LSZQ")
        XCTAssertNotNil(services.appState.landedCard)

        let used = StackProbe.bytesUsed {
            render(FlightView(), services: services, size: CGSize(width: 820, height: 1_180))
        }
        XCTAssertLessThan(used, Self.budget, "the Cockpit with the landed card used \(used / 1_024) KB of stack")
    }

    /// The Companion iPhone's NAV screen in the Cockpit's frame (6.2.0): the read band over the mode
    /// switch, DEST, the legs and the radio of a six-waypoint route, Emergency, and the act band with the
    /// iPad's check slot, at a phone's size.
    func testCompanionNavRendersWithinHalfTheDeviceStack() throws {
        let services = makeServices()
        let plans = services.flightPlanManager
        armRoute(plans, waypoints: 6)
        var plan = try XCTUnwrap(plans.activeFlightPlan)
        plan.currentWaypointIndex = 2
        let companion = CompanionConnectivityManager(defaults: makeTestDefaults(), usesWiFiAware: false)
        companion.currentRole = .viewer
        companion.connectionState = .connected
        companion.connectedDeviceName = "iPad"
        companion.lastFlightPlanSnapshot = CompanionConnectivityManager.flightPlanSnapshot(of: plan)
        companion.lastReceivedData = CompanionFlightData(
            isFlightActive: true, currentPhase: "CRUISE", currentPhaseRawValue: ChecklistPhase.cruise.rawValue,
            isCircuitMode: false, engineStartTime: Date().addingTimeInterval(-1_800),
            lineUpTime: Date().addingTimeInterval(-1_500), landingTime: nil, alwaysUseUTC: false,
            latitude: 47.20, longitude: 7.03, speedMPS: 53.5, altitudeFeet: 4_500, courseDegrees: 180,
            gpsSignalStatus: "good", ownGPSAvailable: true, gpsSource: "own", cockpitThemeMode: "day",
            currentWaypointIndex: 2, chronometerStartTime: Date().addingTimeInterval(-101), chronometerElapsed: 101,
            aircraftRegistration: "F-HVXA", aircraftType: "WT9 Dynamic", timestamp: Date(),
            nowFrequency: CompanionFrequency(station: "Geneva Info", frequency: "126.350"),
            nextFrequency: CompanionFrequency(station: "LSGC AFIS", frequency: "120.155"))
        let slot = CheckSlot(phase: .cruise, line: .items(2), icon: .list, tone: .due, action: .showChecklist)
        companion.lastReceivedChecklist = CompanionChecklistSnapshot(
            phaseTitle: "Cruise", phaseRawValue: ChecklistPhase.cruise.rawValue, highlightedIndex: 0, visibleCount: 2,
            completedCount: 0, items: [], hiddenItemCount: 0, checkSlotData: try JSONEncoder().encode(slot),
            supportsFlightCues: true)

        let used = StackProbe.bytesUsed {
            render(CompanionFlightView(initialPage: .route), services: services, size: CGSize(width: 402, height: 874),
                   companion: companion)
        }
        XCTAssertLessThan(used, Self.budget, "the Companion's NAV used \(used / 1_024) KB of stack")
        // An iPad that follows: the Cockpit's read band and the wide page. (6.12.0)
        for page in [CockpitPage.route, .checklist, .map] {
            let wide = StackProbe.bytesUsed {
                render(CompanionFlightView(initialPage: page), services: services, size: CGSize(width: 820, height: 1_180),
                       companion: companion)
            }
            XCTAssertLessThan(wide, Self.budget, "the follower's \(page) on an iPad used \(wide / 1_024) KB of stack")
        }

        // A guest who looks: the passenger's screen on a phone and an iPad, and the flight once over. (6.12.0)
        companion.lastReceivedData?.link = CompanionLinkStatus(access: .look, keep: true)
        var record = PassengerRecord()
        if var data = companion.lastReceivedData {
            for i in 0..<50 {
                data.latitude = 47.4 - Double(i) * 0.01
                record.add(data, plan: companion.lastFlightPlanSnapshot, at: Date().addingTimeInterval(Double(i) * 10 - 600))
            }
        }
        for size in [CGSize(width: 402, height: 874), CGSize(width: 820, height: 1_180)] {
            let passenger = StackProbe.bytesUsed {
                render(CompanionFlightView(), services: services, size: size, companion: companion)
            }
            XCTAssertLessThan(passenger, Self.budget, "the passenger's screen used \(passenger / 1_024) KB of stack")
            let closing = StackProbe.bytesUsed {
                render(PassengerClosing(record: record, onClose: {}), services: services, size: size, companion: companion)
            }
            XCTAssertLessThan(closing, Self.budget, "the passenger's closing screen used \(closing / 1_024) KB of stack")
        }
    }

    /// A flight's page in the Flight Log with its checks (6.1, the debrief): an owed climb, a landing
    /// "not sure", FREDA missed once. (The Logbook's trend card sits in a `List` row, which `ImageRenderer`
    /// can't host: it traps tearing the list down, whatever the content.)
    func testFlightDetailWithItsChecksRendersWithinHalfTheDeviceStack() {
        let services = makeServices()
        let flight = Self.debriefedFlight(start: Date().addingTimeInterval(-7_200))

        let used = StackProbe.bytesUsed {
            render(FlightDetailView(flight: flight), services: services, size: CGSize(width: 820, height: 1_180))
        }
        XCTAssertLessThan(used, Self.budget, "the flight's page with its checks used \(used / 1_024) KB of stack")
    }

    // MARK: - The ground screens 6.11.0 added or grew (review ST11-43)

    /// An invented two-seater for the sheets: no real aircraft's figures.
    private static func inventedAircraft() -> AircraftMassBalance {
        try! JSONDecoder().decode(AircraftMassBalance.self, from: Data("""
        { "schema": 1, "aircraftId": "test-own", "registration": "T-EST1", "revision": 0, "updated": "2026-11-01",
          "units": { "mass": "kg", "arm": "m", "fuel": "l" },
          "limits": { "maxTakeoff": 600 },
          "categories": [ { "id": "normal", "maxTakeoff": 600, "envelope": [[2.70, 400], [2.70, 600], [2.85, 600], [2.85, 400]] } ],
          "stations": [ { "id": "row1", "kind": "seats", "arm": 3.10, "layout": "side-by-side",
                          "seats": [ { "id": "pilot", "role": "pilot" }, { "id": "passenger", "role": "passenger" } ] },
                        { "id": "baggage", "kind": "baggage", "arm": 3.80, "max": 40 },
                        { "id": "fuel", "kind": "fuel", "arm": 2.50, "usable": 90, "density": 0.72 } ],
          "empty": { "mass": 330, "moment": 867.9, "date": "2025-03-10" },
          "sources": [] }
        """.utf8))
    }

    /// An invented load past the MTOM: OUTSIDE LIMITS, the verdict's tallest state with its failure lines.
    private static let heavyLoad = MassBalanceLoad(seats: ["pilot": .person(kg: 110), "passenger": .person(kg: 120)],
                                                   baggageKg: ["baggage": 40], fuelLitres: 90, tripLitres: 30, isTodays: true)

    private func ownFiguresSetUp(_ appState: AppState) -> MassBalanceBasis {
        var setup = MassBalanceSetup(ownData: Self.inventedAircraft(), ownConfirmedAt: Date(),
                                     lastLoad: Self.heavyLoad, lastLoadDay: Date())
        appState.settings.massBalance["T-EST1"] = setup
        setup = appState.settings.massBalance["T-EST1"]
        return setup.basis(shipped: nil, now: Date())!
    }

    /// The mass and balance sheet on an iPad at full height: the verdict, the chart, the seat plan and the
    /// handbook's table, OUTSIDE LIMITS, with the pilot's own figures.
    func testTheMassAndBalanceSheetRendersWithinHalfTheDeviceStack() {
        let services = makeServices()
        let basis = ownFiguresSetUp(services.appState)
        let used = StackProbe.bytesUsed {
            renderHosted(MassBalanceSheetView(registration: "T-EST1", basis: basis, shipped: nil),
                         services: services, size: CGSize(width: 820, height: 1_180))
        }
        XCTAssertLessThan(used, Self.budget, "the mass and balance sheet used \(used / 1_024) KB of stack")
        XCTAssertGreaterThan(used, 64 * 1_024, "the sheet's body ran in the measure: \(used / 1_024) KB")
    }

    /// The pilot's own figures, the form.
    func testTheOwnFiguresFormRendersWithinHalfTheDeviceStack() {
        let services = makeServices()
        _ = ownFiguresSetUp(services.appState)
        let used = StackProbe.bytesUsed {
            renderHosted(MassBalanceOwnFiguresView(registration: "T-EST1", onDone: {}),
                         services: services, size: CGSize(width: 820, height: 1_180))
        }
        XCTAssertLessThan(used, Self.budget, "the own figures form used \(used / 1_024) KB of stack")
        XCTAssertGreaterThan(used, 64 * 1_024, "the form's body ran in the measure: \(used / 1_024) KB")
    }

    /// The flight's page after the flight, with the sheet kept at START and a fee to answer: the close-out, FLY's
    /// line and PLAN AND PREPARE.
    func testTheFlightsPageWithAKeptSheetAndAFeeRendersWithinHalfTheDeviceStack() {
        let services = makeServices()
        let basis = ownFiguresSetUp(services.appState)
        let start = Date().addingTimeInterval(-7_200)
        var flight = Flight(airplane: "T-EST1", aircraftRegistration: "T-EST1", aircraftType: "TEST",
                            startTime: start, stopTime: start.addingTimeInterval(3_600))
        flight.landingTime = start.addingTimeInterval(3_500)
        let result = MassBalanceCalculator.compute(data: basis.data, empty: basis.empty, load: Self.heavyLoad, isConfirmed: true)
        flight.massBalance = FlightMassBalance(registration: "T-EST1", load: Self.heavyLoad, data: basis.data, empty: basis.empty,
                                               isPilots: true, isConfirmed: true, result: result, sheetAt: start, keptAt: start)
        services.appState.flights = [flight]
        var thread = services.threadManager.createThread(from: nil, routeLabel: "LSZQ → LFSB", aircraftRegistration: "T-EST1")
        thread.state = .closeOut
        thread.flightId = flight.id
        thread.tasks = [ThreadTask(key: .massAndBalance, kind: .check, state: .done, completedAt: start),
                        ThreadTask(key: .feesPaid, subject: "LFSB", kind: .check, state: .pending),
                        ThreadTask(key: .logbookEntry, kind: .check, state: .pending)]
        if let index = services.threadManager.threads.firstIndex(where: { $0.id == thread.id }) {
            services.threadManager.threads[index] = thread
        } else {
            services.threadManager.threads.append(thread)
        }
        let used = StackProbe.bytesUsed {
            render(FlightThreadView(threadId: thread.id).environment(\.horizontalSizeClass, .regular),
                   services: services, size: CGSize(width: 820, height: 1_180))
        }
        XCTAssertLessThan(used, Self.budget, "the flight's page used \(used / 1_024) KB of stack")
    }

    private static func debriefedFlight(start: Date) -> Flight {
        var flight = Flight(airplane: "F-HVXA", aircraftRegistration: "F-HVXA", aircraftType: "WT9",
                            startTime: start, stopTime: start.addingTimeInterval(3_600))
        flight.checkOutcomes = ChecklistPhase.allCases.map { phase in
            CheckOutcome(phase: phase, status: phase == .climb ? .skipped : phase == .landing ? .notSure : .done)
        }
        flight.checkRecords = [
            CheckRecord(phase: .climb, kind: .owed, at: start.addingTimeInterval(900), cue: .levelOff),
            CheckRecord(phase: .climb, kind: .skipped, at: start.addingTimeInterval(1_000)),
            CheckRecord(phase: .landing, kind: .notSure, at: start.addingTimeInterval(3_300)),
        ]
        flight.fredaChecks = [.done(at: start.addingTimeInterval(1_600), due: nil),
                              .missed(FredaSchedule.Due(since: start.addingTimeInterval(2_200), waypoint: "SEGNELÉGIER"))]
        return flight
    }

    // MARK: - Helpers

    /// What the map and the Cockpit read from the environment, on test storage.
    private struct Services {
        let appState: AppState
        let subscriptionManager: SubscriptionManager
        let aircraftDataService: AircraftDataService
        let flightPlanManager: FlightPlanManager
        let threadManager: FlightThreadManager
        let locationManager: LocationManager
        let offlineMapManager: OfflineMapManager
        let airportDataService: AirportDataService
        let openAIPDataService: OpenAIPDataService
        let openAIPCacheManager: OpenAIPCacheManager
        let dataStatusManager: DataStatusManager
        let flightEventDetector: FlightEventDetector
        let aviationWeatherService: AviationWeatherService
        let windDataService: WindDataService
        let windsAloftService: WindsAloftService
    }

    private func makeServices() -> Services {
        let datastore = makeTestDatastore()
        let subscriptionManager = makeTestSubscriptionManager(deferLoadProducts: true)
        // The map downloads the airport database when it appears without one: not from a test.
        let airportDataService = AirportDataService()
        airportDataService.isDownloading = true
        return Services(
            appState: makeTestAppState(datastore: datastore),
            subscriptionManager: subscriptionManager,
            aircraftDataService: makeTestAircraftDataService(subscriptionManager: subscriptionManager),
            flightPlanManager: makeTestPlanManager(datastore: datastore),
            threadManager: makeTestThreadManager(datastore: datastore),
            locationManager: LocationManager(),
            offlineMapManager: OfflineMapManager(),
            airportDataService: airportDataService,
            openAIPDataService: OpenAIPDataService(),
            openAIPCacheManager: OpenAIPCacheManager(defaults: makeTestDefaults(), persistence: datastore),
            dataStatusManager: DataStatusManager(providers: [], networkMonitor: NetworkMonitor(stub: .disconnected),
                                                 userDefaults: makeTestDefaults()),
            flightEventDetector: FlightEventDetector(),
            aviationWeatherService: AviationWeatherService(),
            windDataService: WindDataService(),
            windsAloftService: WindsAloftService()
        )
    }

    /// `waypoints` from Bressaucourt southwards, armed; disarmed when the test ends.
    private func armRoute(_ manager: FlightPlanManager, waypoints count: Int) {
        var plan = manager.createFlightPlan(name: "Stack budget")
        for index in 0..<count {
            plan.waypoints.append(FlightPlanWaypoint(
                name: index == 0 ? "LSZQ" : "WP\(index)",
                coordinate: CLLocationCoordinate2D(latitude: 47.39 - Double(index) * 0.13, longitude: 7.03)))
        }
        plan.calculateRouteData()
        manager.updateFlightPlan(plan)
        manager.activateFlightPlan(plan)
        addTeardownBlock { @MainActor in manager.deactivateFlightPlan() }
    }

    /// A flight with the bundled WT9, cancelled when the test ends.
    private func startFlight(_ appState: AppState, stepByStep: Bool) {
        appState.settings.selectedRemoteAircraftId = nil
        appState.settings.selectedAircraft = .wt9Dynamic
        appState.settings.stepByStepHighlighting = stepByStep
        appState.startFlight(withAircraft: "F-HVXA", aircraftRegistration: "F-HVXA", aircraftType: "WT9")
        addTeardownBlock { @MainActor in appState.cancelFlight() }
    }

    /// A sheet's first layout in a window of the host app: `ImageRenderer` can't host a `NavigationStack` with its
    /// toolbar (it traps, "no current update to enqueue action to"). The window is taken down afterwards.
    private func renderHosted<V: View>(_ view: V, services: Services, size: CGSize) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            return XCTFail("the test host has no window scene")
        }
        let controller = UIHostingController(rootView: AnyView(environment(view, services: services)
            .environment(\.horizontalSizeClass, .regular)))
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = controller
        window.isHidden = false
        controller.view.frame = window.bounds
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        window.isHidden = true
        window.rootViewController = nil
    }

    private func environment<V: View>(_ view: V, services: Services,
                                      companion: CompanionConnectivityManager = .shared) -> some View {
        view
            .environment(services.appState)
            .environment(\.cockpitTheme, CockpitTheme.resolve(.day))
            .environmentObject(services.locationManager)
            .environmentObject(services.offlineMapManager)
            .environmentObject(services.flightPlanManager)
            .environmentObject(services.airportDataService)
            .environmentObject(services.aircraftDataService)
            .environmentObject(services.openAIPCacheManager)
            .environmentObject(services.openAIPDataService)
            .environmentObject(services.dataStatusManager)
            .environmentObject(services.flightEventDetector)
            .environmentObject(services.aviationWeatherService)
            .environmentObject(services.threadManager)
            .environmentObject(services.windDataService)
            .environmentObject(services.windsAloftService)
            .environmentObject(services.subscriptionManager)
            .environmentObject(companion)
    }

    /// One render of `view` at `size`, body and layout, as the app's first frame does. `ImageRenderer`
    /// runs the same view graph without a window. It runs the views' `onAppear` too, which fetch
    /// nothing here: the test location manager has no fix, and the airport download counts as running.
    private func render<V: View>(_ view: V, services: Services, size: CGSize,
                                 companion: CompanionConnectivityManager = .shared) {
        let content = view
            .frame(width: size.width, height: size.height)
            .environment(services.appState)
            .environment(\.cockpitTheme, CockpitTheme.resolve(.day))
            .environmentObject(services.locationManager)
            .environmentObject(services.offlineMapManager)
            .environmentObject(services.flightPlanManager)
            .environmentObject(services.airportDataService)
            .environmentObject(services.aircraftDataService)
            .environmentObject(services.openAIPCacheManager)
            .environmentObject(services.openAIPDataService)
            .environmentObject(services.dataStatusManager)
            .environmentObject(services.flightEventDetector)
            .environmentObject(services.aviationWeatherService)
            .environmentObject(services.threadManager)
            .environmentObject(services.windDataService)
            .environmentObject(services.windsAloftService)
            .environmentObject(services.subscriptionManager)
            .environmentObject(companion)
        let renderer = ImageRenderer(content: content)
        renderer.proposedSize = ProposedViewSize(size)
        _ = renderer.uiImage
    }
}

/// Measures how much of the main thread's stack a closure uses: it paints the free stack below the
/// caller with a pattern, runs the closure, and finds the lowest word the closure overwrote. Not private:
/// the views measured on their own (`DestinationLineTests`) use it too.
enum StackProbe {
    private static let pattern: UInt64 = 0xA5C4_A5C4_A5C4_A5C4

    /// Bytes of stack `body` used below this call, to within the 16 KB left unpainted for the calls
    /// made here, and at most `depth`.
    @inline(never)
    static func bytesUsed(depth: Int = 4 << 20, _ body: () -> Void) -> Int {
        var marker = 0
        let here = withUnsafeMutablePointer(to: &marker) { UInt(bitPattern: $0) }
        let thread = pthread_self()
        let stackBottom = UInt(bitPattern: pthread_get_stackaddr_np(thread)) - UInt(pthread_get_stacksize_np(thread))
        // Clear of the frames called from here (the paint, `body`'s first ones) and of the guard page.
        let top = here - 16 * 1_024
        let bottom = max(stackBottom + 64 * 1_024, here - UInt(depth))
        let words = Int((top - bottom) / 8)
        guard words > 0, let region = UnsafeMutablePointer<UInt64>(bitPattern: bottom) else {
            XCTFail("no free stack to paint below \(String(here, radix: 16))")
            return .max
        }
        region.initialize(repeating: pattern, count: words)
        body()
        var lowest = 0
        while lowest < words, region[lowest] == pattern { lowest += 1 }
        return Int(here - (bottom + UInt(lowest) * 8))
    }
}
