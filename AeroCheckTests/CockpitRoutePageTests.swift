import CoreLocation
import MapKit
import SwiftUI
import XCTest
@testable import AeroCheck

/// The Cockpit's ROUTE page (6.2): the DEST line, then LEGS | RADIO, each in its own scroll (side by side
/// on the iPad, one at a time under a LEGS | RADIO switch on a phone), Emergency pinned under the scrolls,
/// whole, lined up with RADIO.
/// A leg's row opens MAP on that leg, with "Back to aircraft" and the leg's DIRECT or RESUME LEG. And the
/// radio, which follows the flight on every page: until 6.2 NOW and NEXT were recomputed only when the
/// map's region moved, so on CHECKLIST they never changed.
@MainActor
final class CockpitRoutePageTests: XCTestCase {

    // MARK: - Layout

    func testOnTheIPadTheLegsSitBesideTheRadioInBothOrientations() throws {
        for size in [CGSize(width: 820, height: 700), CGSize(width: 1_180, height: 380)] {
            let parts = try layOut(waypoints: 6, size: size)
            let legs = try XCTUnwrap(parts[.legs]), radio = try XCTUnwrap(parts[.radio])
            XCTAssertLessThan(legs.maxX, radio.minX, "LEGS left of RADIO at \(size.width)")
            XCTAssertEqual(radio.minY, legs.minY, "side by side at \(size.width)")
            XCTAssertEqual(radio.width, LegsPanelColumns.frequencyWidth)
            XCTAssertEqual(radio.maxX, size.width - 16, "RADIO at the right, inside the page's margin")
        }
    }

    /// A phone: LEGS | RADIO under DEST, and the list picked has the page down to Emergency, alone. LEGS over
    /// at most half the page and RADIO under it left each about a leg and a half on an iPhone (device check,
    /// 11 Oct): the author picked the switch from three mockups. (6.2.0)
    func testOnAPhoneOneListHasTheWholePage() throws {
        for list in [RouteList.legs, .radio] {
            let parts = try layOut(waypoints: 6, size: CGSize(width: 402, height: 520), layout: .narrow, list: list)
            let toggle = try XCTUnwrap(parts[.listSwitch], "the switch")
            let emergency = try XCTUnwrap(parts[.emergency])
            let shown = try XCTUnwrap(parts[list == .legs ? .legsScroll : .radioScroll], "\(list)")
            XCTAssertNil(parts[list == .legs ? .radio : .legs], "\(list): the other list is not on the page")
            XCTAssertGreaterThanOrEqual(shown.minY, toggle.maxY, "\(list): under the switch")
            XCTAssertEqual(shown.maxY, emergency.minY, accuracy: 6, "\(list): down to Emergency")
            XCTAssertEqual(shown.minX, 16)
            XCTAssertEqual(shown.width, 402 - 32, "the page's width")
            XCTAssertGreaterThan(shown.height, 250, "\(list): the page, not half of it")
            XCTAssertEqual(toggle.minX, 16)
            XCTAssertEqual(toggle.width, 402 - 32)
        }
    }

    /// The iPad keeps LEGS and RADIO side by side, with no switch.
    func testTheIPadHasNoSwitch() throws {
        let parts = try layOut(waypoints: 6, size: CGSize(width: 820, height: 700))
        XCTAssertNil(parts[.listSwitch])
        XCTAssertNotNil(parts[.legs])
        XCTAssertNotNil(parts[.radio])
    }

    /// A long route: LEGS scrolls on its own and RADIO stays at the top of its own scroll, NOW and NEXT in
    /// view: side by side on the iPad, one at a time on a phone. In one scroll the legs took RADIO off the
    /// page. (6.2 device check)
    func testRadioStaysInViewHoweverLongTheLegs() throws {
        let iPad = try layOut(waypoints: 20, size: CGSize(width: 820, height: 700))
        for (parts, name) in [(iPad, "iPad"),
                              (try layOut(waypoints: 20, size: CGSize(width: 402, height: 640), layout: .narrow, list: .legs), "phone")] {
            let legs = try XCTUnwrap(parts[.legs]), legsScroll = try XCTUnwrap(parts[.legsScroll])
            XCTAssertGreaterThan(legs.height, legsScroll.height, "\(name): twenty legs scroll")
            XCTAssertLessThanOrEqual(legsScroll.maxY, try XCTUnwrap(parts[.emergency]).minY + 0.5, "\(name): above Emergency")
        }
        let phoneRadio = try layOut(waypoints: 20, size: CGSize(width: 402, height: 640), layout: .narrow, list: .radio)
        for (parts, name) in [(iPad, "iPad"), (phoneRadio, "phone")] {
            let radio = try XCTUnwrap(parts[.radio]), radioScroll = try XCTUnwrap(parts[.radioScroll])
            XCTAssertEqual(radio.minY, radioScroll.minY + (name == "iPad" ? 12 : 4), accuracy: 0.5,
                           "\(name): RADIO at the top of its own scroll")
            XCTAssertLessThanOrEqual(radioScroll.maxY, try XCTUnwrap(parts[.emergency]).minY + 0.5, "\(name): above Emergency")
        }
        let legsScroll = try XCTUnwrap(iPad[.legsScroll]), radioScroll = try XCTUnwrap(iPad[.radioScroll])
        XCTAssertEqual(radioScroll.minY, legsScroll.minY, "the iPad: side by side")
        XCTAssertEqual(radioScroll.height, legsScroll.height, "the iPad: the page's height each")
    }

    func testEmergencyIsPinnedWholeUnderTheScrolls() throws {
        // Twenty legs: more than the page, so the legs scroll.
        let size = CGSize(width: 820, height: 600)
        let parts = try layOut(waypoints: 20, size: size)
        let scroll = try XCTUnwrap(parts[.scroll]), emergency = try XCTUnwrap(parts[.emergency])
        let legs = try XCTUnwrap(parts[.legs]), radio = try XCTUnwrap(parts[.radio])
        XCTAssertGreaterThan(legs.height, scroll.height, "the legs run past the page: they scroll")
        XCTAssertGreaterThanOrEqual(emergency.minY, scroll.maxY, "Emergency is outside the scrolls, under them")
        XCTAssertLessThanOrEqual(emergency.maxY, size.height, "whole, on the page")
        XCTAssertGreaterThan(emergency.height, 40, "a frequency row, not squeezed")
        XCTAssertGreaterThanOrEqual(legs.minY, scroll.minY)
        XCTAssertGreaterThanOrEqual(radio.minY, scroll.minY)
    }

    /// The undo toast lies over Emergency and a little of the scroll for six seconds: the scroll keeps that
    /// much room at its foot, so the leg being flown, brought into view, is never under it. The phone's
    /// toast is the compact one; a message on its two lines. (6.2)
    func testTheScrollKeepsTheUndoToastsReachAtItsFoot() throws {
        let offer = NavUndoOffer(message: "SAIGNELÉGIER marked automatically at 10:58 PM", style: .outlined) {}
        for (layout, size) in [(CockpitLayout.narrow, CGSize(width: 390, height: 520)),
                               (.narrow, CGSize(width: 402, height: 520)), (.wide, CGSize(width: 820, height: 700))] {
            // Emergency's row takes the device's sizes: the iPad's page measured on an iPad only.
            if layout == .wide && CockpitScale.current != .kneeboard { continue }
            let parts = try layOut(waypoints: 6, size: size, layout: layout)
            let emergency = try XCTUnwrap(parts[.emergency]).height + 4      // its row, and the foot's 4 pt
            let margin: CGFloat = layout == .wide ? 16 : 12                   // `AutoMarkUndoToast`'s
            let toast = UIHostingController(rootView: NavUndoToast(offer: offer, compact: layout != .wide) {}
                .environment(\.cockpitTheme, .day))
                .sizeThatFits(in: CGSize(width: size.width - 2 * margin, height: .greatestFiniteMagnitude)).height
            let reach = toast + 8 - emergency
            let clearance = RouteLegsAndRadio.toastClearance(layout)
            XCTAssertLessThanOrEqual(reach, clearance, "\(size.width) pt: the toast reaches \(reach) pt over the scroll")
            XCTAssertGreaterThan(reach, clearance - 16, "\(size.width) pt: no more room than it takes (\(reach) of \(clearance))")
        }
    }

    func testEmergencyLinesUpWithTheRadioColumn() throws {
        let iPad = try layOut(waypoints: 6, size: CGSize(width: 820, height: 700))
        XCTAssertEqual(iPad[.emergency]?.minX, iPad[.radio]?.minX, "under RADIO, beside the legs")
        XCTAssertEqual(iPad[.emergency]?.width, iPad[.radio]?.width)
        let phone = try layOut(waypoints: 6, size: CGSize(width: 402, height: 520), layout: .narrow)
        XCTAssertEqual(phone[.emergency]?.minX, 16, "a phone: the page's width")
        XCTAssertEqual(phone[.emergency]?.width, 402 - 32)
    }

    /// The iPad's one-line DEST needs about 520 pt: in a window narrower than that (Slide Over) it runs
    /// past its edge, and the page keeps its width. It made the page wider than the window, centred, every
    /// column moved off the margin.
    func testTheDestLineNeverWidensThePage() throws {
        let parts = try layOut(waypoints: 6, size: CGSize(width: 402, height: 520), layout: .narrow, scale: .kneeboard)
        XCTAssertEqual(parts[.legs]?.minX, 16)
        XCTAssertEqual(parts[.emergency]?.maxX, 402 - 16)
    }

    /// No soft scroll edge on ROUTE's scroll: under the iPad's landscape capture hook the top of it, the
    /// leg being flown and NOW / NEXT, came out blurred and dimmed (iOS 26's scroll edge effect). The
    /// effect is drawn by the system, not by the view graph `ImageRenderer` renders, so the test pins
    /// the modifier in the scroll's type instead of reading pixels.
    func testROUTEsScrollHasNoSoftEdge() {
        let scroll = RouteLegsAndRadio(layout: .wide, hasLegs: true, onShowLeg: { _ in })
        XCTAssertTrue(String(reflecting: type(of: scroll.body)).contains("SharpScrollEdges"),
                      "\(type(of: scroll.body))")
    }

    func testWithoutARouteTheRadioTakesThePage() throws {
        let parts = try layOut(waypoints: 0, size: CGSize(width: 820, height: 700))
        XCTAssertNil(parts[.legs])
        XCTAssertEqual(parts[.radio]?.minX, 16)
        XCTAssertEqual(parts[.radio]?.width, 820 - 32)
        XCTAssertEqual(parts[.emergency]?.width, 820 - 32)
    }

    // MARK: - The radio on every page

    func testTheRadioFollowsTheFlightOnTheChecklistPage() throws {
        let services = makeServices()
        startFlight(services.appState)
        // No airport database in a test: NOW and NEXT in the plan's order, from the frequencies typed.
        var plan = makePlan(services.flightPlanManager, waypoints: 3)
        plan.waypoints[0].frequency = "120.100"
        plan.waypoints[1].frequency = "119.175"
        services.flightPlanManager.updateFlightPlan(plan)
        services.flightPlanManager.activateFlightPlan(plan)
        // A fix in the Jura: the area's Info joins the list.
        services.locationManager.currentLocation = CLLocation(latitude: 47.05, longitude: 7.15)
        let radio = CockpitRadio()
        radio.publish = { _ in }

        _ = render(FlightView(initialPage: .checklist, radio: radio), services: services,
                   size: CGSize(width: 820, height: 1_180))

        XCTAssertGreaterThanOrEqual(radio.computations, 1, "computed with no map on screen")
        XCTAssertEqual(radio.now?.freq, "120.100")
        XCTAssertEqual(radio.next?.freq, "119.175")
        XCTAssertTrue(radio.stations.contains { $0.station == "Geneva Info" }, "\(radio.stations.map(\.station))")
        XCTAssertEqual(radio.emergency.map(\.freq), ["121.500"])
    }

    // MARK: - A leg's row

    /// On a phone every row is one line, PLAN, ACT and Δ kept, the name smaller where it must be and never cut:
    /// SAIGNELÉGIER's twelve letters at no less than half the phone's 17 pt on an iPhone SE, at about 13 pt on
    /// a 17. Two lines a row left ROUTE's legs "all over the place" (the author, device check 11 Oct). (6.2.0)
    func testOnAPhoneEveryRowIsOneLineAndNoNameIsCut() throws {
        for (screen, least) in [(CGFloat(375), CGFloat(0.5)), (390, 0.6), (402, 0.75)] {
            let frames = layOutRows(Self.longNames, width: screen - 32, scale: .phone)
            for (index, name) in Self.longNames.enumerated() {
                let row = try XCTUnwrap(frames[index], "\(name) at \(screen) pt")
                let frame = try XCTUnwrap(row[.name])
                let whole = Self.width(of: name, size: CockpitType.label(for: .phone))
                XCTAssertGreaterThanOrEqual((frame.width + 0.5) / whole, least,
                                            "\(name) at \(screen) pt: \(frame.width) pt of the \(whole) it needs")
                if index > 0 {
                    XCTAssertEqual(try XCTUnwrap(row[.figures]).midY, frame.midY, accuracy: 2,
                                   "\(name) on one line at \(screen) pt")
                }
            }
        }
    }

    /// PLAN, ACT and Δ in one place on every row, whatever the name beside them: the columns never move
    /// with a value.
    func testTheFiguresKeepTheirColumnWhateverTheName() throws {
        for (width, scale) in [(CGFloat(375 - 32), CockpitScale.phone), (402 - 32, .phone), (440 - 32, .phone),
                               (464, .kneeboard)] {
            let frames = layOutRows(Self.longNames, width: width, scale: scale)
            let figures = try Self.longNames.indices.map { try XCTUnwrap(frames[$0]?[.figures]) }
            XCTAssertEqual(Set(figures.map(\.minX)).count, 1, "one column at \(width) pt: \(figures)")
            XCTAssertEqual(Set(figures.map(\.width)).count, 1, "one width at \(width) pt: \(figures)")
        }
    }

    /// Every row of a route one line and one height: on a phone since 6.2.0 (the names shrink instead), on the
    /// iPad's legs column as always.
    func testEveryRowOfARouteIsOneLineAndOneHeight() throws {
        for screen: CGFloat in [375, 390, 402, 440] {
            let frames = layOutRows(Self.longNames, width: screen - 32, scale: .phone)
            let first = try XCTUnwrap(frames[1])
            for index in Self.longNames.indices {
                let row = try XCTUnwrap(frames[index])
                XCTAssertEqual(try XCTUnwrap(row[.row]).height, try XCTUnwrap(first[.row]).height, accuracy: 0.5,
                               "\(Self.longNames[index])'s row as tall as the others at \(screen) pt")
            }
        }
        let iPad = layOutRows(Self.longNames, width: 464, scale: .kneeboard)
        for index in Self.longNames.indices {
            XCTAssertEqual(try XCTUnwrap(iPad[index]?[.row]).height, try XCTUnwrap(iPad[0]?[.row]).height,
                           "\(Self.longNames[index]): one line on the iPad, as the departure's")
        }
    }

    /// Plan › Map's previewed row (the waypoint shown on the map, DIRECT offered under the legs): as tall as
    /// the route's other rows, its name and figures where theirs are. DIRECT was in the row, a capsule taller
    /// than the figures' line: the row grew and nothing lined up any more (device check, 11 Oct). (6.2.0)
    func testAPreviewedRowKeepsTheRoutesShape() throws {
        for screen: CGFloat in [375, 390, 402] {
            let plain = layOutRows(Self.longNames, width: screen - 32, scale: .phone)
            let previewed = layOutRows(Self.longNames, width: screen - 32, scale: .phone, previewAt: 2)
            for part in [LegRowPart.row, .name, .figures] {
                let before = try XCTUnwrap(plain[2]?[part]), after = try XCTUnwrap(previewed[2]?[part])
                XCTAssertEqual(after.height, before.height, accuracy: 0.5, "\(part)'s height at \(screen) pt")
                XCTAssertEqual(after.minX, before.minX, accuracy: 0.5, "\(part)'s place at \(screen) pt")
            }
            XCTAssertEqual(try XCTUnwrap(previewed[2]?[.row]).height, try XCTUnwrap(previewed[3]?[.row]).height,
                           accuracy: 0.5, "the previewed row as tall as the next at \(screen) pt")
        }
    }

    /// A route of ICAO codes on a phone's ROUTE: each row on one line, the name beside PLAN, ACT and Δ, on an
    /// iPhone 17 and a 17e. It missed by 2 to 4 pt, and every row took two lines (device check, 11 Oct).
    func testOnAPhoneARouteOfCodesIsOneLineARow() throws {
        for screen: CGFloat in [390, 402] {
            let rows = layOutRows(["LSZQ", "LSGC", "LSGN", "LSZB"], width: screen - 32, scale: .phone)
            for index in 1...3 {
                let row = try XCTUnwrap(rows[index])
                XCTAssertEqual(try XCTUnwrap(row[.figures]).midY, try XCTUnwrap(row[.name]).midY, accuracy: 2,
                               "row \(index) on one line at \(screen) pt")
                XCTAssertGreaterThanOrEqual(try XCTUnwrap(row[.name]).width + 0.5, Self.width(of: "LSGC", size: 17) - 1,
                                            "the code whole at \(screen) pt")
            }
        }
    }

    /// Plan › Map's rows: PLAN alone, at the row's right edge, never floating where ACT and Δ would be
    /// (device check, 11 Oct); on a phone a short route's rows are then one line.
    func testPlanMapShowsThePlannedTimeAloneAtTheRight() throws {
        for screen: CGFloat in [375, 402] {
            let rows = layOutRows(["LSZQ", "LSZJ", "E", "LSGC"], width: screen - 32, scale: .phone, showsFlown: false)
            for index in 1...3 {
                let row = try XCTUnwrap(rows[index]), figures = try XCTUnwrap(row[.figures])
                XCTAssertLessThan(figures.width, LegRowMetrics.timeWidth + 1, "PLAN alone at \(screen) pt")
                XCTAssertEqual(figures.maxX, try XCTUnwrap(row[.row]).maxX, accuracy: 1, "at the right at \(screen) pt")
                XCTAssertEqual(figures.midY, try XCTUnwrap(row[.name]).midY, accuracy: 2, "beside the name at \(screen) pt")
            }
        }
    }

    /// DIRECT under the legs: for a waypoint ahead of the one flown to, and for any while diverting, where
    /// the route is rejoined; never for the one flown to or one passed.
    func testDirectIsOfferedAheadAndAnywhereWhileDiverting() {
        XCTAssertTrue(LegsPanelDirectBar.offers(index: 3, currentIndex: 1, diverting: false))
        XCTAssertFalse(LegsPanelDirectBar.offers(index: 1, currentIndex: 1, diverting: false))
        XCTAssertFalse(LegsPanelDirectBar.offers(index: 0, currentIndex: 1, diverting: false))
        XCTAssertTrue(LegsPanelDirectBar.offers(index: 0, currentIndex: 1, diverting: true))
        XCTAssertTrue(LegsPanelDirectBar.offers(index: 1, currentIndex: 1, diverting: true))
    }

    /// The iPad's legs column beside the radio (464 pt in portrait): a row on one line, as before, every
    /// name whole at the 80 % it may shrink to.
    func testTheIPadKeepsItsRowsOnOneLine() throws {
        let frames = layOutRows(Self.longNames, width: 464, scale: .kneeboard)
        for (index, name) in Self.longNames.enumerated() {
            let nameFrame = try XCTUnwrap(frames[index]?[.name]), figures = try XCTUnwrap(frames[index]?[.figures])
            XCTAssertEqual(nameFrame.midY, figures.midY, accuracy: 2, "\(name): the figures beside the name")
            XCTAssertGreaterThanOrEqual(nameFrame.width + 0.5,
                                        Self.width(of: name, size: CockpitType.label(for: .kneeboard)) * 0.8, name)
        }
    }

    // MARK: - A leg on MAP

    func testALegIsFramedFromTheWaypointBeforeIt() {
        XCTAssertEqual(LegFraming.waypoints(leg: 3, count: 6), [2, 3])
        XCTAssertEqual(LegFraming.waypoints(leg: 5, count: 6), [4, 5], "the last leg")
        XCTAssertEqual(LegFraming.waypoints(leg: 0, count: 6), [0, 1], "the departure's row: the first leg")
        XCTAssertEqual(LegFraming.waypoints(leg: 0, count: 1), [0])
        XCTAssertEqual(LegFraming.waypoints(leg: 6, count: 6), [], "past the route")
    }

    func testTheLegsActionIsDirectAheadAndResumeLegBehind() {
        XCTAssertEqual(LegFraming.action(leg: 4, nextIndex: 2, diverting: false), .direct)
        XCTAssertEqual(LegFraming.action(leg: 1, nextIndex: 2, diverting: false), .resumeLeg)
        XCTAssertEqual(LegFraming.action(leg: 2, nextIndex: 2, diverting: false), .none, "the leg being flown")
        XCTAssertEqual(LegFraming.action(leg: 2, nextIndex: 2, diverting: true), .direct, "rejoining from a diversion")
        XCTAssertEqual(LegFraming.action(leg: 5, nextIndex: 6, diverting: false), .resumeLeg, "the route flown")
    }

    func testTheLegClearsTheChromeButStaysOnAShortChart() {
        let tall = LegFraming.edgePadding(chartSize: CGSize(width: 820, height: 640), topChrome: 190, bottomChrome: 150)
        XCTAssertEqual(tall.top, 206)
        XCTAssertEqual(tall.bottom, 166)
        XCTAssertEqual(tall.left, 40)
        // The iPad on its side: a chart about 280 pt tall keeps a fifth of it for the leg.
        let short = LegFraming.edgePadding(chartSize: CGSize(width: 1_180, height: 280), topChrome: 190, bottomChrome: 150)
        XCTAssertEqual(short.top, 280 * 0.45, accuracy: 0.001)
        XCTAssertEqual(short.bottom, 280 * 0.35, accuracy: 0.001)
        XCTAssertEqual(280 - short.top - short.bottom, 56, accuracy: 0.001)
        // A phone (6.2): nothing over the chart's top since the read band, the bar and the scale at its
        // foot. The foot takes what the top leaves, and the leg keeps a third of the chart.
        let phone = LegFraming.edgePadding(chartSize: CGSize(width: 390, height: 300), topChrome: 8, bottomChrome: 160)
        XCTAssertEqual(phone.top, 24)
        XCTAssertEqual(phone.bottom, 176, "the whole bar and scale")
        XCTAssertEqual(300 - phone.top - phone.bottom, 100, accuracy: 0.001)
        // A phone with BRIEFING over the chart's top: the foot gives way, never under a fifth for the leg.
        let crowded = LegFraming.edgePadding(chartSize: CGSize(width: 390, height: 260), topChrome: 70, bottomChrome: 160)
        XCTAssertEqual(260 - crowded.top - crowded.bottom, 52, accuracy: 0.001)
    }

    func testALegTappedIsShownUntilBackToAircraft() {
        let nav = CockpitNavState()
        XCTAssertNil(nav.framedLeg)
        nav.showLeg(3)
        XCTAssertEqual(nav.framedLeg, 3)
        nav.endLegFraming()
        XCTAssertNil(nav.framedLeg)
    }

    /// The leg framed on MAP stays framed until the shared region has it: an update pass before then saw the
    /// region from before the fit (the aircraft) and put the camera back there. (6.2 device check)
    func testAFitHoldsUntilTheSharedRegionHasIt() {
        let aircraft = MKCoordinateRegion(center: .init(latitude: 47.08, longitude: 6.79),
                                          span: .init(latitudeDelta: 0.1, longitudeDelta: 0.1))
        let leg = MKCoordinateRegion(center: .init(latitude: 46.95, longitude: 7.10),
                                     span: .init(latitudeDelta: 0.6, longitudeDelta: 0.6))
        var sync = FitRegionSync()
        XCTAssertFalse(sync.isStale(aircraft), "no fit: the camera follows the shared region")
        sync.fitted(replacing: aircraft)
        XCTAssertTrue(sync.isStale(aircraft), "the shared region is still the aircraft's: the fit holds")
        XCTAssertTrue(sync.isStale(aircraft), "and again, until it moves")
        XCTAssertFalse(sync.isStale(leg), "the fit has reached it")
        XCTAssertNil(sync.staleRegion, "let go")
        XCTAssertFalse(sync.isStale(aircraft), "Back to aircraft afterwards is followed")
    }

    func testALegsTimeIsTheTimerOnTheLegFlownAndATOToATOBehind() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var plan = FlightPlan(name: "Times", waypoints: (0..<4).map {
            FlightPlanWaypoint(name: "W\($0)", coordinate: .init(latitude: 47 + Double($0) * 0.1, longitude: 7))
        })
        plan.waypoints[0].actualTimeOver = start
        plan.waypoints[1].actualTimeOver = start.addingTimeInterval(600)
        plan.currentWaypointIndex = 2
        XCTAssertEqual(RouteLegRow.actualTime(plan: plan, index: 1, legTimer: 90), 600, "ATO to ATO")
        XCTAssertEqual(RouteLegRow.actualTime(plan: plan, index: 2, legTimer: 90), 90, "the leg timer")
        XCTAssertNil(RouteLegRow.actualTime(plan: plan, index: 2, legTimer: 0), "the timer not started")
        XCTAssertNil(RouteLegRow.actualTime(plan: plan, index: 3, legTimer: 90), "a leg ahead")
        XCTAssertNil(RouteLegRow.actualTime(plan: plan, index: 0, legTimer: 90), "the departure has no leg")
    }

    /// A leg of an hour or more reads "1h05" in the legs' columns, whole at full size on both devices, where
    /// "1:05:00" shrank to 80 % (#317); under an hour the times are as before. (6.3.0)
    func testAnHourLongLegFitsItsColumnsAtFullSize() {
        XCTAssertEqual(ActLegTimer.columnClock(1_023), "17:03")
        XCTAssertEqual(ActLegTimer.columnClock(3_599.4), "59:59")
        XCTAssertEqual(ActLegTimer.columnClock(3_600), "1h00")
        XCTAssertEqual(ActLegTimer.columnClock(3_900), "1h05")
        XCTAssertEqual(ActLegTimer.columnClock(3_959), "1h05", "whole minutes")
        XCTAssertEqual(ActLegTimer.columnClock(37_800), "10h30")
        XCTAssertEqual(ActLegTimer.clock(3_900), "1:05:00", "MARK's running timer keeps its seconds")
        for scale in [CockpitScale.kneeboard, .phone] {
            let font = UIFont.aero(size: CockpitType.label(for: scale), monospaced: true)
            func width(_ text: String) -> CGFloat { (text as NSString).size(withAttributes: [.font: font]).width }
            XCTAssertLessThanOrEqual(width("1h05"), LegRowMetrics.timeWidth(scale), "\(scale): PLAN and ACT")
            XCTAssertLessThanOrEqual(width("▲1h05"), LegRowMetrics.deltaWidth(scale), "\(scale): Δ")
        }
    }

    /// Plan › Map on the iPad (the author's fix9-4): DEST on one line, and each leg's distance with a bar to
    /// the route's scale, the longest leg's the widest; the Cockpit's ROUTE keeps its route to scale. (6.3.0)
    func testPlanMapShowsHowTheWaypointsSplitTheRoute() {
        var plan = FlightPlan(name: "Split", waypoints: [
            FlightPlanWaypoint(name: "LSZQ", coordinate: .init(latitude: 47.3497, longitude: 7.0278)),
            FlightPlanWaypoint(name: "LSGC", coordinate: .init(latitude: 47.0839, longitude: 6.7928)),
            FlightPlanWaypoint(name: "LSGN", coordinate: .init(latitude: 46.9575, longitude: 6.8647)),
            FlightPlanWaypoint(name: "LSZB", coordinate: .init(latitude: 46.9141, longitude: 7.4972)),
        ])
        plan.calculateRouteData(readingForecasts: false)
        let legs = (1..<4).compactMap { plan.legArriving(at: $0)?.distance }
        XCTAssertEqual(legs.count, 3)
        XCTAssertEqual(RouteLegRow.longestLegNM(plan), legs.max())
        XCTAssertEqual(RouteLegRow.longestLegNM(plan) ?? 0, 26, accuracy: 1, "LSGN to LSZB")
        XCTAssertNil(RouteLegRow.longestLegNM(FlightPlan(name: "One", waypoints: [plan.waypoints[0]])))

        XCTAssertEqual(LegDistanceLine.barWidth(share: 1, room: 200), 200, "the longest leg: the whole room")
        XCTAssertEqual(LegDistanceLine.barWidth(share: 0.3, room: 200), 60, accuracy: 0.01)
        XCTAssertEqual(LegDistanceLine.barWidth(share: 0.001, room: 200), 4, "a short leg still shows one")
        XCTAssertEqual(LegDistanceLine.barWidth(share: 2, room: 200), 200)

        for diverting in [false, true] {
            XCTAssertTrue(DestinationLine.showsLowerRow(scale: .kneeboard, showsTrack: true, diverting: diverting,
                                                        canResume: true), "the Cockpit's ROUTE: its track or Resume")
            XCTAssertFalse(DestinationLine.showsLowerRow(scale: .phone, showsTrack: true, diverting: diverting,
                                                         canResume: true), "the phone: one line")
        }
        XCTAssertFalse(DestinationLine.showsLowerRow(scale: .kneeboard, showsTrack: false, diverting: false, canResume: true),
                       "Plan › Map: one line")
        XCTAssertTrue(DestinationLine.showsLowerRow(scale: .kneeboard, showsTrack: false, diverting: true, canResume: true),
                      "Plan › Map while diverting: Resume route")
    }

    // MARK: - Helpers

    /// Grenchen, SAIGNELÉGIER, ST-URSANNE, Bressaucourt: the longest name a Jura route has.
    private static let longNames = ["LSZG", "SAIGNELÉGIER", "ST-URSANNE", "LSZQ"]

    /// `names` as a route's leg rows, the second one flown to, `width` wide at `scale`: each row's name
    /// and figures as laid out.
    private func layOutRows(_ names: [String], width: CGFloat, scale: CockpitScale,
                            previewAt: Int? = nil, showsFlown: Bool = true) -> [Int: [LegRowPart: CGRect]] {
        var plan = FlightPlan(name: "Leg rows", waypoints: names.enumerated().map { index, name in
            FlightPlanWaypoint(name: name, coordinate: .init(latitude: 47.4 - Double(index) * 0.1, longitude: 7.0),
                               estimatedElapsedTime: 600)
        })
        plan.currentWaypointIndex = 1
        final class Box { var frames: [Int: [LegRowPart: CGRect]] = [:] }
        let box = Box()
        let rows = VStack(spacing: 0) {
            ForEach(names.indices, id: \.self) { index in
                // Previewed as Plan › Map shows a waypoint tapped in its legs.
                RouteLegRow(plan: plan, index: index, isPreview: index == previewAt,
                            actual: index == 1 ? 105 : nil, scale: scale, showsFlown: showsFlown, onTap: {})
            }
        }
        .frame(width: width)
        .coordinateSpace(name: RouteLegRow.space)
        .environment(\.legRowReporter, { index, part, frame in box.frames[index, default: [:]][part] = frame })
        .environment(\.cockpitTheme, CockpitTheme.resolve(.day))
        _ = ImageRenderer(content: rows).uiImage
        return box.frames
    }

    /// `text` set in B612 Mono at `size`, as the rows set a name.
    private static func width(of text: String, size: CGFloat) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: UIFont.aero(size: size, weight: .bold, monospaced: true)]).width
    }

    /// ROUTE at `size` with an active plan of `waypoints` (none: no plan), and where each part landed.
    private func layOut(waypoints: Int, size: CGSize, layout: CockpitLayout = .wide,
                        scale: CockpitScale? = nil, list: RouteList = .legs) throws -> [RoutePagePart: CGRect] {
        let scale = scale ?? (layout == .wide ? .kneeboard : .phone)
        let services = makeServices()
        startFlight(services.appState)
        if waypoints > 0 {
            let plan = makePlan(services.flightPlanManager, waypoints: waypoints)
            services.flightPlanManager.activateFlightPlan(plan)
        }
        final class Box { var parts: [RoutePagePart: CGRect] = [:] }
        let box = Box()
        let page = CockpitRoutePage(layout: layout, onShowLeg: { _ in }, scale: scale, onLayout: { box.parts[$0] = $1 })
        let nav = CockpitNavState()
        nav.routeList = list
        _ = render(page, services: services, size: size, nav: nav)
        XCTAssertFalse(box.parts.isEmpty, "the page reported its parts")
        return box.parts
    }

    /// `count` waypoints from Bressaucourt southwards, 8 NM apart, saved; deactivated when the test ends.
    @discardableResult
    private func makePlan(_ manager: FlightPlanManager, waypoints count: Int) -> FlightPlan {
        var plan = manager.createFlightPlan(name: "Route page")
        for index in 0..<count {
            let name = index == 0 ? "LSZQ" : index == count - 1 ? "LSGN" : "WP\(index)"
            plan.waypoints.append(FlightPlanWaypoint(
                name: name, coordinate: CLLocationCoordinate2D(latitude: 47.39 - Double(index) * 0.13, longitude: 7.03)))
        }
        plan.calculateRouteData()
        manager.updateFlightPlan(plan)
        addTeardownBlock { @MainActor in manager.deactivateFlightPlan() }
        return plan
    }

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

    /// What ROUTE and the Cockpit read from the environment, on test storage (as `ViewStackBudgetTests`).
    private func makeServices() -> Services {
        let datastore = makeTestDatastore()
        let subscriptionManager = makeTestSubscriptionManager(deferLoadProducts: true)
        // No airport database (the simulator app's own may be there), and none downloaded by the radio.
        let airportDataService = makeTestAirportStore(openAIPAirports: makeTestOpenAIPAirportLayer { _ in [] })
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

    /// A flight with the bundled WT9, cancelled when the test ends.
    private func startFlight(_ appState: AppState) {
        appState.settings.selectedRemoteAircraftId = nil
        appState.settings.selectedAircraft = .wt9Dynamic
        appState.startFlight(withAircraft: "F-HVXA", aircraftRegistration: "F-HVXA", aircraftType: "WT9")
        addTeardownBlock { @MainActor in appState.cancelFlight() }
    }

    /// One render of `view` at `size`, with the Cockpit's environment (its radio and its nav state too).
    @discardableResult
    private func render<V: View>(_ view: V, services: Services, size: CGSize,
                                 nav: CockpitNavState? = nil) -> UIImage? {
        let radio = CockpitRadio()
        radio.publish = { _ in }
        let content = view
            .frame(width: size.width, height: size.height)
            .environment(services.appState)
            .environment(nav ?? CockpitNavState())
            .environment(radio)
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
            .environmentObject(CompanionConnectivityManager.shared)
        let renderer = ImageRenderer(content: content)
        renderer.proposedSize = ProposedViewSize(size)
        return renderer.uiImage
    }

    /// Δ on the leg being flown is blank until its planned time has passed, then ▼ over in amber; on a leg flown,
    /// ▲ under or ▼ over. It showed the planned time not used yet as a green ▲, "15 minutes ahead" two minutes
    /// into a 17-minute leg. (review UX11-01)
    func testTheLegBeingFlownShowsNoDeltaUntilItsTimeIsOver() throws {
        XCTAssertNil(RouteLegRow.delta(planned: 17 * 60 + 2, actual: 100, isCurrent: true), "on the leg: blank")
        XCTAssertNil(RouteLegRow.delta(planned: 600, actual: 600, isCurrent: true), "on time: blank")
        let over = try XCTUnwrap(RouteLegRow.delta(planned: 600, actual: 660, isCurrent: true))
        XCTAssertTrue(over.over)
        XCTAssertTrue(over.text.hasPrefix("▼"))
        let ahead = try XCTUnwrap(RouteLegRow.delta(planned: 600, actual: 540, isCurrent: false), "a leg flown")
        XCTAssertFalse(ahead.over)
        XCTAssertTrue(ahead.text.hasPrefix("▲"))
        XCTAssertNil(RouteLegRow.delta(planned: nil, actual: 540, isCurrent: false))
    }

    /// A leg row says itself in one sentence, the state in words: VoiceOver heard "2, LSGC, 17:02, 1:40, triangle
    /// 15:22". (review UX11-29)
    func testALegRowSpeaksOneSentence() {
        let current = RouteLegRow.spoken(name: "LSGC", index: 1, count: 4, isPast: false, isCurrent: true,
                                         planned: 17 * 60 + 2, actual: 100)
        XCTAssertTrue(current.hasPrefix(L10n.Accessibility.legOf(2, 4) + ", LSGC, " + L10n.Accessibility.legNext), current)
        XCTAssertTrue(current.contains(L10n.Accessibility.legPlanned(RouteLegRow.spokenDuration(1022))), current)
        XCTAssertFalse(current.contains("▲"), "no triangle, no Δ on the leg being flown (UX11-01)")
        let flown = RouteLegRow.spoken(name: "E", index: 2, count: 4, isPast: true, isCurrent: false, planned: 600, actual: 660)
        XCTAssertTrue(flown.contains(L10n.Accessibility.legPassed))
        XCTAssertTrue(flown.hasSuffix(L10n.Accessibility.legOver(RouteLegRow.spokenDuration(60))), flown)
        let ahead = RouteLegRow.spoken(name: "LSZQ", index: 3, count: 4, isPast: false, isCurrent: false, planned: 600, actual: nil)
        XCTAssertTrue(ahead.contains(L10n.Accessibility.legAhead))
    }
}
