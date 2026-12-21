import Foundation

// MARK: - Flight cost (v5.0.0)
//
// What a flight cost the pilot: the aircraft's hourly rate applied to the hours the club actually
// bills, plus whatever was paid on the ground.
//
// Rates are entered by the pilot, never fetched. Club rates are not published as data anywhere, they
// differ per member category, and the app has no business guessing them. The same goes for landing
// fees: the server publishes WHERE an aerodrome states its tariff (`/api/v3/airfields/tariffs`) and
// the pilot records what they actually paid, because the only automatable fee dataset is
// licence-forbidden and was wrong in seven of eight spot checks.

/// Which measured time the club bills on. Every one of these is already recorded per flight, so the
/// pilot picks the basis once per aircraft and the arithmetic follows.
enum BillingBasis: String, Codable, CaseIterable, Sendable {
    /// Block off to block on. The most common club basis, and what a Swiss tariff usually means.
    case block
    /// Take-off to landing.
    case flight
    /// Hobbs / tachometer difference, when the pilot logged the counter.
    case engineHours

    var label: String {
        switch self {
        case .block:       return L10n.Cost.basisBlock
        case .flight:      return L10n.Cost.basisFlight
        case .engineHours: return L10n.Cost.basisEngineHours
        }
    }
}

/// The pilot's rate for one aircraft, entered once and reused. Keyed by registration where there is
/// one — two tails of the same type routinely bill differently.
struct AircraftRateProfile: Codable, Equatable, Sendable {
    var hourlyRate: Double
    var currency: String
    var basis: BillingBasis

    init(hourlyRate: Double, currency: String = "CHF", basis: BillingBasis = .block) {
        self.hourlyRate = hourlyRate
        self.currency = currency
        self.basis = basis
    }
}

/// How a fee was settled. (6.11.0, the author's f2)
enum FeeStatus: String, CaseIterable, Sendable {
    /// Paid, at the desk or later.
    case paid
    /// The invoice hasn't come yet. The close-out counts it as dealt with; the ledger lists it as
    /// open until it is marked paid. (f3)
    case invoice
    /// It goes on the club's bill.
    case club
    /// Nothing to pay.
    case none
}

/// One thing paid on the ground, or still to pay.
///
/// A landing fee's line carries its aerodrome, how it was settled and, when the pilot knows it, the
/// amount. No amount ever comes from the app or the server: every figure is the pilot's.
struct FeeItem: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var label: String
    /// 0 when no amount was entered: see `hasAmount`.
    var amount: Double
    /// Aerodrome it belongs to, when it is a landing or parking fee.
    var icao: String?

    // 6.11.0. All optional: a line written by an older build has none of them. A flight that
    // carries any of them is stamped with record version 3 (`Flight.stampForContent`).

    /// How it was settled, as text, so a word a later build adds still decodes here.
    var statusRaw: String?
    /// The fee's own currency, when it isn't the flight's. Never converted. (f6)
    var currency: String?
    /// The landings the app counted at that aerodrome on this flight. (f4)
    var landings: Int?
    /// False when the pilot gave an answer without an amount ("Invoice to come" before it comes).
    /// Nil on a line written before 6.11.0, which always had an amount.
    var hasAmount: Bool?
    /// When the answer was given.
    var settledAt: Date?

    private enum CodingKeys: String, CodingKey {
        case id, label, amount, icao, currency, landings, hasAmount, settledAt
        case statusRaw = "status"
    }

    /// What one line is across copies of a flight: an aerodrome's fee by its code (each device makes
    /// its own line when it answers), a hand-added one by its id.
    var mergeKey: String {
        if let icao, !icao.isEmpty { return "icao:" + icao.uppercased() }
        return "id:" + id.uuidString
    }

    var status: FeeStatus? {
        get { statusRaw.flatMap(FeeStatus.init(rawValue:)) }
        set { statusRaw = newValue?.rawValue }
    }

    /// Whether the line has anything an older build would drop.
    var carriesAnswer: Bool {
        statusRaw != nil || currency != nil || landings != nil || hasAmount != nil || settledAt != nil
    }

    /// Whether its amount is money spent or owed: a line with an amount, paid or to be invoiced, or
    /// a line of an older build. A fee on the club's bill or waived adds nothing here.
    var countsInTotals: Bool {
        guard hasAmount ?? true, amount.isFinite, amount > 0 else { return false }
        switch status {
        case nil, .paid, .invoice: return true
        case .club, .some(.none): return false
        }
    }

    var isInvoiceToCome: Bool { status == .invoice }

    /// The amount the pilot entered, nil when none was: a line kept without one stores 0. (UX11-22, seen
    /// on a simulator: Paid on a hand-added line without an amount read "EUR 0".)
    var enteredAmount: Double? { (hasAmount ?? true) ? amount : nil }
}

/// What a flight cost, stored on the flight itself.
///
/// The rate and basis are SNAPSHOT here rather than looked up at display time: a club raising its
/// rate in January must not silently rewrite what last year's flights cost, which is exactly what a
/// live lookup would do to a yearly total.
struct FlightCostEntry: Codable, Equatable, Sendable {
    var currency: String = "CHF"
    var hourlyRate: Double?
    var basis: BillingBasis?
    /// Hours actually billed, snapshot at entry so a later reconciliation cannot move a settled cost.
    var billedHours: Double?
    var fees: [FeeItem] = []
    var note: String?
    /// The fee lines taken back on this flight, by `FeeItem.mergeKey`, with when: so a copy that still
    /// has one doesn't bring it back when the two meet. Nil before 6.11.2. (review ST11-29)
    var removedFees: [String: Date]?

    var aircraftCost: Double {
        guard let rate = hourlyRate, let hours = billedHours, rate > 0, hours > 0 else { return 0 }
        return rate * hours
    }

    /// The currency a fee is in: its own, else the flight's.
    func currency(of fee: FeeItem) -> String { fee.currency ?? currency }

    /// The fees in the flight's own currency. A fee in another currency is never added to it
    /// (`totalsByCurrency` has every currency side by side). (6.11.0, f6)
    var feesTotal: Double {
        fees.filter { $0.countsInTotals && currency(of: $0) == currency }.reduce(0) { $0 + $1.amount }
    }

    var total: Double { aircraftCost + feesTotal }

    /// What the flight cost, per currency: the aircraft in the flight's currency, each fee in its
    /// own. Never converted.
    var totalsByCurrency: [String: Double] {
        var totals: [String: Double] = [:]
        if aircraftCost > 0 { totals[currency, default: 0] += aircraftCost }
        for fee in fees where fee.countsInTotals {
            totals[currency(of: fee), default: 0] += fee.amount
        }
        return totals
    }

    /// Whether any fee carries what an older build would drop, a fee taken back included.
    var carriesFeeAnswers: Bool { fees.contains { $0.carriesAnswer } || !(removedFees ?? [:]).isEmpty }

    /// The landing fee's line of an aerodrome, when the flight has one.
    func feeLine(for icao: String) -> FeeItem? {
        fees.first { $0.icao?.uppercased() == icao.uppercased() }
    }

    /// Takes back the answer for an aerodrome: its line goes, as if the fee had never been answered.
    mutating func clearFee(at icao: String, on date: Date = Date()) {
        for line in fees where line.icao?.uppercased() == icao.uppercased() { noteRemoved(line, on: date) }
        fees.removeAll { $0.icao?.uppercased() == icao.uppercased() }
    }

    /// Removes a hand-added fee.
    mutating func removeFee(id: UUID, on date: Date = Date()) {
        for line in fees where line.id == id { noteRemoved(line, on: date) }
        fees.removeAll { $0.id == id }
    }

    private mutating func noteRemoved(_ line: FeeItem, on date: Date) {
        var removed = removedFees ?? [:]
        removed[line.mergeKey] = date
        removedFees = removed
    }

    /// Nothing to keep: no cost, no fee, no note, and no fee taken back that a merge must remember.
    var keepsNothing: Bool { isEmpty && (removedFees ?? [:]).isEmpty }

    /// Records how the fee at an aerodrome was settled, on its line (made if there is none). A nil
    /// amount keeps the answer without a figure.
    mutating func settleFee(at icao: String, label: String, status: FeeStatus, amount: Double?,
                            currency feeCurrency: String?, landings: Int?, at date: Date) {
        var line = feeLine(for: icao) ?? FeeItem(label: label, amount: 0, icao: icao.uppercased())
        line.status = status
        let entered = amount.flatMap { PlausibleRange.isPlausible($0, in: PlausibleRange.moneyAmount) ? $0 : nil }
        line.amount = entered ?? 0
        line.hasAmount = entered != nil
        // Always written, never "the flight's": a rate set later in another currency re-snapshots the
        // entry, and a fee kept as "the flight's" moved with it (CHF 25 read EUR 25). (UX11-22, f6)
        line.currency = feeCurrency ?? currency
        if let landings { line.landings = landings }
        line.settledAt = date
        if let index = fees.firstIndex(where: { $0.id == line.id }) { fees[index] = line } else { fees.append(line) }
        removedFees?.removeValue(forKey: line.mergeKey)
        if removedFees?.isEmpty == true { removedFees = nil }
    }

    /// Two copies of one flight's cost, merged when they meet (iCloud). The rate, the basis, the
    /// billed hours, the note and the currency follow the later edit; the fee lines are merged one by
    /// one, an aerodrome's by its code, a hand-added one by its id. A line on both sides keeps the
    /// later answer, or, when only one side's build could record answers, that side's. A line on one
    /// side only is kept: a fee answered offline on the iPhone and the hours entered on the iPad later
    /// both stay. Taken whole from one side, the copy stamped 3 dropped the other's later hours and
    /// rate, and of two answers given on two devices only one was kept. (review ST11-29)
    ///
    /// A line taken back on one device (`clearFee`) while the other still has it comes back: an answer
    /// lost is worse than an answer to take back again.
    static func merged(newer: FlightCostEntry?, older: FlightCostEntry?,
                       answersFrom side: AnswerSide) -> FlightCostEntry? {
        guard let newer else { return older }
        guard let older else { return newer }
        var result = newer
        var olderByKey: [String: FeeItem] = [:]
        for line in older.fees where olderByKey[line.mergeKey] == nil { olderByKey[line.mergeKey] = line }
        var fees: [FeeItem] = []
        var seen: Set<String> = []
        for line in newer.fees where seen.insert(line.mergeKey).inserted {
            if let other = olderByKey[line.mergeKey] {
                fees.append(Self.answer(newer: line, older: other, side: side))
            } else {
                fees.append(line)
            }
        }
        for line in older.fees where seen.insert(line.mergeKey).inserted { fees.append(line) }
        // A line taken back on either side stays gone, unless it was answered again after.
        let removed = (newer.removedFees ?? [:]).merging(older.removedFees ?? [:], uniquingKeysWith: max)
        result.fees = fees.filter { line in
            guard let at = removed[line.mergeKey] else { return true }
            return (line.settledAt ?? .distantPast) > at
        }
        result.removedFees = removed.isEmpty ? nil : removed
        return result
    }

    /// Whose fee answers win when a line is on both sides.
    enum AnswerSide {
        /// Both copies were written by builds that record answers: the later answer.
        case later
        /// Only one copy's build records answers: that copy's line, whatever the dates.
        case newer, older
    }

    private static func answer(newer: FeeItem, older: FeeItem, side: AnswerSide) -> FeeItem {
        switch side {
        case .newer: return newer
        case .older: return older
        case .later:
            switch (newer.settledAt, older.settledAt) {
            case let (n?, o?): return o > n ? older : newer
            case (nil, _?): return older
            default: return newer
            }
        }
    }

    /// The fees, each with its currency written out: what a fee kept as "the flight's" is in, before
    /// the entry's currency changes. (UX11-22)
    var feesInTheirOwnCurrency: [FeeItem] {
        fees.map { fee in
            var pinned = fee
            pinned.currency = fee.currency ?? currency
            return pinned
        }
    }

    /// This entry with the aircraft's cost from `derived` (an entry made from the aircraft's rate),
    /// its fees kept, each in its own currency. For an entry stored without a rate: a fee answered
    /// before the rate was set. (UX11-23)
    func takingAircraftCost(from derived: FlightCostEntry) -> FlightCostEntry {
        var entry = self
        entry.fees = feesInTheirOwnCurrency
        entry.currency = derived.currency
        entry.hourlyRate = derived.hourlyRate
        entry.basis = derived.basis
        entry.billedHours = derived.billedHours
        return entry
    }

    /// Every figure within reach of a real flight: a cost entry from a flight file or a record is as
    /// untrusted as its track, and a figure of nineteen digits trapped the Flight Log. (ST11-04)
    func withPlausibleValues() -> FlightCostEntry {
        var bounded = self
        func inRange(_ value: Double?, _ range: ClosedRange<Double>) -> Double? {
            value.flatMap { PlausibleRange.isPlausible($0, in: range) ? $0 : nil }
        }
        bounded.hourlyRate = inRange(hourlyRate, PlausibleRange.moneyAmount)
        bounded.billedHours = inRange(billedHours, PlausibleRange.billedHours)
        bounded.fees = fees.map { fee in
            var line = fee
            if !PlausibleRange.isPlausible(fee.amount, in: PlausibleRange.moneyAmount) {
                line.amount = 0
                line.hasAmount = false
            }
            return line
        }
        return bounded
    }

    /// Records how a fee line added by hand (parking, a hangar night, the home field) was settled: the
    /// same four answers as an aerodrome's, in its own currency. Nil takes the answer back and keeps
    /// the line. (UX11-22, the plan's "Add a fee")
    mutating func settleLine(_ id: UUID, status: FeeStatus?, amount: Double?, currency feeCurrency: String, at date: Date) {
        guard let index = fees.firstIndex(where: { $0.id == id }) else { return }
        var line = fees[index]
        line.status = status
        let entered = amount.flatMap { PlausibleRange.isPlausible($0, in: PlausibleRange.moneyAmount) ? $0 : nil }
        line.amount = entered ?? 0
        line.hasAmount = entered != nil
        line.currency = feeCurrency
        line.settledAt = status == nil ? nil : date
        fees[index] = line
    }

    /// Whether this entry contributes nothing at all.
    ///
    /// `hasCost` rather than `hourlyRate != nil`: `aircraftCost` also needs `billedHours`, which is
    /// nil whenever the basis was never recorded (a club billing on engine hours, and a pilot who
    /// never logs the counter). An entry with a rate and no hours passed `!isEmpty`, counted as a
    /// flight WITH a cost, and contributed 0 — so the dashboard read "LEDGER CHF 0" over twenty
    /// priced flights with no "N without cost" caveat, because the very guard that would have
    /// raised one was satisfied. (review F-cost-4)
    ///
    /// A fee line without money ("No fee", "On the club's bill") is still a record: the entry isn't
    /// empty, though it has no cost.
    var isEmpty: Bool { aircraftCost <= 0 && fees.isEmpty && (note?.isEmpty ?? true) }

    /// True when this entry actually produces money: the aircraft, or a fee that counts in a total.
    /// Any fee answer counted, so a flight answered "No fee" before a rate was set read as costed,
    /// and left the "N without cost" count. (review UX11-23)
    var hasCost: Bool { aircraftCost > 0 || fees.contains { $0.countsInTotals } }
}

// MARK: - Calculator

enum FlightCostCalculator {

    /// Hours the given basis bills for this flight. Returns nil when the flight never recorded that
    /// basis — a club billing on engine hours cannot be costed from a flight where the pilot skipped
    /// the counter, and inventing a number there would quietly misstate a year's spending.
    static func billableHours(for flight: Flight, basis: BillingBasis) -> Double? {
        switch basis {
        // The logged minutes, not the exact seconds: the bill and the logbook line are read side by
        // side, and 0:31 in one must not be 0:30 in the other. (v5.2)
        case .block:
            return hours(fromMinutes: flight.blockMinutes)
        case .flight:
            return hours(fromMinutes: flight.flightMinutes)
        case .engineHours:
            guard let engineHours = flight.engineHoursFlown, engineHours > 0 else { return nil }
            return engineHours
        }
    }

    private static func hours(fromMinutes minutes: Int?) -> Double? {
        guard let minutes, minutes > 0 else { return nil }
        return Double(minutes) / 60.0
    }

    /// Build a cost entry for a flight from the aircraft's rate profile, leaving fees to the pilot.
    static func makeEntry(for flight: Flight, profile: AircraftRateProfile?) -> FlightCostEntry {
        guard let profile else { return FlightCostEntry() }
        var entry = FlightCostEntry()
        entry.currency = profile.currency
        entry.hourlyRate = profile.hourlyRate
        entry.basis = profile.basis
        entry.billedHours = billableHours(for: flight, basis: profile.basis)
        return entry
    }

    /// Key a rate profile is stored under: the registration when known, else the aircraft type.
    /// Two tails of the same type routinely bill differently, so the registration wins.
    static func profileKey(for flight: Flight) -> String? {
        if let registration = flight.aircraftRegistration, !registration.isEmpty { return registration }
        if let type = flight.aircraftType, !type.isEmpty { return type }
        return nil
    }

    /// The entry a flight is shown and totalled with: its own, which takes the aircraft's rate when it
    /// was stored without one (a fee answered before the rate was set); else one from the rate. The
    /// Flight cost card, the fee answers and the ledger all read this one, so they agree. (UX11-23)
    static func entry(for flight: Flight, profile: AircraftRateProfile?) -> FlightCostEntry? {
        if let stored = flight.costEntry {
            guard stored.hourlyRate == nil, let profile else { return stored }
            return stored.takingAircraftCost(from: makeEntry(for: flight, profile: profile))
        }
        return profile.map { makeEntry(for: flight, profile: $0) }
    }

    /// Rounded to whole currency units for display. Club invoices are in francs, not centimes, and a
    /// figure like "CHF 464.83" implies a precision an estimate does not have. Never a trap, whatever
    /// a stored or synced figure holds (ST11-04).
    static func formatAmount(_ amount: Double, currency: String) -> String {
        "\(currency) \(amount.safeRoundedInt(or: 0))"
    }

    /// Totals in several currencies, side by side and never added: "CHF 395 + EUR 18", the flight's
    /// own currency first, the others in alphabetical order. (6.11.0, f6)
    static func formatTotals(_ totals: [String: Double], first: String) -> String {
        let order = totals.keys.sorted { a, b in
            if (a == first) != (b == first) { return a == first }
            return a < b
        }
        guard !order.isEmpty else { return formatAmount(0, currency: first) }
        return order.map { formatAmount(totals[$0] ?? 0, currency: $0) }.joined(separator: " + ")
    }
}

// MARK: - Ledger

/// A period's spend, for the Flight Log dashboard.
struct CostLedgerSummary: Equatable, Sendable {
    var currency: String
    var aircraftCost: Double
    var fees: Double
    var flightsWithCost: Int
    var flightsMissingCost: Int
    /// Every currency of the period, side by side: the aircraft and the fees of each. (6.11.0)
    var totalsByCurrency: [String: Double] = [:]
    /// The fees whose invoice hasn't come yet, oldest first. (6.11.0, f3)
    var invoicesToCome: [CostLedger.OpenInvoice] = []

    var total: Double { aircraftCost + fees }
}

enum CostLedger {

    /// A fee the pilot is still waiting to be invoiced for.
    struct OpenInvoice: Equatable, Sendable {
        var flightId: UUID
        var date: Date?
        var icao: String?
        var label: String
        /// Nil when no amount is known yet.
        var amount: Double?
        var currency: String
    }

    /// Total what is recorded, and say how many flights have nothing recorded.
    ///
    /// The second number is the honest half: a yearly total built from three of forty flights is
    /// not a yearly total, and a dashboard that shows only the sum invites reading it as one.
    /// Mixed currencies are reported under the most common one rather than silently added — this is
    /// a personal ledger, not an accounting package, but adding francs to euros is still wrong.
    /// `rates` lets a flight with no stored `costEntry` still be costed from its aircraft's rate
    /// profile — which is exactly what the per-flight screen already does. Without it the two
    /// disagreed: every flight showed a full cost on its own numbers sheet while the ledger counted
    /// it as having none, so the dashboard read "CHF 420" beside "11 flights without cost" for
    /// twelve identically-priced flights. `costEntry` is only ever written for the flight the pilot
    /// happened to open, so it can never be the whole picture on its own. (review F-cost-3)
    static func summarize(flights: [Flight],
                          rates: [String: AircraftRateProfile] = [:],
                          fallbackCurrency: String = "CHF") -> CostLedgerSummary {
        var totalsByCurrency: [String: Double] = [:]
        var invoices: [OpenInvoice] = []
        let entries = flights.compactMap { flight -> FlightCostEntry? in
            // A stored entry wins even when empty — the pilot may have deliberately cleared it.
            if let stored = flight.costEntry, stored.isEmpty { return nil }
            let profile = FlightCostCalculator.profileKey(for: flight).flatMap { rates[$0] }
            guard let entry = FlightCostCalculator.entry(for: flight, profile: profile), !entry.isEmpty else { return nil }
            for (currency, amount) in entry.totalsByCurrency { totalsByCurrency[currency, default: 0] += amount }
            for fee in entry.fees where fee.isInvoiceToCome {
                invoices.append(OpenInvoice(flightId: flight.id, date: flight.startTime, icao: fee.icao,
                                            label: fee.label,
                                            amount: (fee.hasAmount ?? true) ? fee.amount : nil,
                                            currency: entry.currency(of: fee)))
            }
            // A flight with nothing but fee answers that carry no money ("No fee") has no cost: it is
            // counted under "N without cost", not as a flight costed at zero. (UX11-23)
            return entry.hasCost ? entry : nil
        }
        invoices.sort { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
        guard !entries.isEmpty else {
            return CostLedgerSummary(currency: fallbackCurrency, aircraftCost: 0, fees: 0,
                                     flightsWithCost: 0, flightsMissingCost: flights.count)
        }

        var counts: [String: Int] = [:]
        for entry in entries { counts[entry.currency, default: 0] += 1 }
        let currency = counts.max { a, b in
            a.value == b.value ? a.key > b.key : a.value < b.value
        }?.key ?? fallbackCurrency

        let matching = entries.filter { $0.currency == currency }
        return CostLedgerSummary(
            currency: currency,
            aircraftCost: matching.reduce(0) { $0 + $1.aircraftCost },
            fees: matching.reduce(0) { $0 + $1.feesTotal },
            flightsWithCost: matching.count,
            flightsMissingCost: flights.count - matching.count,
            totalsByCurrency: totalsByCurrency,
            invoicesToCome: invoices
        )
    }
}

// MARK: - Landing fee lines (6.11.0)

/// Where a flight landed, and how often: what its landing fee lines are made from.
///
/// One line per aerodrome landed at other than the one the flight left from, with the number of
/// landings the app counted there (the author's f4 and f5). The landings are placed from the
/// flight's own track, so a touch-and-go at another field and back in one flight gets its line.
enum LandingFeeLines {

    struct Visit: Equatable, Sendable {
        var icao: String
        var landings: Int
    }

    /// Two logged landings closer than this are one touchdown (as `Flight.landingCounts` counts).
    private static let sameLanding: TimeInterval = 30
    /// A track point further than this from a landing's time says nothing about where it was.
    private static let trackReach: TimeInterval = 120

    /// The aerodromes the flight landed at, in the order of their first landing, without the one it
    /// left from. `nearestAerodrome` gives the ICAO code of the field at a position, or nil.
    ///
    /// A flight with no usable track falls back to its arrival field, as before 6.11.0.
    static func visits(for flight: Flight,
                       nearestAerodrome: (_ latitude: Double, _ longitude: Double) -> String?) -> [Visit] {
        let departure = flight.departureAirportIdent?.uppercased()
        var times: [Date] = []
        for time in (flight.touchAndGoTimes + flight.fullStopTimes).sorted() {
            if let last = times.last, time.timeIntervalSince(last) < sameLanding { continue }
            times.append(time)
        }

        var order: [String] = []
        var counts: [String: Int] = [:]
        let track = flight.gpsTrack
        for time in times {
            guard let point = track.min(by: {
                abs($0.timestamp.timeIntervalSince(time)) < abs($1.timestamp.timeIntervalSince(time))
            }), abs(point.timestamp.timeIntervalSince(time)) <= trackReach,
                  let icao = nearestAerodrome(point.latitude, point.longitude)?.uppercased() else { continue }
            if counts[icao] == nil { order.append(icao) }
            counts[icao, default: 0] += 1
        }

        if order.isEmpty, let arrival = flight.arrivalAirportIdent?.uppercased(), !arrival.isEmpty {
            // No landing could be placed: the arrival field, once, as before.
            order = [arrival]
            counts[arrival] = 1
        }
        return order.filter { $0 != departure }.map { Visit(icao: $0, landings: counts[$0] ?? 1) }
    }

    /// The currency a fee at an aerodrome most likely is in, from its country; nil where the app
    /// would be guessing. It is only the start value of the line: the pilot can change it.
    static func currency(forCountry isoCountry: String?) -> String? {
        guard let country = isoCountry?.uppercased() else { return nil }
        if euroCountries.contains(country) { return "EUR" }
        return otherCurrencies[country]
    }

    private static let euroCountries: Set<String> = [
        "AT", "BE", "BG", "CY", "DE", "EE", "ES", "FI", "FR", "GR", "HR", "IE", "IT", "LT", "LU", "LV", "MT", "NL",
        "PT", "SI", "SK", "MC", "SM", "AD"
    ]

    private static let otherCurrencies: [String: String] = [
        "CH": "CHF", "LI": "CHF", "GB": "GBP", "IM": "GBP", "JE": "GBP", "GG": "GBP", "CZ": "CZK", "PL": "PLN",
        "HU": "HUF", "RO": "RON", "SE": "SEK", "DK": "DKK", "NO": "NOK", "IS": "ISK", "US": "USD"
    ]
}

// MARK: - The Costs CSV (6.11.0, the author's f7)

/// What a period cost, as a file a spreadsheet opens: one row per flight for the aircraft, one row per fee.
/// Money is the pilot's alone, so it has its own file; the logbook's exports carry none of it.
enum CostsCSV {

    /// The words of the file, passed in so this stays pure (the caller has the localisation).
    struct Words {
        var header: [String]
        var aircraft: String
        var status: (FeeStatus?) -> String
    }

    static func csv(flights: [Flight], rates: [String: AircraftRateProfile], words: Words) -> String {
        var rows = [words.header.map(LogbookLineBuilder.escapeCSV).joined(separator: ",")]
        let day = ISO8601DateFormatter()
        day.formatOptions = [.withFullDate]
        for flight in flights.sorted(by: { ($0.startTime ?? .distantPast) < ($1.startTime ?? .distantPast) }) {
            let entry: FlightCostEntry
            if let stored = flight.costEntry {
                entry = stored
            } else if let key = FlightCostCalculator.profileKey(for: flight), let profile = rates[key] {
                entry = FlightCostCalculator.makeEntry(for: flight, profile: profile)
            } else {
                continue
            }
            let date = flight.startTime.map(day.string(from:)) ?? ""
            let aircraft = flight.aircraftRegistration ?? flight.airplane
            func row(_ item: String, _ aerodrome: String, _ landings: String, _ settled: String, _ amount: Double?, _ currency: String) {
                let cells = [date, flight.title, aircraft, item, aerodrome, landings, settled,
                             amount.map { String(format: "%.2f", $0) } ?? "", amount == nil ? "" : currency]
                rows.append(cells.map(LogbookLineBuilder.escapeCSV).joined(separator: ","))
            }
            if entry.aircraftCost > 0 {
                row(words.aircraft, "", "", "", entry.aircraftCost, entry.currency)
            }
            for fee in entry.fees {
                let amount: Double? = (fee.hasAmount ?? true) ? fee.amount : nil
                row(fee.label, fee.icao ?? "", fee.landings.map(String.init) ?? "", words.status(fee.status),
                    amount, entry.currency(of: fee))
            }
        }
        return rows.joined(separator: "\n")
    }
}
