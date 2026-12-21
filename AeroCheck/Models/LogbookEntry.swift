import Foundation

// MARK: - Logbook line (v5.0.0)
//
// Drafts the line an EASA Part-FCL logbook wants for a flight the app already recorded, per
// AMC1 FCL.050. It is a PREVIEW, not a logbook: capzlog and FOCA's own dLogbook are the two
// FCL.050-certified products in Switzerland, and the useful thing this app can do is fill in the
// columns it genuinely knows and hand them over, rather than pretend to be a system of record.
//
// What is derived, and what is not, matters here. Dates, places, block times and landings come
// from the recorded flight and are as good as the tracking. Function time is a JUDGEMENT — the app
// cannot know whether a flight was PIC or dual — so it is defaulted from a signal (the flight
// plan's instructor field) and left editable. Night time is not computed at all: EASA night runs
// from the end of evening civil twilight to the beginning of morning civil twilight, and a plausible
// wrong number in a logbook column is worse than an empty one the pilot fills in.

/// The pilot's role, i.e. AMC1 FCL.050's "pilot function time" group.
enum LogbookFunction: String, Codable, CaseIterable, Sendable {
    case pic
    case dual
    case coPilot
    case instructor
}

/// The pilot's edits to the derived line. Everything is optional: absent means "use what the flight
/// says", so a line stays correct if the underlying flight is later reconciled.
struct LogbookOverrides: Codable, Equatable, Sendable {
    var picName: String?
    var function: LogbookFunction?
    /// Minutes flown at night, entered by the pilot. Deliberately not computed — see the note above.
    var nightMinutes: Int?
    /// Minutes under IFR, entered by the pilot.
    var ifrMinutes: Int?
    /// Landings made at night, entered by the pilot.
    ///
    /// Hardcoding this to 0 was the one place the file's own "a plausible wrong number is worse than
    /// an empty one" rule was broken in the wrong direction: night TIME was correctly left for the
    /// pilot, but the landings were actively ASSERTED as day landings — on screen, in the CSV and in
    /// the PDF column that FCL.060 night recency is counted off. Absent still means "all day", which
    /// is right for the overwhelming majority of flights; it is now a claim the pilot can correct.
    /// (review F25)
    var landingsNight: Int?
    var remarks: String?

    var isEmpty: Bool {
        picName == nil && function == nil && nightMinutes == nil && ifrMinutes == nil
            && landingsNight == nil && (remarks?.isEmpty ?? true)
    }
}

/// One rendered logbook line. Values are strings because this exists to be read, copied and pasted
/// into a logbook — the arithmetic has already happened.
struct LogbookLine: Equatable, Sendable {
    var date: String
    var departurePlace: String
    var departureTimeUTC: String
    var arrivalPlace: String
    var arrivalTimeUTC: String
    var aircraftModel: String
    var aircraftRegistration: String
    var singlePilotTime: String
    var totalTime: String
    var picName: String
    var landingsDay: Int
    var landingsNight: Int
    var nightTime: String
    var ifrTime: String
    /// The role itself, not just its label. The form has one column per role and the time goes under
    /// exactly one of them, so the row layout needs to compare roles rather than localized words.
    var function: LogbookFunction
    var functionLabel: String
    var functionTime: String
    var remarks: String

    /// Column order as AMC1 FCL.050 lists them, for CSV export and the copied text.
    static let csvHeader = [
        "Date", "Departure", "Dep time (UTC)", "Arrival", "Arr time (UTC)",
        "Aircraft model", "Registration", "SE time", "Total time", "PIC name",
        "Ldg day", "Ldg night", "Night", "IFR", "Function", "Function time", "Remarks",
    ]

    var csvRow: [String] {
        [
            date, departurePlace, departureTimeUTC, arrivalPlace, arrivalTimeUTC,
            aircraftModel, aircraftRegistration, singlePilotTime, totalTime, picName,
            String(landingsDay), String(landingsNight), nightTime, ifrTime,
            functionLabel, functionTime, remarks,
        ]
    }
}

// MARK: - The form's own layout (v5.x)

/// The AMC1 FCL.050 form's twelve column groups, with this flight's values already in the cells.
///
/// The label:value list elsewhere answers "what did the app derive?". A pilot sitting in front of a
/// paper logbook is asking a different question — "which box does this go in?" — and answering it
/// from a vertical list means translating as well as copying, which is where transcription errors
/// come from. Same numbers, laid out the way the form lays them out.
///
/// Column titles and sub-headings are deliberately NOT localized: they are the headings printed on
/// the form the pilot is copying into, and a translated heading would stop matching the paper.
struct LogbookFormRow: Equatable, Sendable {
    struct Cell: Equatable, Sendable {
        /// The sub-column heading; empty when the group is a single unlabelled column.
        let label: String
        let value: String
    }

    struct Group: Equatable, Sendable {
        let title: String
        let cells: [Cell]
    }

    var groups: [Group]

    /// Group titles and sub-headings, in the form's own order. Locked against the PDF export's
    /// column list by `LogbookFormRowTests` — the screen and the printout must describe the same form.
    static let layout: [(title: String, subtitles: [String])] = [
        ("DATE", ["dd/mm/yy"]),
        ("DEPARTURE", ["PLACE", "TIME"]),
        ("ARRIVAL", ["PLACE", "TIME"]),
        ("AIRCRAFT", ["MAKE, MODEL", "REGISTRATION"]),
        ("SINGLE-PILOT TIME", ["SE", "ME"]),
        ("MULTI-PILOT", ["TIME"]),
        ("TOTAL TIME", ["OF FLIGHT"]),
        ("NAME(S) PIC", [""]),
        ("LANDINGS", ["DAY", "NIGHT"]),
        ("OPERATIONAL CONDITION TIME", ["NIGHT", "IFR"]),
        ("PILOT FUNCTION TIME", ["PIC", "CO-PILOT", "DUAL", "INSTR"]),
        ("REMARKS AND ENDORSEMENTS", [""]),
    ]

    static func build(from line: LogbookLine) -> LogbookFormRow {
        // Function time goes under exactly one role. The other three stay blank rather than zero:
        // a logbook column reading "0:00" claims the pilot logged nothing in that role, which is a
        // different statement from not having flown in it.
        func functionTime(_ role: LogbookFunction) -> String {
            line.function == role ? line.functionTime : ""
        }

        let values: [[String]] = [
            [line.date],
            [line.departurePlace, line.departureTimeUTC],
            [line.arrivalPlace, line.arrivalTimeUTC],
            [line.aircraftModel, line.aircraftRegistration],
            // ME is blank on purpose: every aircraft this app knows is single-engine.
            [line.singlePilotTime, ""],
            [""],
            [line.totalTime],
            [line.picName],
            [String(line.landingsDay), line.landingsNight > 0 ? String(line.landingsNight) : ""],
            [line.nightTime, line.ifrTime],
            [functionTime(.pic), functionTime(.coPilot), functionTime(.dual), functionTime(.instructor)],
            [line.remarks],
        ]

        return LogbookFormRow(groups: zip(layout, values).map { entry, cellValues in
            Group(title: entry.title,
                  cells: zip(entry.subtitles, cellValues).map(Cell.init))
        })
    }
}

// MARK: - Totals

/// The numbers the AMC1 FCL.050 form's three total rows want: TOTAL THIS PAGE, TOTAL FROM PREVIOUS
/// PAGES, TOTAL TIME.
///
/// Minutes, not the formatted strings `LogbookLine` carries — a total has to be added up, and adding
/// up "1:30" strings is how a logbook ends up not balancing.
struct LogbookTotals: Equatable, Sendable {
    var totalMinutes = 0
    /// Single-pilot single-engine. Every aircraft this app knows is SE piston, so this tracks the
    /// total; the column exists because the form has it.
    var singlePilotSEMinutes = 0
    var multiPilotMinutes = 0
    var nightMinutes = 0
    var ifrMinutes = 0
    var landingsDay = 0
    var landingsNight = 0
    var picMinutes = 0
    var coPilotMinutes = 0
    var dualMinutes = 0
    var instructorMinutes = 0

    static let zero = LogbookTotals()

    static func + (a: LogbookTotals, b: LogbookTotals) -> LogbookTotals {
        LogbookTotals(
            totalMinutes: a.totalMinutes + b.totalMinutes,
            singlePilotSEMinutes: a.singlePilotSEMinutes + b.singlePilotSEMinutes,
            multiPilotMinutes: a.multiPilotMinutes + b.multiPilotMinutes,
            nightMinutes: a.nightMinutes + b.nightMinutes,
            ifrMinutes: a.ifrMinutes + b.ifrMinutes,
            landingsDay: a.landingsDay + b.landingsDay,
            landingsNight: a.landingsNight + b.landingsNight,
            picMinutes: a.picMinutes + b.picMinutes,
            coPilotMinutes: a.coPilotMinutes + b.coPilotMinutes,
            dualMinutes: a.dualMinutes + b.dualMinutes,
            instructorMinutes: a.instructorMinutes + b.instructorMinutes
        )
    }

    /// `pilot` must be the SAME context the lines were built with. The page total and the lines
    /// above it disagreeing about which column a flight belongs in is exactly the arithmetic error
    /// an audit finds — and a student whose lines say Dual while the total says PIC is that error.
    static func forFlights(_ flights: [Flight],
                           pilot: LogbookLineBuilder.PilotContext = .unknown) -> LogbookTotals {
        flights.reduce(.zero) { $0 + forFlight($1, pilot: pilot) }
    }

    static func forFlight(_ flight: Flight,
                          pilot: LogbookLineBuilder.PilotContext = .unknown) -> LogbookTotals {
        // No block times means no duration to log. The date columns fall back to engine or GPS
        // times, but a total is arithmetic and must not be invented from a weaker source.
        // The same minutes the line shows, so the page total is the sum of its lines. (v5.2)
        let minutes = flight.blockMinutes ?? 0
        var totals = LogbookTotals(
            totalMinutes: minutes,
            singlePilotSEMinutes: minutes,
            nightMinutes: flight.logbook?.nightMinutes ?? 0,
            ifrMinutes: flight.logbook?.ifrMinutes ?? 0,
            landingsDay: max(0, flight.totalLandings - (flight.logbook?.landingsNight ?? 0)),
            landingsNight: min(flight.totalLandings, flight.logbook?.landingsNight ?? 0)
        )
        switch LogbookLineBuilder.function(for: flight, overrides: flight.logbook, pilot: pilot) {
        case .pic:        totals.picMinutes = minutes
        case .coPilot:    totals.coPilotMinutes = minutes
        case .dual:       totals.dualMinutes = minutes
        case .instructor: totals.instructorMinutes = minutes
        }
        return totals
    }
}

// MARK: - Builder

/// Turns a recorded flight into a logbook line. Pure and testable: everything it needs arrives as a
/// parameter, so there is no clock, no locale surprise and no service.
enum LogbookLineBuilder {

    /// `defaultPilotName` is the pilot's own name from settings; EASA wants the PIC named, and
    /// "SELF" is the accepted convention when that is the person writing the logbook.
    /// Who is writing this logbook, so the line can be filled from the pilot's own situation.
    ///
    /// A licensed pilot logs PIC; a student logs dual with the instructor named in the PIC column.
    /// The app cannot tell them apart from a flight, which is why this is a setting.
    struct PilotContext: Equatable, Sendable {
        var name: String?
        var isStudent: Bool = false
        /// The usual instructor, when the flight's own plan does not name one.
        var instructorName: String?

        static let unknown = PilotContext()
    }

    static func build(
        flight: Flight,
        overrides: LogbookOverrides? = nil,
        defaultPilotName: String? = nil,
        pilot: PilotContext = .unknown
    ) -> LogbookLine {
        let pilot = PilotContext(name: pilot.name ?? defaultPilotName,
                                 isStudent: pilot.isStudent,
                                 instructorName: pilot.instructorName)
        let blockOff = flight.blockOffTime ?? flight.engineStartTime ?? flight.startTime
        let blockOn = flight.blockOnTime ?? flight.engineShutdownTime ?? flight.stopTime

        // To the minute, from the times printed on the same line. (v5.2)
        let totalText = formatMinutes(flight.blockMinutes ?? 0)

        let inferredFunction = function(for: flight, overrides: overrides, pilot: pilot)

        // Landings: the detector separates full stops from touch-and-gos, and a logbook counts
        // landings, so both belong in the day column unless the pilot says otherwise — which they
        // now can, via `LogbookOverrides.landingsNight`. (review F25)
        let landings = flight.totalLandings
        let nightLandings = min(landings, max(0, overrides?.landingsNight ?? 0))
        let nightMinutes = overrides?.nightMinutes ?? 0
        let ifrMinutes = overrides?.ifrMinutes ?? 0

        return LogbookLine(
            date: formatDate(blockOff),
            departurePlace: flight.departureAirportIdent ?? "",
            departureTimeUTC: formatTimeUTC(blockOff),
            arrivalPlace: flight.arrivalAirportIdent ?? "",
            arrivalTimeUTC: formatTimeUTC(blockOn),
            aircraftModel: flight.aircraftType ?? flight.airplane,
            aircraftRegistration: flight.aircraftRegistration ?? "",
            singlePilotTime: totalText,
            totalTime: totalText,
            picName: resolvedPICName(overrides: overrides,
                                     pilot: pilot,
                                     function: inferredFunction,
                                     flight: flight),
            landingsDay: max(0, landings - nightLandings),
            landingsNight: min(landings, nightLandings),
            nightTime: formatMinutes(nightMinutes),
            ifrTime: formatMinutes(ifrMinutes),
            function: inferredFunction,
            functionLabel: label(for: inferredFunction),
            functionTime: totalText,
            remarks: overrides?.remarks ?? defaultRemarks(for: flight)
        )
    }

    /// A flight plan carrying an instructor is the one honest signal the app has that the flight was
    /// dual. Everything else defaults to PIC, which is what a private pilot flying alone logs.
    ///
    /// Shared with the totals builder rather than duplicated: the page total and the lines above it
    /// disagreeing about which column a flight belongs in is exactly the kind of arithmetic error an
    /// audit finds.
    static func function(for flight: Flight,
                         overrides: LogbookOverrides?,
                         pilot: PilotContext = .unknown) -> LogbookFunction {
        if let explicit = overrides?.function { return explicit }
        let instructor = flight.flightPlan?.instructor?.trimmingCharacters(in: .whitespaces)
        if instructor?.isEmpty == false { return .dual }
        // A student flies dual whether or not the plan happened to name the instructor. Defaulting
        // them to PIC would log every training flight as command time they did not have.
        return pilot.isStudent ? .dual : .pic
    }

    /// On a dual flight the PIC is the instructor, not the pilot writing the logbook — logging
    /// "SELF" there would be a false entry, so the instructor's name is used when it is known.
    private static func resolvedPICName(
        overrides: LogbookOverrides?,
        pilot: PilotContext,
        function: LogbookFunction,
        flight: Flight
    ) -> String {
        if let explicit = overrides?.picName, !explicit.isEmpty { return explicit }
        if function == .dual {
            // The flight's own instructor first — it is the specific fact. The settings name is the
            // fallback for a student who did not type it onto this particular plan.
            let onPlan = flight.flightPlan?.instructor?.trimmingCharacters(in: .whitespaces)
            if let onPlan, !onPlan.isEmpty { return onPlan }
            let usual = pilot.instructorName?.trimmingCharacters(in: .whitespaces)
            if let usual, !usual.isEmpty { return usual }
        }
        if let name = pilot.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty { return name }
        // A VALUE in the PIC column, not a column heading — so unlike the headings above it, this is
        // localized. "SELF" is an English-logbook convention that a French pilot's logbook does not
        // use. (review, localization 11)
        return L10n.Logbook.picSelf
    }

    private static func defaultRemarks(for flight: Flight) -> String {
        var parts: [String] = []
        let touchAndGoes = flight.landingCounts.touchAndGoes      // one per touchdown (6.4.1)
        if touchAndGoes > 0 {
            parts.append(L10n.Logbook.remarkTouchAndGo(touchAndGoes))
        }
        if flight.goAroundCount > 0 {
            parts.append(L10n.Logbook.remarkGoAround(flight.goAroundCount))
        }
        // The circuits' full stops before the last, as the share card and the flight page name them.
        // (6.3.0, the author's device check circ-9)
        if flight.stopAndGoCount > 0 {
            parts.append(L10n.Logbook.remarkStopAndGo(flight.stopAndGoCount))
        }
        return parts.joined(separator: ", ")
    }

    static func label(for function: LogbookFunction) -> String {
        switch function {
        case .pic:        return L10n.Logbook.functionPIC
        case .dual:       return L10n.Logbook.functionDual
        case .coPilot:    return L10n.Logbook.functionCoPilot
        case .instructor: return L10n.Logbook.functionInstructor
        }
    }

    // MARK: - Formatting
    //
    // UTC and 24-hour throughout: AMC1 FCL.050 is explicit that logbook times are UTC, and a local
    // time silently written into that column is the kind of error nobody catches at an audit.

    private static let utc = TimeZone(identifier: "UTC") ?? TimeZone(secondsFromGMT: 0)!

    static func formatDate(_ date: Date?) -> String {
        guard let date else { return "" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        guard let d = c.day, let m = c.month, let y = c.year else { return "" }
        return String(format: "%02d.%02d.%04d", d, m, y)
    }

    static func formatTimeUTC(_ date: Date?) -> String {
        guard let date else { return "" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let c = calendar.dateComponents([.hour, .minute], from: date)
        guard let h = c.hour, let m = c.minute else { return "" }
        return String(format: "%02d:%02d", h, m)
    }

    static func formatMinutes(_ minutes: Int) -> String {
        guard minutes > 0 else { return "" }
        return String(format: "%d:%02d", minutes / 60, minutes % 60)
    }

    /// A time typed in the logbook line's editor: "1:30" as the card prints it, or whole minutes ("90"). Nil for an
    /// empty or unreadable entry. Night and IFR were whole minutes on a number pad, under a card that prints h:mm.
    /// (review UX11-64)
    static func minutes(fromTyped text: String) -> Int? {
        let cleaned = text.trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return nil }
        let parts = cleaned.split(separator: ":", omittingEmptySubsequences: false)
        switch parts.count {
        case 1:
            guard let minutes = Int(parts[0]), minutes >= 0, minutes < 100_000 else { return nil }
            return minutes
        case 2:
            guard let hours = Int(parts[0]), let minutes = Int(parts[1]), hours >= 0, hours < 1_000,
                  (0..<60).contains(minutes), parts[1].count == 2 else { return nil }
            return hours * 60 + minutes
        default:
            return nil
        }
    }

    // MARK: - Export

    /// CSV for the line, with the header — the shape capzlog and dLogbook importers expect to see.
    static func csv(for lines: [LogbookLine]) -> String {
        var rows = [LogbookLine.csvHeader.joined(separator: ",")]
        for line in lines {
            rows.append(line.csvRow.map(escapeCSV).joined(separator: ","))
        }
        return rows.joined(separator: "\n")
    }

    static func escapeCSV(_ value: String) -> String {
        let cell = neutralizingFormula(value)
        guard cell.contains(",") || cell.contains("\"") || cell.contains("\n") || cell.contains("\r") else {
            return cell
        }
        return "\"\(cell.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    /// First characters that make a spreadsheet read a cell as a formula (OWASP, CSV injection), plus
    /// the line feed. Compared as Unicode scalars: as a `Character`, "=" followed by a combining mark
    /// is not "=", and neither is "\r\n" "\r".
    private static let formulaTriggers: Set<Unicode.Scalar> = ["=", "+", "-", "@", "\t", "\r", "\n"]

    /// The cell, prefixed with `'` when a spreadsheet would read it as a formula.
    ///
    /// The PIC name comes from the plan's instructor field and the remarks from the pilot's
    /// overrides, and a plan can arrive in a GPX file from anyone: `<instructor>=HYPERLINK(…)`
    /// became a live formula in Excel, LibreOffice or Numbers when the pilot opened the exported
    /// logbook. A plain signed number ("-3", "+1.5") is left as it is, since it is data. (S9-17)
    static func neutralizingFormula(_ value: String) -> String {
        guard let first = value.unicodeScalars.first, formulaTriggers.contains(first) else { return value }
        if value.range(of: #"^[+-]?[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil {
            return value
        }
        return "'" + value
    }

    /// A human-readable block for copying into a paper logbook or an email.
    static func plainText(for line: LogbookLine) -> String {
        zip(LogbookLine.csvHeader, line.csvRow)
            .filter { !$0.1.isEmpty }
            .map { "\($0.0): \($0.1)" }
            .joined(separator: "\n")
    }
}
