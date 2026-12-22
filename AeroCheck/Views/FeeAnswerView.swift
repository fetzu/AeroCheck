import SwiftUI

/// How the landing fee at one aerodrome was settled: four answers and, for a fee paid or still to be
/// invoiced, the amount in the aerodrome's currency. (6.11.0, the author's f1 and f2)
///
/// One tap answers; the same tap again takes the answer back. The amount is optional and only ever
/// the pilot's: nothing here comes from the app or the server. The line it writes is the flight's own
/// (`FlightCostEntry.fees`), so the flight's page and Flight cost show the same figure, kept once.
struct FeeAnswerView: View {
    let flightId: UUID
    let icao: String
    /// A line added by hand, answered by its id rather than by an aerodrome (`icao` is then only its
    /// accessibility name). Taking its answer back keeps the line. (UX11-22)
    var lineId: UUID? = nil
    /// The landings the app counted there, when it could place them.
    var landings: Int?
    /// The currency the amount starts in: the aerodrome's country's, else the flight's.
    var startCurrency: String?
    /// Told after each change, with the answer now on the line (nil when taken back).
    var onAnswered: ((FeeStatus?) -> Void)?

    @Environment(AppState.self) private var appState
    @State private var amountText = ""
    @State private var loadedFor: String?
    @FocusState private var amountFocused: Bool
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The amount's box grows with its text size, so it holds as many digits at every size. (review UX11-27)
    @ScaledMetric(relativeTo: .body) private var amountScale: CGFloat = 1

    private var flight: Flight? { appState.flights.first { $0.id == flightId } }

    private var entry: FlightCostEntry? {
        guard let flight else { return nil }
        let key = FlightCostCalculator.profileKey(for: flight)
        // The same entry the card and the ledger read: a rate set after the entry was stored is taken.
        return FlightCostCalculator.entry(for: flight, profile: key.flatMap { appState.settings.aircraftRates[$0] })
            ?? FlightCostEntry()
    }

    private var line: FeeItem? {
        if let lineId { return entry?.fees.first { $0.id == lineId } }
        return entry?.feeLine(for: icao)
    }

    private var currency: String {
        if let line, let entry { return entry.currency(of: line) }
        return startCurrency ?? entry?.currency ?? "CHF"
    }

    private var shownLandings: Int? { line?.landings ?? landings }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let count = shownLandings, count > 0 {
                Text(L10n.Cost.feeLandings(count))
                    .scaledFont(size: 13, relativeTo: .footnote)
                    .foregroundColor(.secondaryText)
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                ForEach(FeeStatus.allCases, id: \.self) { status in
                    answerButton(status)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(lineId == nil ? L10n.Cost.feeAnswerLabel(icao) : L10n.Cost.feeLineAnswerLabel(icao))

            if let status = line?.status, status == .paid || status == .invoice {
                amountRow(status)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear(perform: loadAmount)
        .onChange(of: line?.amount) { _, _ in if !amountFocused { loadAmount(force: true) } }
    }

    private func answerButton(_ status: FeeStatus) -> some View {
        let chosen = line?.status == status
        return Button {
            answer(chosen ? nil : status)
        } label: {
            HStack(spacing: 6) {
                // The tick says "chosen" where colour alone would not.
                Image(systemName: chosen ? "checkmark.circle.fill" : "circle")
                    .scaledFont(size: 15, relativeTo: .subheadline)
                    .foregroundColor(chosen ? .aviationGreen : .dimText)
                Text(L10n.Cost.feeStatus(status))
                    .scaledFont(size: 14, weight: chosen ? .semibold : .regular, relativeTo: .subheadline)
                    .foregroundColor(.primaryText)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.panelBackground))
            .overlay(RoundedRectangle(cornerRadius: 10)
                .strokeBorder(chosen ? Color.aviationGreen.opacity(0.7) : Color.white.opacity(0.08), lineWidth: chosen ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityIdentifier("fee.answer.\(lineId.map { "line.\($0.uuidString.prefix(8))" } ?? icao).\(status.rawValue)")
    }

    @ViewBuilder
    private func amountRow(_ status: FeeStatus) -> some View {
        let label = Text(status == .paid ? L10n.Cost.feeAmountOptional : L10n.Cost.feeAmountLater)
            .scaledFont(size: 13, relativeTo: .footnote)
            .foregroundColor(.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
        // At the largest sizes the words, the currency and the amount each take a row: side by side they no
        // longer fit, the amount's front went out of view and "CHF" broke over three lines. (review UX11-27)
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                label
                currencyMenu(status)
                HStack(spacing: 0) { Spacer(minLength: 0); amountField(status) }
            }
        } else {
            HStack(spacing: 8) {
                label
                Spacer(minLength: 6)
                currencyMenu(status)
                amountField(status)
            }
        }
    }

    private func currencyMenu(_ status: FeeStatus) -> some View {
        Menu {
            ForEach(currencyChoices, id: \.self) { code in
                Button(code) { save(status: status, currency: code) }
            }
        } label: {
            Text(currency)
                .scaledFont(size: 14, weight: .semibold, design: .monospaced, relativeTo: .subheadline)
                .foregroundColor(.altimeterBlue)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 10)
                .frame(minHeight: 44)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.panelBackground))
        }
        .accessibilityLabel(L10n.Cost.currency)
    }

    private func amountField(_ status: FeeStatus) -> some View {
        TextField("—", text: $amountText)
            .keyboardType(.decimalPad)
            .multilineTextAlignment(.trailing)
            .scaledFont(size: 16, design: .monospaced, relativeTo: .body)
            .frame(width: 92 * amountScale)
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.panelBackground))
            .focused($amountFocused)
            .selectsFigure(whenFocused: amountFocused)
            .accessibilityLabel(L10n.Cost.feeAmount)
            .accessibilityIdentifier("fee.amount.\(lineId.map { "line.\($0.uuidString.prefix(8))" } ?? icao)")
            .onChange(of: amountText) { _, _ in if amountFocused { save(status: status, currency: currency) } }
    }

    /// The aerodrome's currency, the flight's, and the two most pilots here pay in.
    private var currencyChoices: [String] {
        var seen = Set<String>()
        return [currency, startCurrency, entry?.currency, "CHF", "EUR", "GBP"]
            .compactMap { $0 }
            .filter { seen.insert($0).inserted }
    }

    // MARK: - Writing

    private func loadAmount() { loadAmount(force: false) }

    private func loadAmount(force: Bool) {
        guard force || loadedFor != icao else { return }
        loadedFor = icao
        if let line, line.hasAmount ?? true, line.amount > 0 {
            // Never a trap, whatever a synced line holds (ST11-04).
            amountText = line.amount == line.amount.rounded() ? String(line.amount.safeRoundedInt(or: 0)) : String(line.amount)
        } else {
            amountText = ""
        }
    }

    /// Both separators: a Swiss tariff page writes 23,50 and 19.50 in the same table.
    private var typedAmount: Double? {
        let cleaned = amountText.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard !cleaned.isEmpty, let value = Double(cleaned),
              PlausibleRange.isPlausible(value, in: PlausibleRange.moneyAmount) else { return nil }
        return value
    }

    private func answer(_ status: FeeStatus?) {
        guard let flight, var entry else { return }
        if let lineId {
            let keepsAmount = status == .paid || status == .invoice || status == nil
            entry.settleLine(lineId, status: status, amount: keepsAmount ? (typedAmount ?? line?.enteredAmount) : nil,
                             currency: currency, at: Date())
            if !keepsAmount { amountText = "" }
            appState.updateFlightCost(flight, cost: entry)
            onAnswered?(status)
            return
        }
        if let status {
            let keepsAmount = status == .paid || status == .invoice
            entry.settleFee(at: icao, label: L10n.Cost.landingFee(icao.uppercased()), status: status,
                            amount: keepsAmount ? typedAmount : nil, currency: currency,
                            landings: shownLandings, at: Date())
            if !keepsAmount { amountText = "" }
        } else {
            entry.clearFee(at: icao)
            amountText = ""
        }
        appState.updateFlightCost(flight, cost: entry)
        onAnswered?(status)
    }

    private func save(status: FeeStatus, currency: String) {
        guard let flight, var entry else { return }
        if let lineId {
            entry.settleLine(lineId, status: status, amount: typedAmount, currency: currency, at: Date())
            appState.updateFlightCost(flight, cost: entry)
            return
        }
        entry.settleFee(at: icao, label: L10n.Cost.landingFee(icao.uppercased()), status: status,
                        amount: typedAmount, currency: currency, landings: shownLandings, at: Date())
        appState.updateFlightCost(flight, cost: entry)
    }
}
