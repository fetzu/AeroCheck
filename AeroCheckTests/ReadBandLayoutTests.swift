import CoreLocation
import SwiftUI
import XCTest
@testable import AeroCheck

/// The read band (6.2.0): the strip with NEXT and its figures, NOW | NEXT, and on the phone the next line
/// and the NOW line. One height and every cell in its frame, whatever the flight does (no route, a route, a
/// diversion, no fix, GPS lost, 9.9 → 10.0 NM, 59 → 60 min, a long name, a long typed frequency); nothing
/// cut at the in-flight sizes; what VoiceOver and the replays read.
///
/// Until 6.2 the iPad's strip had three cells with no route and four with one (`nextWaypoint` nil or not),
/// so they divided again at the arming of a route, and the next waypoint's figures were on the map's card,
/// on MAP only.
@MainActor
final class ReadBandLayoutTests: XCTestCase {

    private typealias Sample = ReadBandSample

    /// The widths the band is laid out at: an iPad Air in portrait and on its side, an iPhone 17 Pro and a
    /// 6.1" iPhone 17e.
    private static let layouts: [(name: String, layout: CockpitLayout, width: CGFloat)] = [
        ("iPad portrait", .wide, 820), ("iPad landscape", .wide, 1_180),
        ("iPhone 17 Pro", .narrow, 402), ("iPhone 17e", .narrow, 390),
    ]

    // MARK: - One height, every cell in its frame

    func testTheBandHoldsStillThroughEveryState() {
        for (name, layout, width) in Self.layouts {
            for language in AppLanguage.shipped {
                let reference = parts(Sample.states[0], layout, width, language)
                let referenceHeight = height(Sample.states[0], layout, width, language)
                XCTAssertFalse(reference.isEmpty)
                for state in Sample.states.dropFirst() {
                    XCTAssertEqual(height(state, layout, width, language), referenceHeight, accuracy: 0.5,
                                   "\(state.name): the band's height, \(name), \(language)")
                    let frames = parts(state, layout, width, language)
                    XCTAssertEqual(Set(frames.keys), Set(reference.keys), "\(state.name): the same parts, \(name)")
                    for (part, frame) in reference {
                        guard let other = frames[part] else { continue }
                        assertSameFrame(other, frame, "\(state.name): \(part), \(name), \(language)")
                    }
                }
            }
        }
    }

    /// With the GPS lost, TRK is flagged as GS and ALT are: the strip draws the same whatever track the last fix
    /// had. It drew "083°" plainly, as if live. (review UX11-37)
    func testWithTheGPSLostTheTrackIsHiddenAsGSAndALTAre() throws {
        func png(_ status: GPSSignalStatus, heading: Double) throws -> Data {
            let strip = CockpitInstrumentStrip(speedKnots: 104, targetSpeed: nil, gpsSignalStatus: status,
                                               altitudeFeet: 4_500, headingDegrees: heading, kneeboard: true)
                .environment(\.cockpitTheme, CockpitTheme.day)
            let renderer = ImageRenderer(content: strip.frame(width: 600))
            renderer.scale = 1
            return try XCTUnwrap(renderer.uiImage?.pngData())
        }
        XCTAssertNotEqual(try png(.good, heading: 83), try png(.good, heading: 271), "a live track shows")
        XCTAssertEqual(try png(.lost, heading: 83), try png(.lost, heading: 271), "with the GPS lost, no track shows")
    }

    /// With the GPS lost, NEXT's bearing, distance, ETE and ETA read "—", the waypoint's name kept; they read as
    /// live for minutes after the last fix. (review UX11-37)
    func testWithTheGPSLostNextsFiguresGo() throws {
        var plan = FlightPlan(name: "LSZQ → LSGC", waypoints: [
            FlightPlanWaypoint(name: "LSZQ", coordinate: .init(latitude: 47.4247, longitude: 7.1869)),
            FlightPlanWaypoint(name: "E", coordinate: .init(latitude: 47.00, longitude: 6.90)),
            FlightPlanWaypoint(name: "LSGC", coordinate: .init(latitude: 47.0839, longitude: 6.7928)),
        ], plannedDepartureTime: Date())
        plan.calculateRouteData()
        let fix = CLLocation(latitude: 46.9, longitude: 7.2)
        let live = NextFigures.readBand(plan: plan, location: fix, groundSpeedKnots: 100, gpsStatus: .good)
        XCTAssertNotEqual(live.distanceText, "— NM")
        let lost = NextFigures.readBand(plan: plan, location: fix, groundSpeedKnots: 100, gpsStatus: .lost)
        XCTAssertEqual([lost.bearingText, lost.distanceText, lost.eteText, lost.etaClock], ["—", "— NM", "— min", "—"])
        XCTAssertEqual(lost.ident, live.ident, "the name stays")
    }

    /// The iPad's strip has its four cells in every state: NEXT is there with no route ("—"), so GS, ALT
    /// and TRK never divide the strip again, and they keep their widest values' width.
    func testTheIPadStripKeepsFourCellsWithOrWithoutARoute() throws {
        for width in [CGFloat(820), 1_180] {
            let withRoute = parts(Sample.states[0], .wide, width, "en")
            let noRoute = parts(try XCTUnwrap(Sample.states.first { $0.name == "no route" }), .wide, width, "en")
            for part in [ReadBandPart.speed, .altitude, .track, .next] {
                let a = try XCTUnwrap(withRoute[part], "\(part) at \(width)")
                let b = try XCTUnwrap(noRoute[part], "\(part) with no route at \(width)")
                assertSameFrame(a, b, "\(part) at \(width)")
            }
            let next = try XCTUnwrap(withRoute[.next])
            let track = try XCTUnwrap(withRoute[.track])
            XCTAssertGreaterThan(next.minX, track.maxX - 1, "NEXT after TRK")
            XCTAssertGreaterThan(next.width, width == 820 ? 300 : 650, "NEXT takes what GS, ALT and TRK leave (\(next.width))")
        }
    }

    /// The iPad on its side (6.2, PR 4): NEXT's figures on one row beside the name, on the name's line,
    /// where the cell is some 700 pt wide; in portrait one per line at the cell's right. The strip keeps its
    /// height, so nothing under it moves when the iPad turns; and the choice is the width's, the same in
    /// every state (`testTheBandHoldsStillThroughEveryState` holds the frames at 1180).
    func testOnItsSideTheIPadsFiguresSitOnOneRowBesideTheName() throws {
        let metrics = ReadBandMetrics(.kneeboard)
        for language in AppLanguage.shipped {
            for state in Sample.states {
                let side = parts(state, .wide, 1_180, language)
                let upright = parts(state, .wide, 820, language)
                let row = try XCTUnwrap(side[.nextFigures], "\(state.name), \(language)")
                let column = try XCTUnwrap(upright[.nextFigures])
                let name = try XCTUnwrap(side[.nextName])
                XCTAssertLessThan(row.height, metrics.figureSize * 2, "one row on its side: \(row), \(state.name)")
                XCTAssertGreaterThan(column.height, metrics.figureSize * 4, "four lines upright: \(column)")
                XCTAssertGreaterThan(row.minX, name.minX + StripNextCell.nameRoom - 1, "beside the name's room")
                XCTAssertEqual(row.maxY, name.maxY, accuracy: 8, "on the name's line: \(row) / \(name)")
                XCTAssertEqual(try XCTUnwrap(side[.strip]).height, try XCTUnwrap(upright[.strip]).height, accuracy: 0.5,
                               "the strip as tall on its side as upright, \(state.name), \(language)")
            }
        }
    }

    // MARK: - The phone's column on its side (6.2, PR 5)

    /// The column's read rows: the strip at 28 pt, then the next line over the NOW line (a Pro Max), or one
    /// line for both under 400 pt tall (an iPhone 17e, a 17), at the column's width.
    private static let columnForms: [(name: String, merges: Bool)] = [("two lines", false), ("merged", true)]

    /// One height and every part in its frame through every state, in both forms and both languages: a
    /// diversion (the name framed in amber, no tag coming), no fix, 59 → 60 min, a long name, a typed NOW.
    func testTheColumnsRowsHoldStillThroughEveryState() {
        let width = FlightView.cockpitColumnWidth
        for (name, merges) in Self.columnForms {
            for language in AppLanguage.shipped {
                let reference = parts(Sample.states[0], .columns, width, language, merges: merges)
                let referenceHeight = height(Sample.states[0], .columns, width, language, merges: merges)
                XCTAssertNotNil(reference[.nextLine], "\(name): the next line")
                XCTAssertNotNil(reference[.nowLine], "\(name): NOW")
                for state in Sample.states.dropFirst() {
                    XCTAssertEqual(height(state, .columns, width, language, merges: merges), referenceHeight, accuracy: 0.5,
                                   "\(state.name): the rows' height, \(name), \(language)")
                    let frames = parts(state, .columns, width, language, merges: merges)
                    XCTAssertEqual(Set(frames.keys), Set(reference.keys), "\(state.name): the same parts, \(name)")
                    for (part, frame) in reference {
                        guard let other = frames[part] else { continue }
                        assertSameFrame(other, frame, "\(state.name): \(part), \(name), \(language)")
                    }
                }
            }
        }
    }

    /// The column's height budget (the author's answer to the plan's Q2): the strip at 28 pt, 70 pt with its
    /// labels at 17; one line of under 30 pt under 400 pt tall; the next line and the NOW line in some 74 pt
    /// on a Pro Max. With the header row, the picker and the band two by two, the column holds in an iPhone
    /// 17e's 370 pt (`CockpitColumnFitTests`).
    func testTheColumnsRowsKeepToTheirHeight() throws {
        // The strip's labels are the device's label size (20 pt on the iPad the suite runs on).
        try XCTSkipUnless(CockpitScale.current == .phone, "laid out at the phone's sizes: run it on an iPhone")
        let width = FlightView.cockpitColumnWidth
        for language in AppLanguage.shipped {
            let merged = parts(Sample.states[0], .columns, width, language, merges: true)
            let twoLines = parts(Sample.states[0], .columns, width, language)
            let strip = try XCTUnwrap(merged[.strip])
            XCTAssertLessThanOrEqual(strip.height, 71, "the strip at 28 pt, \(language)")
            XCTAssertLessThanOrEqual(try XCTUnwrap(merged[.rows]).height, 104, "strip and merged line, \(language)")
            XCTAssertLessThanOrEqual(try XCTUnwrap(twoLines[.rows]).height, 150, "strip and two lines, \(language)")
            // One line: the name, its ETE and NOW on the same row.
            let next = try XCTUnwrap(merged[.nextLine]), now = try XCTUnwrap(merged[.nowLine])
            XCTAssertEqual(next.minY, now.minY, accuracy: 0.5, "NOW beside the next waypoint, \(language)")
            XCTAssertLessThanOrEqual(next.height, 30)
            XCTAssertGreaterThanOrEqual(now.minX, next.maxX, "NOW after it")
            // Two lines: NOW under the next waypoint.
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(twoLines[.nowLine]).minY, try XCTUnwrap(twoLines[.nextLine]).maxY)
            XCTAssertEqual(strip.height, try XCTUnwrap(twoLines[.strip]).height, accuracy: 0.5)
        }
        // The strip's values at 28 pt in the column, at the label's 17 beside them.
        XCTAssertEqual(CockpitInstrumentStrip.compactValueSize, 28)
    }

    /// The names whole in the column's lines: "ST-URSANNE" at the label's size beside its ETE and NOW (the
    /// merged line), "SAIGNELÉGIER" beside its distance and ETE (the next line), in both languages, with a
    /// 12-hour clock too (the ETA is not on these lines). A longer name on the merged line scales, whole.
    func testTheColumnsLinesHoldTheNamesAtTheLabelSize() throws {
        let metrics = ReadBandMetrics(.phone)
        let width = FlightView.cockpitColumnWidth
        for language in AppLanguage.shipped {
            let merged = try XCTUnwrap(parts(Sample.states[0], .columns, width, language, merges: true)[.nextName])
            XCTAssertLessThanOrEqual(textWidth("ST-URSANNE", size: metrics.labelSize, bold: true, mono: true), merged.width,
                                     "the merged line's name, \(language): \(merged.width) pt")
            let next = try XCTUnwrap(parts(Sample.states[0], .columns, width, language)[.nextName])
            XCTAssertLessThanOrEqual(textWidth("SAIGNELÉGIER", size: metrics.labelSize, bold: true, mono: true), next.width,
                                     "the next line's name, \(language): \(next.width) pt")
            // "SAIGNELÉGIER" on the merged line: smaller, never under half the name's size.
            XCTAssertLessThanOrEqual(textWidth("SAIGNELÉGIER", size: metrics.identSize * ReadBandMetrics.columnNameMinimumScale,
                                               bold: true, mono: true), merged.width)
        }
    }

    /// Before the taxi (no strip), the column has NOW alone, from START FLIGHT on, as the portrait's card.
    func testWithoutTheStripTheColumnHasNOWAlone() {
        let width = FlightView.cockpitColumnWidth
        for merges in [true, false] {
            final class Box { var parts: [ReadBandPart: CGRect] = [:] }
            let box = Box()
            let rows = CockpitReadRows(layout: .columns, mergesLines: merges, scale: .phone, strip: nil, next: Sample.next(),
                                       now: Sample.nowField, nextFrequency: Sample.nextField, onShowRoute: {},
                                       onLayout: { box.parts[$0] = $1 })
                .frame(width: width)
                .environment(\.cockpitTheme, CockpitTheme.resolve(.day))
            let renderer = ImageRenderer(content: rows)
            renderer.proposedSize = ProposedViewSize(width: width, height: nil)
            _ = renderer.uiImage
            XCTAssertNil(box.parts[.nextLine], "no next line before the taxi, merged \(merges)")
            XCTAssertNotNil(box.parts[.nowLine], "NOW, merged \(merges)")
        }
    }

    // MARK: - Nothing cut

    /// iPad in portrait: "E (LSGC)" whole at the name's full size, "SAIGNELÉGIER" at the label's size at
    /// least, and DIVERT / DÉROUTEMENT whole, in the name's column; with a 12-hour clock too, should
    /// "10:58 PM" ever be wider than the distance.
    func testTheIPadNameColumnHoldsTheNamesAtTheirSizes() throws {
        let metrics = ReadBandMetrics(.kneeboard)
        let figures = [NextFigureTemplates.bearing, NextFigureTemplates.distance, NextFigureTemplates.ete,
                       NextFigureTemplates.clock].map { templateWidth($0, metrics) }.max() ?? 0
        let twelveHour = max(0, textWidth("10:58 PM", size: metrics.figureSize, bold: true, mono: true) - figures)
        for width in [CGFloat(820), 1_180] {
            for language in AppLanguage.shipped {
                let column = try XCTUnwrap(parts(Sample.states[0], .wide, width, language)[.nextName]).width - twelveHour
                XCTAssertLessThanOrEqual(textWidth("E (LSGC)", size: metrics.identSize, bold: true, mono: true), column,
                                         "\"E (LSGC)\" at \(metrics.identSize) pt, \(width), \(language)")
                XCTAssertLessThanOrEqual(textWidth("SAIGNELÉGIER", size: metrics.labelSize, bold: true, mono: true), column,
                                         "\"SAIGNELÉGIER\" at \(metrics.labelSize) pt, \(width), \(language)")
                XCTAssertLessThanOrEqual(textWidth(L10n.Read.divertTag(language: language), size: metrics.labelSize, bold: true) + 12,
                                         column, "the DIVERT tag, \(width), \(language)")
            }
        }
    }

    /// The phone's next line: "SAIGNELÉGIER" and DÉROUTEMENT whole at the phone's label size beside the
    /// figures, on a 6.1" phone too, with a 12-hour clock too, and the name with the Companion's turn arrow
    /// before it.
    func testThePhoneNextLineHoldsTheNamesAtTheirSizes() {
        let metrics = ReadBandMetrics(.phone)
        for (_, layout, width) in Self.layouts where layout == .narrow {
            // The card's and the line's padding, the figures' column, the gap.
            let figures = max(templateWidth(NextFigureTemplates.bearing, metrics) + metrics.figureGap
                                + templateWidth(NextFigureTemplates.distance, metrics),
                              templateWidth(NextFigureTemplates.ete, metrics) + metrics.figureGap
                                + templateWidth(NextFigureTemplates.clock, metrics) + twelveHourClockAllowance(metrics))
            let column = width - 24 - 2 * metrics.cellPadding - figures - metrics.figureGap
            for language in AppLanguage.shipped {
                XCTAssertLessThanOrEqual(textWidth("SAIGNELÉGIER", size: metrics.labelSize, bold: true, mono: true),
                                         column - ReadBandNextLine.arrowSize - 6,
                                         "\"SAIGNELÉGIER\" after the turn arrow at \(width), \(language)")
                XCTAssertLessThanOrEqual(textWidth(L10n.Read.divertTag(language: language), size: metrics.labelSize, bold: true) + 12,
                                         column, "the DIVERT tag at \(width), \(language)")
                XCTAssertLessThanOrEqual(textWidth(L10n.Read.nextColumn(language: language), size: metrics.labelSize), column)
            }
        }
    }

    /// NOW | NEXT with the stations the planner gives (a field's "LSGC TWR", the area's "Zurich Info"): the
    /// frequency and the station whole, at their sizes, in an iPad's half, on the phone's NOW line.
    func testAFrequencyAndItsStationFitTheirCell() {
        for (scale, cell) in [(CockpitScale.kneeboard, CGFloat(820 - 32) / 2), (.phone, CGFloat(390 - 24))] {
            let metrics = ReadBandMetrics(scale)
            let tag = max(textWidth("NOW", size: metrics.labelSize, bold: true), textWidth("NEXT", size: metrics.labelSize, bold: true),
                          textWidth("ACT", size: metrics.labelSize, bold: true), textWidth("SUIV", size: metrics.labelSize, bold: true))
            for station in ["Zurich Info", "LSGC TWR", "Geneva Info", "LSZQ AFIS"] {
                let wanted = 2 * metrics.cellPadding + tag + metrics.figureGap
                    + textWidth("120.375", size: metrics.frequencySize, bold: true, mono: true) + metrics.figureGap
                    + textWidth(station, size: metrics.labelSize)
                XCTAssertLessThanOrEqual(wanted, cell, "\(station), \(scale): \(wanted) pt in \(cell)")
            }
        }
    }

    func testTheTextIsNeverUnderTheInFlightSize() {
        for scale in [CockpitScale.kneeboard, .phone] {
            let metrics = ReadBandMetrics(scale)
            let floor = CockpitType.label(for: scale)
            XCTAssertEqual(floor, scale == .kneeboard ? 20 : 17)
            XCTAssertGreaterThanOrEqual(metrics.labelSize, floor)
            XCTAssertGreaterThanOrEqual(metrics.figureSize, floor)
            XCTAssertGreaterThanOrEqual(metrics.frequencySize, floor)
            XCTAssertGreaterThanOrEqual(metrics.identSize * metrics.identMinimumScale, floor - 0.001,
                                        "the name never scales under the label's size")
        }
    }

    /// Each figure in a cell as wide as its widest value: 9.9 → 10.0 NM, 59 min → 1:00 h, a figure → "—"
    /// move nothing beside them.
    func testEachFigureKeepsItsCell() {
        for scale in [CockpitScale.kneeboard, .phone] {
            let metrics = ReadBandMetrics(scale)
            assertOneSize(["—", "206°", "006°", "359°"], NextFigureTemplates.bearing, metrics)
            assertOneSize(["— NM", "9.9 NM", "10.0 NM", "105.0 NM"], NextFigureTemplates.distance, metrics)
            assertOneSize(["— min", "7 min", "59 min", "1:00 h", "9:59 h"], NextFigureTemplates.ete, metrics)
            assertOneSize(["—", DestinationFormat.clock(DestinationLineSample.at(9, 5)),
                           DestinationFormat.clock(DestinationLineSample.at(22, 58))], NextFigureTemplates.clock, metrics)
        }
    }

    // MARK: - The figures

    /// The text the cells show: the map card's formats, "—" where there is none.
    func testTheFiguresReadAsTheMapsCardWroteThem() {
        let next = Sample.next()
        XCTAssertEqual(next.bearingText, "206°")
        XCTAssertEqual(next.distanceText, "17.6 NM")
        XCTAssertEqual(next.eteText, "10 min", "17.6 NM at 104 kt")
        XCTAssertEqual(NextFigures.none.bearingText, "—")
        XCTAssertEqual(NextFigures.none.distanceText, "— NM")
        XCTAssertEqual(NextFigures.none.eteText, "— min")
        XCTAssertEqual(NextFigures.none.etaClock, "—")
        XCTAssertEqual(Sample.next(distance: 104).eteText, "1:00 h")
        XCTAssertNil(Sample.next(gs: 29).live, "no ETE under 30 kt")
        XCTAssertEqual(Sample.next(ident: "E", full: "E (LSGC)").fullIdent, "E (LSGC)")
        XCTAssertEqual(Sample.next(ident: "LSGC").fullIdent, "LSGC", "the plain name when there is no other")
    }

    /// What a pilot typed for a waypoint is read as the number to dial and its words, the words in the
    /// station's place: "119.175 Bern Information" never runs out of its cell as "119.175 Bern Inform…".
    func testATypedFrequencyIsSplitIntoItsNumberAndItsWords() {
        func shown(_ freq: String, station: String = "SAIGNELÉGIER") -> ReadBandFrequencyText {
            ReadBandFrequencyText(PhaseFrequency(station: station, freq: freq, highlighted: true, isEmergency: false))
        }
        XCTAssertEqual(shown("119.175 Bern Information"), .init(frequency: "119.175", station: "Bern Information"))
        XCTAssertEqual(shown("Bern Info 120.100"), .init(frequency: "120.100", station: "Bern Info"))
        XCTAssertEqual(shown("Info 124.705 / Tower 118.125 / Ground 121.900"), .init(frequency: "124.705", station: "Info"),
                       "of several, the first")
        XCTAssertEqual(shown("118.125", station: "LSGC TWR"), .init(frequency: "118.125", station: "LSGC TWR"))
        XCTAssertEqual(shown("120,375"), .init(frequency: "120,375", station: "SAIGNELÉGIER"), "a comma, as typed")
        XCTAssertEqual(shown("Bern Information"), .init(frequency: "Bern Information", station: "SAIGNELÉGIER"),
                       "no number: as typed")
        XCTAssertEqual(ReadBandFrequencyText(nil), .init(frequency: "—", station: ""))
    }

    // MARK: - What VoiceOver and the replays read

    /// The phone's next line reads its name as a part of its own, "E", which the replays look for
    /// (rp-9 on the phone), and never the aerodrome.
    func testThePhoneLineReadsThePlainName() {
        let line = ReadBandSpeech.nextLine(Sample.next(ident: "E", full: "E (LSGC)", bearing: 172, distance: 2.4),
                                           language: "en")
        XCTAssertTrue(line.components(separatedBy: ", ").contains("E"), line)
        XCTAssertFalse(line.contains("LSGC"), line)
        XCTAssertTrue(line.hasPrefix("Next, E, bearing 172 degrees, 2.4 nautical miles, 1 minute, overhead at "), line)
        // French figures and units are joined by no-break spaces.
        let french = ReadBandSpeech.nextLine(Sample.next(ident: "E", bearing: 172, distance: 2.4), language: "fr")
            .replacingOccurrences(of: "\u{00A0}", with: " ").replacingOccurrences(of: "\u{202F}", with: " ")
        XCTAssertTrue(french.components(separatedBy: ", ").contains("E"), french)
        XCTAssertTrue(french.hasPrefix("Suivant, E, relèvement 172 degrés, 2,4 milles marins, 1 minute, à la verticale à "), french)
        XCTAssertEqual(ReadBandSpeech.nextLine(.none, language: "en"), "Next, no waypoint ahead")
        XCTAssertEqual(ReadBandSpeech.nextLine(.none, language: "fr"), "Suivant, aucun point à venir")
        let diverting = ReadBandSpeech.nextLine(Sample.next(ident: "LSZG", diverting: true, bearing: nil, distance: nil),
                                                language: "en")
        XCTAssertEqual(diverting, "DIVERT, LSZG")
    }

    /// The iPad's NEXT says what it shows: "Next, E (LSGC)" (a UI test finds the text), "Diverting to LSZG".
    func testTheNextCellSaysWhatItShows() {
        XCTAssertEqual(ReadBandSpeech.ident(Sample.next(ident: "E", full: "E (LSGC)"), shown: "E (LSGC)", language: "en"),
                       "Next, E (LSGC)")
        XCTAssertEqual(ReadBandSpeech.ident(Sample.next(ident: "LSZG", diverting: true), shown: "LSZG", language: "en"),
                       "Diverting to LSZG")
        XCTAssertEqual(ReadBandSpeech.ident(Sample.next(ident: "LSZG", diverting: true), shown: "LSZG", language: "fr"),
                       "Déroutement vers LSZG")
        XCTAssertEqual(ReadBandSpeech.frequency(title: "NOW", item: Sample.nowField), "NOW, 120.375, LSZQ AFIS")
        XCTAssertEqual(ReadBandSpeech.frequency(title: "NEXT", item: nil), "NEXT, —")
        XCTAssertEqual(ReadBandSpeech.distance(10, language: "en"), "10 nautical miles")
    }

    /// A due NEXT says so, and the phone's NOW line reads both it and NOW. (6.4.3)
    func testADueNextSaysSo() {
        XCTAssertEqual(ReadBandSpeech.due(now: Sample.nowField, next: Sample.due, language: "en"),
                       "NOW, 120.375, LSZQ AFIS, NEXT, 120.105, LSZG TWR HX, due")
        XCTAssertEqual(ReadBandSpeech.due(now: Sample.nowField, next: Sample.due, language: "fr"),
                       "ACT, 120.375, LSZQ AFIS, SUIV, 120.105, LSZG TWR HX, à contacter")
    }

    // MARK: - Stack

    func testTheBandRendersWithinHalfTheDeviceStack() {
        let used = StackProbe.bytesUsed {
            for (_, layout, width) in Self.layouts {
                for state in Sample.states.prefix(3) {
                    let renderer = ImageRenderer(content: band(state, layout, width, "en"))
                    renderer.proposedSize = ProposedViewSize(width: width, height: nil)
                    _ = renderer.uiImage
                }
            }
        }
        XCTAssertLessThan(used, (1 << 20) / 2, "the read band used \(used / 1_024) KB of stack")
    }

    // MARK: - Renders for review

    /// Writes every state, on an iPad and a phone, in English and French, as PNGs into the folder named by
    /// READBAND_SHOTS (`TEST_RUNNER_READBAND_SHOTS` on xcodebuild's command line). Skipped without it.
    func testRenderEveryStateForReview() throws {
        guard let folder = ProcessInfo.processInfo.environment["READBAND_SHOTS"], !folder.isEmpty else {
            throw XCTSkip("set READBAND_SHOTS to a folder to write the renders")
        }
        let directory = URL(fileURLWithPath: folder, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, layout, width) in Self.layouts {
            for language in AppLanguage.shipped {
                let all = VStack(alignment: .leading, spacing: 10) {
                    ForEach(Sample.states, id: \.name) { state in
                        Text(verbatim: state.name).font(.caption).foregroundColor(.gray).padding(.horizontal, 16)
                        self.band(state, layout, width, language)
                    }
                }
                .padding(.vertical, 12)
                let file = name.lowercased().replacingOccurrences(of: " ", with: "-") + "-\(language).png"
                try writePNG(all, width: width, to: directory.appendingPathComponent(file))
            }
        }
        // The phone's column on its side, both forms.
        for (name, merges) in Self.columnForms {
            for language in AppLanguage.shipped {
                let all = VStack(alignment: .leading, spacing: 10) {
                    ForEach(Sample.states, id: \.name) { state in
                        Text(verbatim: state.name).font(.caption).foregroundColor(.gray).padding(.horizontal, 16)
                        self.band(state, .columns, FlightView.cockpitColumnWidth, language, merges: merges)
                    }
                }
                .padding(.vertical, 12)
                let file = "column-" + name.replacingOccurrences(of: " ", with: "-") + "-\(language).png"
                try writePNG(all, width: FlightView.cockpitColumnWidth, to: directory.appendingPathComponent(file))
            }
        }
    }

    // MARK: - Helpers

    private typealias State = (name: String, strip: StripReading, next: NextFigures, now: PhaseFrequency?,
                               nextFrequency: PhaseFrequency?)

    private func band(_ state: State, _ layout: CockpitLayout, _ width: CGFloat, _ language: String,
                      merges: Bool = false, onLayout: ((ReadBandPart, CGRect) -> Void)? = nil) -> some View {
        CockpitReadRows(layout: layout, mergesLines: merges, scale: layout == .wide ? .kneeboard : .phone, strip: state.strip,
                        next: state.next, now: state.now, nextFrequency: state.nextFrequency, onShowRoute: {},
                        onNextTap: {}, onSpeedTap: {}, language: language, onLayout: onLayout)
            .frame(width: width)
            .environment(\.cockpitTheme, CockpitTheme.resolve(.day))
    }

    /// Where each part of the band landed, in its space.
    private func parts(_ state: State, _ layout: CockpitLayout, _ width: CGFloat,
                       _ language: String, merges: Bool = false) -> [ReadBandPart: CGRect] {
        final class Box { var parts: [ReadBandPart: CGRect] = [:] }
        let box = Box()
        let renderer = ImageRenderer(content: band(state, layout, width, language, merges: merges,
                                                   onLayout: { box.parts[$0] = $1 }))
        renderer.proposedSize = ProposedViewSize(width: width, height: nil)
        _ = renderer.uiImage
        return box.parts
    }

    private func height(_ state: State, _ layout: CockpitLayout, _ width: CGFloat, _ language: String,
                        merges: Bool = false) -> CGFloat {
        UIHostingController(rootView: band(state, layout, width, language, merges: merges))
            .sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
    }

    private func assertSameFrame(_ a: CGRect, _ b: CGRect, _ message: String,
                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a.minX, b.minX, accuracy: 0.5, message, file: file, line: line)
        XCTAssertEqual(a.minY, b.minY, accuracy: 0.5, message, file: file, line: line)
        XCTAssertEqual(a.width, b.width, accuracy: 0.5, message, file: file, line: line)
        XCTAssertEqual(a.height, b.height, accuracy: 0.5, message, file: file, line: line)
    }

    private func textWidth(_ text: String, size: CGFloat, bold: Bool = false, mono: Bool = false) -> CGFloat {
        let font = UIFont.aero(size: size, weight: bold ? .bold : .regular, monospaced: mono)
        return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    private func templateWidth(_ widest: [String], _ metrics: ReadBandMetrics) -> CGFloat {
        widest.map { textWidth($0, size: metrics.figureSize, bold: true, mono: true) }.max() ?? 0
    }

    /// What a device writing "10:58 PM" adds to the ETA's cell over the simulator's own clock (24-hour in
    /// a Swiss region): the band must fit either way, wherever the tests run.
    private func twelveHourClockAllowance(_ metrics: ReadBandMetrics) -> CGFloat {
        max(0, textWidth("10:58 PM", size: metrics.figureSize, bold: true, mono: true)
                - textWidth(NextWaypointReadout.widestETA, size: metrics.figureSize, bold: true, mono: true))
    }

    private func assertOneSize(_ texts: [String], _ widest: [String], _ metrics: ReadBandMetrics,
                               file: StaticString = #filePath, line: UInt = #line) {
        let sizes = texts.map { text in
            UIHostingController(rootView: DestinationFigureCell(text: text, widest: widest, font: metrics.figureFont,
                                                                color: .white))
                .sizeThatFits(in: CGSize(width: 1_000, height: 1_000))
        }
        for (text, size) in zip(texts, sizes) {
            XCTAssertEqual(size, sizes[0], "\"\(text)\" in \(widest)", file: file, line: line)
        }
    }

    private func writePNG(_ view: some View, width: CGFloat, to url: URL) throws {
        let content = view
            .frame(width: width)
            .background(CockpitTheme.day.background)
            .environment(\.cockpitTheme, .day)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 2
        renderer.proposedSize = ProposedViewSize(width: width, height: nil)
        let data = try XCTUnwrap(renderer.uiImage?.pngData(), "rendered \(url.lastPathComponent)")
        try data.write(to: url)
    }
}
