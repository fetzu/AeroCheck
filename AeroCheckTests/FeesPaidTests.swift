import XCTest
@testable import AeroCheck

/// "Fees paid" (6.11.0): what a fee line keeps, the totals per currency, the invoices still to come,
/// where a flight's landings were, and what a device on an older build may do with all of it.
/// Pure: no service, no clock, no file. Every amount here is invented.
final class FeesPaidTests: XCTestCase {

    private let day = Date(timeIntervalSince1970: 1_763_000_000)

    private func costed(rate: Double = 300, hours: Double = 1, currency: String = "CHF") -> FlightCostEntry {
        var entry = FlightCostEntry()
        entry.currency = currency
        entry.hourlyRate = rate
        entry.basis = .block
        entry.billedHours = hours
        return entry
    }

    // MARK: - The fee line

    func testSettlingAFeeKeepsTheAnswerTheAmountAndTheAerodromeOnOneLine() {
        var entry = costed()
        entry.settleFee(at: "lszs", label: "Landing fee LSZS", status: .paid, amount: 62, currency: "CHF", landings: 1, at: day)

        XCTAssertEqual(entry.fees.count, 1)
        let line = try! XCTUnwrap(entry.feeLine(for: "LSZS"))
        XCTAssertEqual(line.icao, "LSZS")
        XCTAssertEqual(line.status, .paid)
        XCTAssertEqual(line.amount, 62)
        XCTAssertEqual(line.hasAmount, true)
        XCTAssertEqual(line.currency, "CHF", "written out, so a later rate in another currency can't move it")
        XCTAssertEqual(line.landings, 1)
        XCTAssertEqual(line.settledAt, day)
        XCTAssertEqual(entry.total, 362)
    }

    func testAnsweringAgainChangesTheSameLine() {
        var entry = costed()
        entry.settleFee(at: "LSZS", label: "Landing fee LSZS", status: .invoice, amount: nil, currency: nil, landings: 1, at: day)
        XCTAssertEqual(entry.feeLine(for: "LSZS")?.hasAmount, false)
        XCTAssertEqual(entry.total, 300, "an invoice with no figure yet adds nothing")

        entry.settleFee(at: "LSZS", label: "Landing fee LSZS", status: .paid, amount: 58.5, currency: nil, landings: nil, at: day.addingTimeInterval(86_400))
        XCTAssertEqual(entry.fees.count, 1, "the same line, not a second one")
        XCTAssertEqual(entry.feeLine(for: "LSZS")?.status, .paid)
        XCTAssertEqual(entry.feeLine(for: "LSZS")?.landings, 1, "the count stays when the answer changes")
        XCTAssertEqual(entry.total, 358.5, accuracy: 1e-9)
    }

    func testOnTheClubsBillAndNoFeeAddNothing() {
        var entry = costed()
        entry.settleFee(at: "LSZQ", label: "Landing fee LSZQ", status: .club, amount: 25, currency: nil, landings: 6, at: day)
        entry.settleFee(at: "LSGE", label: "Landing fee LSGE", status: FeeStatus.none, amount: nil, currency: nil, landings: 1, at: day)
        XCTAssertEqual(entry.total, 300)
        XCTAssertEqual(entry.totalsByCurrency, ["CHF": 300])
        XCTAssertTrue(entry.hasCost)
    }

    func testAFeeInAnotherCurrencyIsNeverAddedToTheFlights() {
        var entry = costed(rate: 395)
        entry.settleFee(at: "LSZS", label: "Landing fee LSZS", status: .paid, amount: 62, currency: "CHF", landings: 1, at: day)
        entry.settleFee(at: "LFSM", label: "Landing fee LFSM", status: .paid, amount: 18, currency: "EUR", landings: 2, at: day)

        XCTAssertEqual(entry.feeLine(for: "LFSM")?.currency, "EUR")
        XCTAssertEqual(entry.feesTotal, 62, "only the francs")
        XCTAssertEqual(entry.total, 457)
        XCTAssertEqual(entry.totalsByCurrency, ["CHF": 457, "EUR": 18])
        XCTAssertEqual(FlightCostCalculator.formatTotals(entry.totalsByCurrency, first: entry.currency), "CHF 457 + EUR 18")
    }

    func testTotalsAreWrittenWithTheFlightsCurrencyFirst() {
        XCTAssertEqual(FlightCostCalculator.formatTotals(["GBP": 30, "EUR": 18, "CHF": 400], first: "EUR"), "EUR 18 + CHF 400 + GBP 30")
        XCTAssertEqual(FlightCostCalculator.formatTotals([:], first: "CHF"), "CHF 0")
    }

    // MARK: - Older and later builds

    func testALineWrittenBeforeTheAnswersExistedStillDecodesAndCounts() throws {
        let old = Data(#"{"id":"3F2504E0-4F89-11D3-9A0C-0305E82C3301","label":"Landing","amount":20,"icao":"LSGY"}"#.utf8)
        let line = try JSONDecoder().decode(FeeItem.self, from: old)
        XCTAssertNil(line.status)
        XCTAssertFalse(line.carriesAnswer)
        XCTAssertTrue(line.countsInTotals)
        XCTAssertFalse(line.isInvoiceToCome)
    }

    func testAnAnswerALaterBuildAddsDoesNotBreakTheFlight() throws {
        let later = Data(#"{"id":"3F2504E0-4F89-11D3-9A0C-0305E82C3301","label":"Landing","amount":20,"status":"disputed"}"#.utf8)
        let line = try JSONDecoder().decode(FeeItem.self, from: later)
        XCTAssertNil(line.status, "a word this build doesn't know is no answer here")
        XCTAssertEqual(line.statusRaw, "disputed", "and it is kept as written")
        let again = try JSONDecoder().decode(FeeItem.self, from: JSONEncoder().encode(line))
        XCTAssertEqual(again.statusRaw, "disputed")
    }

    func testAnAnsweredLineReadsBackWhole() throws {
        var entry = costed()
        entry.settleFee(at: "LFSM", label: "Landing fee LFSM", status: .invoice, amount: 18, currency: "EUR", landings: 2, at: day)
        let again = try JSONDecoder().decode(FlightCostEntry.self, from: JSONEncoder().encode(entry))
        XCTAssertEqual(again, entry)
    }

    // MARK: - The record's version (the author, 12 Nov 2026: a 6.10 device doesn't show such a flight)

    func testOnlyAFlightThatCarriesAnAnswerGetsTheNewerStamp() {
        var flight = Flight(airplane: "dr400-140b")
        XCTAssertEqual(flight.schemaVersion, Flight.baseSchemaVersion, "a new flight is one every build since 5.0.0 reads")

        var entry = costed()
        entry.fees = [FeeItem(label: "Parking", amount: 10)]
        flight.costEntry = entry
        flight.stampForContent()
        XCTAssertEqual(flight.schemaVersion, Flight.baseSchemaVersion, "a line of the old shape needs nothing newer")

        entry.settleFee(at: "LSZS", label: "Landing fee LSZS", status: .paid, amount: 62, currency: nil, landings: 1, at: day)
        flight.costEntry = entry
        flight.stampForContent()
        XCTAssertEqual(flight.schemaVersion, 3)
        XCTAssertGreaterThan(flight.schemaVersion, Flight.baseSchemaVersion, "which a 6.10 build refuses on ingest")
        XCTAssertNotNil(flight.validatedForIngest(), "and this build reads")
    }

    func testTheStampIsNeverLowered() {
        var flight = Flight(airplane: "dr400-140b")
        var entry = costed()
        entry.settleFee(at: "LSZS", label: "Landing fee LSZS", status: .paid, amount: 62, currency: nil, landings: 1, at: day)
        flight.costEntry = entry
        flight.stampForContent()
        flight.costEntry = costed()
        flight.stampForContent()
        XCTAssertEqual(flight.schemaVersion, 3, "an older build must not get the flight back with a stale copy to strip")
    }

    func testTheStampSurvivesTheFlightsOwnRoundTrip() throws {
        var flight = Flight(airplane: "dr400-140b")
        var entry = costed()
        entry.settleFee(at: "LSZS", label: "Landing fee LSZS", status: .club, amount: nil, currency: nil, landings: 1, at: day)
        flight.costEntry = entry
        flight.stampForContent()
        let again = try JSONDecoder().decode(Flight.self, from: JSONEncoder().encode(flight))
        XCTAssertEqual(again.schemaVersion, 3)
        XCTAssertEqual(again.costEntry?.feeLine(for: "LSZS")?.status, .club)
    }

    func testACopyAnOlderBuildEditedCannotEraseTheAnswers() {
        // The iPad (6.11) holds the flight with its fee answer. The iPhone (6.10) still holds its older
        // copy, renames the flight and uploads it: stamped 2, newer date, no answer.
        var onTheIPad = Flight(airplane: "dr400-140b")
        var entry = costed()
        entry.settleFee(at: "LSZS", label: "Landing fee LSZS", status: .paid, amount: 62, currency: nil, landings: 1, at: day)
        onTheIPad.costEntry = entry
        onTheIPad.stampForContent()
        onTheIPad.modifiedAt = day

        var fromTheIPhone = onTheIPad
        fromTheIPhone.costEntry = costed()
        fromTheIPhone.schemaVersion = Flight.baseSchemaVersion
        fromTheIPhone.name = "Samedan with Anna"
        fromTheIPhone.modifiedAt = day.addingTimeInterval(3_600)

        for merged in [Flight.merge(onTheIPad, fromTheIPhone), Flight.merge(fromTheIPhone, onTheIPad)] {
            XCTAssertEqual(merged.name, "Samedan with Anna", "the rename is the newer edit and wins")
            XCTAssertEqual(merged.costEntry?.feeLine(for: "LSZS")?.status, .paid, "the answer it couldn't read stays")
            XCTAssertEqual(merged.schemaVersion, 3)
        }
    }

    func testTwoCopiesOfTheSameVersionAreTakenAtTheirWord() {
        // Removing an answer on a 6.11 device is an edit like any other: the newer copy wins, and the
        // line taken back stays gone when it meets a copy that still has it.
        var older = Flight(airplane: "dr400-140b")
        var entry = costed()
        entry.settleFee(at: "LSZS", label: "Landing fee LSZS", status: .paid, amount: 62, currency: nil, landings: 1, at: day)
        older.costEntry = entry
        older.stampForContent()
        older.modifiedAt = day

        var newer = older
        newer.costEntry?.clearFee(at: "LSZS", on: day.addingTimeInterval(60))
        newer.modifiedAt = day.addingTimeInterval(60)

        for merged in [Flight.merge(older, newer), Flight.merge(newer, older)] {
            XCTAssertNil(merged.costEntry?.feeLine(for: "LSZS"))
        }
        // A hand-added fee removed, the same.
        var withParking = older
        withParking.costEntry?.fees.append(FeeItem(label: "Parking", amount: 15, hasAmount: true))
        var removed = withParking
        removed.costEntry?.removeFee(id: withParking.costEntry!.fees.last!.id, on: day.addingTimeInterval(60))
        removed.modifiedAt = day.addingTimeInterval(60)
        XCTAssertFalse(Flight.merge(withParking, removed).costEntry!.fees.contains { $0.label == "Parking" })
    }

    /// Two 6.11 devices edit the cost of one flight before they meet: the iPhone answers the landing fee
    /// at the aerodrome, offline (stamped 3), and the iPad enters the billed hours and the rate at home
    /// later on its copy (stamped 2). Both edits stay, on every device. The copy stamped 3 used to win
    /// whole and the hours were gone. (review ST11-29)
    func testAFeeAnsweredOnOneDeviceAndHoursEnteredOnTheOtherBothStay() {
        var base = Flight(airplane: "dr400-140b")
        base.costEntry = costed()
        base.modifiedAt = day

        var onTheIPhone = base
        onTheIPhone.costEntry?.settleFee(at: "LSZS", label: "Landing fee LSZS", status: .paid, amount: 62,
                                         currency: nil, landings: 1, at: day.addingTimeInterval(600))
        onTheIPhone.stampForContent()
        onTheIPhone.modifiedAt = day.addingTimeInterval(600)
        XCTAssertEqual(onTheIPhone.schemaVersion, 3)

        var onTheIPad = base
        onTheIPad.costEntry?.hourlyRate = 245
        onTheIPad.costEntry?.billedHours = 1.4
        onTheIPad.costEntry?.note = "Club rate"
        onTheIPad.modifiedAt = day.addingTimeInterval(1_800)

        for merged in [Flight.merge(onTheIPhone, onTheIPad), Flight.merge(onTheIPad, onTheIPhone)] {
            XCTAssertEqual(merged.costEntry?.hourlyRate, 245, "the later rate")
            XCTAssertEqual(merged.costEntry?.billedHours, 1.4, "the later hours")
            XCTAssertEqual(merged.costEntry?.note, "Club rate")
            XCTAssertEqual(merged.costEntry?.feeLine(for: "LSZS")?.status, .paid, "and the fee answered offline")
            XCTAssertEqual(merged.costEntry?.feeLine(for: "LSZS")?.amount, 62)
            XCTAssertEqual(merged.schemaVersion, 3)
        }
    }

    /// A fee answered for one aerodrome on each device: both answers stay, and for the same aerodrome
    /// the later one. Between two copies stamped 3 the later one used to take the whole entry.
    func testAnswersGivenOnTwoDevicesAreMergedLineByLine() {
        var base = Flight(airplane: "dr400-140b")
        base.costEntry = costed()
        base.stampForContent()
        base.modifiedAt = day

        var a = base
        a.costEntry?.settleFee(at: "LSZS", label: "Landing fee LSZS", status: .paid, amount: 62, currency: nil,
                               landings: 1, at: day.addingTimeInterval(100))
        a.costEntry?.settleFee(at: "LSGC", label: "Landing fee LSGC", status: .invoice, amount: nil, currency: nil,
                               landings: 2, at: day.addingTimeInterval(100))
        a.stampForContent()
        a.modifiedAt = day.addingTimeInterval(100)

        var b = base
        b.costEntry?.settleFee(at: "LFSM", label: "Landing fee LFSM", status: .paid, amount: 18, currency: "EUR",
                               landings: 1, at: day.addingTimeInterval(200))
        b.costEntry?.settleFee(at: "LSGC", label: "Landing fee LSGC", status: .paid, amount: 40, currency: nil,
                               landings: 2, at: day.addingTimeInterval(50))
        b.stampForContent()
        b.modifiedAt = day.addingTimeInterval(200)

        for merged in [Flight.merge(a, b), Flight.merge(b, a)] {
            let entry = merged.costEntry
            XCTAssertEqual(entry?.feeLine(for: "LSZS")?.amount, 62)
            XCTAssertEqual(entry?.feeLine(for: "LFSM")?.currency, "EUR")
            XCTAssertEqual(entry?.feeLine(for: "LSGC")?.status, .invoice, "the later answer for the same aerodrome")
            XCTAssertEqual(entry?.fees.count, 3, "one line per aerodrome")
        }
    }

    // MARK: - The ledger

    func testTheLedgerListsEveryCurrencyAndTheInvoicesStillToCome() {
        func flown(_ offset: TimeInterval, _ build: (inout FlightCostEntry) -> Void) -> Flight {
            var flight = Flight(airplane: "dr400-140b")
            flight.startTime = day.addingTimeInterval(offset)
            var entry = costed()
            build(&entry)
            flight.costEntry = entry
            return flight
        }
        let later = flown(86_400) { $0.settleFee(at: "LFSM", label: "Landing fee LFSM", status: .invoice, amount: 18, currency: "EUR", landings: 1, at: self.day) }
        let earlier = flown(0) { $0.settleFee(at: "LSZS", label: "Landing fee LSZS", status: .invoice, amount: nil, currency: nil, landings: 1, at: self.day) }
        let paid = flown(172_800) { $0.settleFee(at: "LSGE", label: "Landing fee LSGE", status: .paid, amount: 30, currency: nil, landings: 1, at: self.day) }

        let summary = CostLedger.summarize(flights: [later, paid, earlier])

        XCTAssertEqual(summary.totalsByCurrency, ["CHF": 930, "EUR": 18])
        XCTAssertEqual(summary.fees, 30, accuracy: 1e-9, "the franc fees only, as the franc total")
        XCTAssertEqual(summary.invoicesToCome.map(\.icao), ["LSZS", "LFSM"], "oldest first")
        XCTAssertNil(summary.invoicesToCome.first?.amount, "no figure yet")
        XCTAssertEqual(summary.invoicesToCome.last?.amount, 18)
        XCTAssertEqual(summary.invoicesToCome.last?.currency, "EUR")
    }

    // MARK: - The review of 14 Nov 2026

    /// UX11-22: a fee in the flight's currency kept it as "the flight's", and a rate set later in
    /// another currency moved it (CHF 25 read EUR 25). Each fee keeps its own currency (f6).
    func testAFeeKeepsItsCurrencyWhenARateInAnotherIsSetLater() {
        var entry = FlightCostEntry()
        entry.settleFee(at: "LSZS", label: "Landing fee LSZS", status: .paid, amount: 25, currency: "CHF", landings: 1, at: day)
        XCTAssertEqual(entry.feeLine(for: "LSZS")?.currency, "CHF")
        entry.settleFee(at: "LSGE", label: "Landing fee LSGE", status: .paid, amount: 30, currency: nil, landings: 1, at: day)
        XCTAssertEqual(entry.feeLine(for: "LSGE")?.currency, "CHF", "no currency given: the flight's, written out")

        // A line an older build wrote, in the flight's currency by omission, then a rate in euros.
        var older = FlightCostEntry()
        older.fees = [FeeItem(label: "Parking", amount: 12)]
        var rerated = costed(rate: 200, currency: "EUR")
        rerated.fees = older.feesInTheirOwnCurrency
        XCTAssertEqual(rerated.totalsByCurrency, ["EUR": 200, "CHF": 12])
    }

    /// UX11-22: a fee added by hand takes the same four answers, in its own currency.
    func testAFeeAddedByHandTakesTheFourAnswers() {
        var entry = costed()
        let parking = FeeItem(label: "Parking", amount: 15, currency: "EUR", hasAmount: true)
        entry.fees.append(parking)
        entry.settleLine(parking.id, status: .club, amount: nil, currency: "EUR", at: day)
        XCTAssertEqual(entry.fees.first?.status, .club)
        XCTAssertEqual(entry.totalsByCurrency, ["CHF": 300], "on the club's bill, it adds nothing")
        entry.settleLine(parking.id, status: .paid, amount: 15, currency: "EUR", at: day)
        XCTAssertEqual(entry.totalsByCurrency, ["CHF": 300, "EUR": 15])
        entry.settleLine(parking.id, status: nil, amount: 15, currency: "EUR", at: day)
        XCTAssertEqual(entry.fees.count, 1, "taking the answer back keeps the line")
        XCTAssertNil(entry.fees.first?.status)
    }

    /// UX11-22, seen on a simulator: a line answered "On the club's bill" keeps no amount; answered Paid
    /// again with the box empty, it read "EUR 0". Its entered amount is none.
    func testALineWithoutAnAmountStaysWithoutOne() {
        var entry = costed()
        let parking = FeeItem(label: "Parking", amount: 15, currency: "EUR", hasAmount: true)
        entry.fees.append(parking)
        XCTAssertEqual(entry.fees.first?.enteredAmount, 15)
        entry.settleLine(parking.id, status: .club, amount: nil, currency: "EUR", at: day)
        XCTAssertNil(entry.fees.first?.enteredAmount)
        entry.settleLine(parking.id, status: .paid, amount: entry.fees.first?.enteredAmount, currency: "EUR", at: day)
        XCTAssertEqual(entry.fees.first?.hasAmount, false, "Paid with no amount typed: no figure, not EUR 0")
        XCTAssertEqual(entry.totalsByCurrency, ["CHF": 300])
    }

    /// UX11-23: a fee answered before the aircraft's rate was set wrote an entry without a rate; the
    /// ledger then took that entry, never the rate, and counted the flight as costed at zero.
    func testAFlightAnsweredBeforeItsRateWasSetIsCostedFromTheRate() {
        func answered(_ status: FeeStatus, amount: Double?) -> Flight {
            var flight = Flight(airplane: "dr400-140b", aircraftRegistration: "HB-TST")
            flight.startTime = day
            flight.engineHourStart = 100
            flight.engineHourEnd = 101.5
            var entry = FlightCostEntry()
            entry.settleFee(at: "LSGE", label: "Landing fee LSGE", status: status, amount: amount, currency: "CHF", landings: 1, at: day)
            flight.costEntry = entry
            return flight
        }
        let rates = ["HB-TST": AircraftRateProfile(hourlyRate: 200, currency: "CHF", basis: .engineHours)]
        let noFee = answered(FeeStatus.none, amount: nil)
        let summary = CostLedger.summarize(flights: [noFee], rates: rates)
        XCTAssertEqual(summary.aircraftCost, 300, accuracy: 1e-9, "the rate, 1.5 h")
        XCTAssertEqual(summary.flightsWithCost, 1)
        XCTAssertEqual(summary.flightsMissingCost, 0)

        // Without a rate, "No fee" carries no money: the flight is one without cost.
        let bare = CostLedger.summarize(flights: [noFee])
        XCTAssertEqual(bare.flightsWithCost, 0)
        XCTAssertEqual(bare.flightsMissingCost, 1)
        // A fee with money is a cost, rate or not.
        XCTAssertEqual(CostLedger.summarize(flights: [answered(.paid, amount: 40)]).flightsWithCost, 1)
    }

    /// ST11-04: a fee or a rate of nineteen digits trapped the flight's numbers and the Flight Log at
    /// every opening. A flight file, a record or the local load bounds them.
    func testAnImplausibleFeeOrRateIsBoundedOnArrival() {
        var flight = Flight(airplane: "dr400-140b")
        var entry = costed(rate: 1e19, hours: 1)
        entry.fees = [FeeItem(label: "Landing fee", amount: 1e300, icao: "LSGE")]
        flight.costEntry = entry
        let bounded = flight.withPlausibleValues()
        XCTAssertNil(bounded.costEntry?.hourlyRate)
        XCTAssertEqual(bounded.costEntry?.fees.first?.amount, 0)
        XCTAssertEqual(bounded.costEntry?.fees.first?.hasAmount, false)
        XCTAssertEqual(bounded.costEntry?.fees.first?.label, "Landing fee", "the line itself stays")
    }

    /// ST11-04: a figure that still reaches the screen is written without a trap.
    func testAnAmountOfAnySizeIsWrittenWithoutATrap() {
        XCTAssertEqual(FlightCostCalculator.formatAmount(1e300, currency: "CHF"), "CHF 0")
        XCTAssertEqual(FlightCostCalculator.formatAmount(.infinity, currency: "CHF"), "CHF 0")
        XCTAssertEqual(FlightCostCalculator.formatAmount(62.4, currency: "CHF"), "CHF 62")
        var entry = costed()
        entry.settleFee(at: "LSGE", label: "Landing fee LSGE", status: .paid, amount: 1e19, currency: nil, landings: 1, at: day)
        XCTAssertEqual(entry.feeLine(for: "LSGE")?.hasAmount, false, "refused when typed")
    }

    // MARK: - The Costs CSV

    func testTheCostsFileHasOneRowPerFlightAndPerFee() {
        var flight = Flight(airplane: "dr400-140b", aircraftRegistration: "HB-KFD")
        flight.startTime = day
        var entry = costed(rate: 395)
        entry.settleFee(at: "LSZS", label: "Landing fee LSZS", status: .paid, amount: 62, currency: nil, landings: 1, at: day)
        entry.settleFee(at: "LFSM", label: "Landing fee LFSM", status: .invoice, amount: nil, currency: "EUR", landings: 2, at: day)
        flight.costEntry = entry
        let uncosted = Flight(airplane: "dr400-140b")

        let words = CostsCSV.Words(header: ["Date", "Flight", "Aircraft", "Item", "Aerodrome", "Landings", "Settled", "Amount", "Currency"],
                                   aircraft: "Aircraft", status: { $0?.rawValue ?? "" })
        let rows = CostsCSV.csv(flights: [uncosted, flight], rates: [:], words: words).components(separatedBy: "\n")

        XCTAssertEqual(rows.count, 4, "the header, the aircraft and two fees; a flight with no cost has no row")
        XCTAssertEqual(rows[0], "Date,Flight,Aircraft,Item,Aerodrome,Landings,Settled,Amount,Currency")
        XCTAssertTrue(rows[1].hasSuffix(",HB-KFD,Aircraft,,,,395.00,CHF"), rows[1])
        XCTAssertTrue(rows[2].hasSuffix(",HB-KFD,Landing fee LSZS,LSZS,1,paid,62.00,CHF"), rows[2])
        XCTAssertTrue(rows[3].hasSuffix(",HB-KFD,Landing fee LFSM,LFSM,2,invoice,,"), "no figure yet: no amount and no currency")
    }

    // MARK: - Where the landings were

    /// A track point every 10 s along a list of (seconds, latitude) legs; the fake lookup names the
    /// aerodrome by latitude band: 47.4 home, 47.0 the other field.
    private func track(_ points: [(TimeInterval, Double)]) -> [GPSPoint] {
        points.map { GPSPoint(latitude: $0.1, longitude: 7.0, altitude: 500, timestamp: day.addingTimeInterval($0.0)) }
    }

    private func aerodrome(_ latitude: Double, _ longitude: Double) -> String? {
        if abs(latitude - 47.4) < 0.01 { return "LSZQ" }
        if abs(latitude - 47.0) < 0.01 { return "LSGN" }
        return nil
    }

    func testATouchAndGoElsewhereAndBackGetsItsLineAndTheHomeFieldDoesNot() {
        var flight = Flight(airplane: "dr400-140b", departureAirportIdent: "LSZQ", arrivalAirportIdent: "LSZQ")
        flight.gpsTrack = track([(0, 47.4), (900, 47.2), (1_800, 47.0), (1_900, 47.0), (2_700, 47.2), (3_600, 47.4)])
        flight.touchAndGoTimes = [day.addingTimeInterval(1_800), day.addingTimeInterval(1_905)]
        flight.fullStopTimes = [day.addingTimeInterval(3_600)]

        XCTAssertEqual(LandingFeeLines.visits(for: flight, nearestAerodrome: aerodrome),
                       [LandingFeeLines.Visit(icao: "LSGN", landings: 2)])
    }

    func testALandingLoggedTwiceCountsOnceAndOneNowhereNearATrackPointIsNotPlaced() {
        var flight = Flight(airplane: "dr400-140b", departureAirportIdent: "LSZQ", arrivalAirportIdent: "LSGN")
        flight.gpsTrack = track([(0, 47.4), (1_800, 47.0)])
        flight.touchAndGoTimes = [day.addingTimeInterval(1_795), day.addingTimeInterval(1_810)]
        flight.fullStopTimes = [day.addingTimeInterval(4_000)] // no track point within two minutes

        XCTAssertEqual(LandingFeeLines.visits(for: flight, nearestAerodrome: aerodrome),
                       [LandingFeeLines.Visit(icao: "LSGN", landings: 1)])
    }

    func testAFlightWithoutATrackKeepsItsArrivalField() {
        let away = Flight(airplane: "dr400-140b", departureAirportIdent: "LSZQ", arrivalAirportIdent: "LSGN")
        XCTAssertEqual(LandingFeeLines.visits(for: away, nearestAerodrome: aerodrome),
                       [LandingFeeLines.Visit(icao: "LSGN", landings: 1)])
        let local = Flight(airplane: "dr400-140b", departureAirportIdent: "LSZQ", arrivalAirportIdent: "LSZQ")
        XCTAssertTrue(LandingFeeLines.visits(for: local, nearestAerodrome: aerodrome).isEmpty)
    }

    func testTheStartCurrencyComesFromTheAerodromesCountry() {
        XCTAssertEqual(LandingFeeLines.currency(forCountry: "CH"), "CHF")
        XCTAssertEqual(LandingFeeLines.currency(forCountry: "fr"), "EUR")
        XCTAssertEqual(LandingFeeLines.currency(forCountry: "GB"), "GBP")
        XCTAssertNil(LandingFeeLines.currency(forCountry: "ZZ"), "no guess")
        XCTAssertNil(LandingFeeLines.currency(forCountry: nil))
    }
}
