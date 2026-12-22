import CoreLocation
import SwiftUI
import UIKit

/// What a flight cost, and the logbook line it produces. The close-out half of the Flight Thread,
/// reachable from a thread's CLOSE chapter and from any flight in the Flight Log.
///
/// The rate is edited here rather than buried in Settings: the moment you need it is the moment you
/// are recording a flight, and a club rate is a thing you set once per aircraft and forget.
struct FlightNumbersView: View {
    let flightId: UUID
    var onClose: (() -> Void)?

    @Environment(AppState.self) private var appState
    @EnvironmentObject private var airportDataService: AirportDataService
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The new fee's amount box grows with its text size, so it holds as many digits at every size. (review UX11-27)
    @ScaledMetric(relativeTo: .footnote) private var feeAmountScale: CGFloat = 1

    @State private var showRateEditor = false
    @State private var rateText = ""
    @State private var basis: BillingBasis = .block
    @State private var currency = "CHF"
    @State private var newFeeLabel = ""
    @State private var newFeeAmount = ""
    /// The currency a fee added by hand is in; nil is the flight's. (UX11-22)
    @State private var newFeeCurrency: String?
    @State private var showLogbookEditor = false
    /// The line laid out as the paper form's twelve column groups, for transcription. (v5.x)
    @State private var showLogbookRow = false
    @State private var copiedLine = false
    @State private var exportedCSV: Data?
    @State private var csvFilename = "logbook.csv"

    private var flight: Flight? { appState.flights.first { $0.id == flightId } }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.cockpitBackground.ignoresSafeArea()
                if let flight {
                    ScrollView {
                        VStack(spacing: 16) {
                            costSection(flight)
                            logbookSection(flight)
                        }
                        .padding(20)
                        .frame(maxWidth: 720)
                        .frame(maxWidth: .infinity)
                    }
                } else {
                    Text(L10n.Thread.noThread)
                        .foregroundColor(.secondaryText)
                }
            }
            .navigationTitle(L10n.Cost.afterTheFlight)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.Button.close) { close() }
                }
            }
        }
        // Reuses the Flight Log's ShareSheet/ShareFile pair rather than writing a temp file:
        // ShareFile hands UIActivityViewController the bytes with a filename and a UTI directly.
        .sheet(isPresented: Binding(
            get: { exportedCSV != nil },
            set: { if !$0 { exportedCSV = nil } }
        )) {
            if let data = exportedCSV {
                ShareSheet(activityItems: [
                    ShareFile(data: data,
                              filename: csvFilename,
                              dataTypeIdentifier: "public.comma-separated-values-text")
                ])
            }
        }
    }

    // MARK: - Cost

    @ViewBuilder
    private func costSection(_ flight: Flight) -> some View {
        let profile = rateProfile(for: flight)
        // What the ledger totals too: a rate set after a fee was answered is taken. (UX11-23)
        let entry = FlightCostCalculator.entry(for: flight, profile: profile) ?? FlightCostEntry()

        card(title: L10n.Cost.title.uppercased(), tint: .aviationGold) {
          VStack(alignment: .leading, spacing: 14) {
            landingFees(flight, entry: entry)
            if profile == nil && flight.costEntry == nil {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L10n.Cost.noRateSet)
                        .scaledFont(size: 13, relativeTo: .footnote)
                        .foregroundColor(.secondaryText)
                    // Was a full SecondaryButtonStyle, which filled half the card it sits in for a
                    // one-off setup action. Same weight as the logbook actions below it. (device pass)
                    cardAction(L10n.Cost.setRate, icon: "plus.circle") { beginRateEdit(flight) }
                }
            } else {
                VStack(spacing: 10) {
                    if let rate = entry.hourlyRate, let hours = entry.billedHours {
                        row(
                            "\(FlightCostCalculator.formatAmount(rate, currency: entry.currency))/h · \(entry.basis?.label ?? "") · \(String(format: "%.1f", hours)) h",
                            value: FlightCostCalculator.formatAmount(entry.aircraftCost, currency: entry.currency)
                        )
                    } else if entry.hourlyRate != nil {
                        // Rate known but the basis was never recorded on this flight: no billable time,
                        // which a fee's total under it must not contradict. (UX11-23)
                        Text(L10n.Cost.noBillableTime)
                            .scaledFont(size: 12, relativeTo: .caption)
                            .foregroundColor(.aviationAmber)
                    }

                    // A landing fee's line is shown with its answers above; here are the other fees, with
                    // the same four answers, each in its own currency. (UX11-22, f6)
                    ForEach(entry.fees.filter { $0.icao == nil }) { fee in
                        VStack(alignment: .leading, spacing: 6) {
                            row(fee.label, value: (fee.hasAmount ?? true)
                                    ? FlightCostCalculator.formatAmount(fee.amount, currency: entry.currency(of: fee)) : "—") {
                                removeFee(fee, from: flight)
                            }
                            FeeAnswerView(flightId: flight.id, icao: fee.label, lineId: fee.id)
                        }
                    }

                    addFeeRow(flight)

                    Divider().overlay(Color.white.opacity(0.08))
                    // Each currency by itself, side by side: a fee in euros is never added to francs. (6.11.0)
                    row(L10n.Cost.total,
                        value: FlightCostCalculator.formatTotals(entry.totalsByCurrency, first: entry.currency),
                        emphasised: true)

                    Button(L10n.Cost.setRate) { beginRateEdit(flight) }
                        .scaledFont(size: 12, relativeTo: .caption)
                        .foregroundColor(.altimeterBlue)
                        .buttonStyle(.plain)
                }
            }
          }
        }
        .sheet(isPresented: $showRateEditor) { rateEditor(flight) }
        .task { await airportDataService.ensureLoaded() }
    }

    /// The landing fee of each aerodrome the flight landed at, other than the one it left from: the landings
    /// the app counted there and how the fee was settled. Also any aerodrome a fee was already answered for. (6.11.0)
    @ViewBuilder
    private func landingFees(_ flight: Flight, entry: FlightCostEntry) -> some View {
        let visits = LandingFeeLines.visits(for: flight) { latitude, longitude in
            airportDataService.aerodromeIdent(at: CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
        }
        let answered = entry.fees.compactMap { $0.icao?.uppercased() }.filter { code in !visits.contains { $0.icao == code } }
        let aerodromes = visits.map(\.icao) + answered
        if !aerodromes.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text(L10n.Cost.landingFees.uppercased())
                    .scaledFont(size: 11, weight: .semibold, relativeTo: .caption2)
                    .tracking(0.5)
                    .foregroundColor(.dimText)
                ForEach(aerodromes, id: \.self) { icao in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.Cost.landingFee(icao))
                            .scaledFont(size: 14, weight: .semibold, relativeTo: .subheadline)
                            .foregroundColor(.primaryText)
                        FeeAnswerView(flightId: flight.id, icao: icao,
                                      landings: visits.first { $0.icao == icao }?.landings,
                                      startCurrency: LandingFeeLines.currency(
                                        forCountry: airportDataService.findAirport(byIdent: icao)?.isoCountry))
                    }
                }
                Divider().overlay(Color.white.opacity(0.08))
            }
        }
    }

    /// What for, the currency, the amount and +. At the largest text sizes each takes a row, as the answered fee's do:
    /// in one row "1250" read ".250" and the words "Pa…". (review UX11-27)
    @ViewBuilder
    private func addFeeRow(_ flight: Flight) -> some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                newFeeLabelField
                newFeeCurrencyMenu(flight)
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    newFeeAmountField
                    addFeeButton(flight)
                }
            }
        } else {
            HStack(spacing: 8) {
                newFeeLabelField
                newFeeCurrencyMenu(flight)
                newFeeAmountField
                addFeeButton(flight)
            }
        }
    }

    private var newFeeLabelField: some View {
        TextField(L10n.Cost.feeLabel, text: $newFeeLabel)
            .textFieldStyle(.plain)
            .scaledFont(size: 13, relativeTo: .footnote)
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.panelBackground))
    }

    private func newFeeCurrencyMenu(_ flight: Flight) -> some View {
        Menu {
            ForEach(feeCurrencyChoices(flight), id: \.self) { code in
                Button(code) { newFeeCurrency = code }
            }
        } label: {
            Text(newFeeCurrency ?? flightCurrency(flight))
                .scaledFont(size: 13, weight: .semibold, design: .monospaced, relativeTo: .footnote)
                .foregroundColor(.altimeterBlue)
                .lineLimit(1)
                .fixedSize()
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.panelBackground))
        }
        .accessibilityLabel(L10n.Cost.currency)
    }

    private var newFeeAmountField: some View {
        TextField(L10n.Cost.feeAmount, text: $newFeeAmount)
            .textFieldStyle(.plain)
            .keyboardType(.decimalPad)
            .scaledFont(size: 13, design: .monospaced, relativeTo: .footnote)
            // As wide as its text size asks; at the largest, no wider than the row leaves beside +.
            .frame(minWidth: typeSize.isAccessibilitySize ? 0 : 80 * feeAmountScale, maxWidth: 80 * feeAmountScale)
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.panelBackground))
    }

    private func addFeeButton(_ flight: Flight) -> some View {
        Button {
            addFee(to: flight)
        } label: {
            Image(systemName: "plus.circle.fill")
                .scaledFont(size: 20, relativeTo: .title3)
                .foregroundColor(canAddFee ? .aviationGreen : .dimText.opacity(0.4))
        }
        .buttonStyle(.plain)
        .disabled(!canAddFee)
        .accessibilityLabel(L10n.Cost.addFee)
    }

    /// The flight's own currency, as its entry has it.
    private func flightCurrency(_ flight: Flight) -> String {
        (FlightCostCalculator.entry(for: flight, profile: rateProfile(for: flight)) ?? FlightCostEntry()).currency
    }

    private func feeCurrencyChoices(_ flight: Flight) -> [String] {
        var seen = Set<String>()
        return [flightCurrency(flight), "CHF", "EUR", "GBP"].filter { seen.insert($0).inserted }
    }

    private var canAddFee: Bool {
        !newFeeLabel.trimmingCharacters(in: .whitespaces).isEmpty && parseAmount(newFeeAmount) != nil
    }

    private func rateEditor(_ flight: Flight) -> some View {
        NavigationStack {
            ZStack {
                Color.cockpitBackground.ignoresSafeArea()
                VStack(alignment: .leading, spacing: 18) {
                    Text(L10n.Cost.rateProfilesHint)
                        .scaledFont(size: 13, relativeTo: .footnote)
                        .foregroundColor(.secondaryText)

                    HStack(spacing: 10) {
                        TextField(L10n.Cost.hourlyRate, text: $rateText)
                            .keyboardType(.decimalPad)
                            .scaledFont(size: 17, design: .monospaced, relativeTo: .body)
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color.panelBackground))
                        TextField(L10n.Cost.currency, text: $currency)
                            .scaledFont(size: 17, design: .monospaced, relativeTo: .body)
                            .frame(width: 80)
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color.panelBackground))
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.Cost.billingBasis)
                            .scaledFont(size: 11, weight: .semibold, relativeTo: .caption2)
                            .foregroundColor(.dimText)
                        Picker(L10n.Cost.billingBasis, selection: $basis) {
                            ForEach(BillingBasis.allCases, id: \.self) { option in
                                Text(option.label).tag(option)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    Spacer()
                }
                .padding(20)
                .frame(maxWidth: 520)
            }
            .navigationTitle(L10n.Cost.rateProfiles)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.Button.cancel) { showRateEditor = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.Button.done) { saveRate(for: flight) }
                        .disabled(parseAmount(rateText) == nil)
                }
            }
        }
    }

    // MARK: - Logbook

    @ViewBuilder
    private func logbookSection(_ flight: Flight) -> some View {
        let line = LogbookLineBuilder.build(flight: flight,
                                            overrides: flight.logbook,
                                            defaultPilotName: appState.settings.pilotName,
                                            pilot: appState.settings.logbookPilotContext)

        card(title: L10n.Logbook.title.uppercased(), tint: .altimeterBlue) {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.Logbook.subtitle)
                    .scaledFont(size: 11, design: .monospaced, relativeTo: .caption2)
                    .foregroundColor(.dimText)

                VStack(spacing: 4) {
                    ForEach(Array(zip(LogbookLine.csvHeader, line.csvRow)), id: \.0) { column, value in
                        if !value.isEmpty {
                            row(column, value: value, mono: true)
                        }
                    }
                }

                Text(L10n.Logbook.timesAreUTC)
                    .scaledFont(size: 11, relativeTo: .caption2)
                    .foregroundColor(.dimText)
                Text(L10n.Logbook.nightNotComputed)
                    .scaledFont(size: 11, relativeTo: .caption2)
                    .foregroundColor(.dimText)
                    .fixedSize(horizontal: false, vertical: true)

                // Four full-size SecondaryButtonStyle buttons (24pt of horizontal padding each) ran
                // off the edge of a phone and dwarfed the numbers they act on. These are secondary
                // actions on a reference card, so they read as links and wrap. (device pass)
                FlowLayout(spacing: 18) {
                    cardAction(L10n.Logbook.showRow, icon: "tablecells") { showLogbookRow = true }
                    cardAction(L10n.Logbook.copyLine, icon: "doc.on.doc") {
                        UIPasteboard.general.string = LogbookLineBuilder.plainText(for: line)
                        copiedLine = true
                    }
                    cardAction(L10n.Logbook.exportCSV, icon: "square.and.arrow.up") {
                        exportCSV(line, flight: flight)
                    }
                    cardAction(L10n.Nav.edit, icon: "pencil") { showLogbookEditor = true }
                }

                Text(L10n.Logbook.notALogbook)
                    .scaledFont(size: 11, relativeTo: .caption2)
                    .foregroundColor(.aviationAmber.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .copiedConfirmation(L10n.Logbook.lineCopied, isPresented: $copiedLine)
        .sheet(isPresented: $showLogbookEditor) { logbookEditor(flight) }
        .sheet(isPresented: $showLogbookRow) { logbookRowSheet(line) }
    }

    private func cardAction(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .scaledFont(size: 13, weight: .semibold, relativeTo: .footnote)
                .foregroundColor(.altimeterBlue)
        }
        .buttonStyle(.plain)
        .frame(minHeight: 44)
    }

    // MARK: - The line as the form wants it

    /// The same numbers, laid out as the twelve column groups of the paper logbook.
    ///
    /// The card above answers "what did the app derive?"; a pilot with the logbook open in front of
    /// them is asking "which box does this go in?", and reading that off a vertical label:value list
    /// means translating as well as copying. Read-only on purpose — corrections belong in Edit, where
    /// they persist, not in a view whose whole job is to be transcribed from. (device pass)
    private func logbookRowSheet(_ line: LogbookLine) -> some View {
        let row = LogbookFormRow.build(from: line)

        return NavigationStack {
            ZStack {
                Color.cockpitBackground.ignoresSafeArea()
                VStack(alignment: .leading, spacing: 12) {
                    Text(L10n.Logbook.showRowHint)
                        .scaledFont(size: 13, relativeTo: .footnote)
                        .foregroundColor(.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 20)

                    // Horizontal only: the row is one row tall, and a vertical scroll view with
                    // nothing to scroll parks its content in the middle of an empty sheet.
                    ScrollView(.horizontal, showsIndicators: true) {
                        HStack(alignment: .top, spacing: 0) {
                            ForEach(Array(row.groups.enumerated()), id: \.offset) { _, group in
                                logbookFormGroup(group)
                            }
                        }
                        .padding(.horizontal, 20)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.Logbook.timesAreUTC)
                        Text(L10n.Logbook.nightNotComputed)
                    }
                    .scaledFont(size: 11, relativeTo: .caption2)
                    .foregroundColor(.dimText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 20)

                    Text(L10n.Logbook.notALogbook)
                        .scaledFont(size: 11, relativeTo: .caption2)
                        .foregroundColor(.aviationAmber.opacity(0.9))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 20)

                    Spacer(minLength: 0)
                }
                .padding(.top, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle(L10n.Logbook.showRow)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.Button.close) { showLogbookRow = false }
                }
            }
        }
    }

    private func logbookFormGroup(_ group: LogbookFormRow.Group) -> some View {
        // Fixed cell widths rather than intrinsic sizing: the groups have to line up as a table, and
        // "OPERATIONAL CONDITION TIME" laid out at its natural width would stretch a two-cell group
        // wider than the aircraft one.
        let cellWidth = Self.formCellWidth(for: group.title)

        return VStack(spacing: 0) {
            Text(group.title)
                .scaledFont(size: 9, weight: .semibold, relativeTo: .caption2)
                .foregroundColor(.dimText)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 4)
                .frame(width: cellWidth * CGFloat(group.cells.count), height: 34)
                .background(Color.white.opacity(0.06))

            HStack(spacing: 0) {
                ForEach(Array(group.cells.enumerated()), id: \.offset) { index, cell in
                    VStack(spacing: 4) {
                        if !cell.label.isEmpty {
                            Text(cell.label)
                                .scaledFont(size: 8, relativeTo: .caption2)
                                .foregroundColor(.dimText)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        Text(cell.value)
                            .scaledFont(size: 13, weight: .semibold, design: .monospaced, relativeTo: .footnote)
                            .foregroundColor(.primaryText)
                            .lineLimit(2)
                            .minimumScaleFactor(0.6)
                            .multilineTextAlignment(.center)
                            .textSelection(.enabled)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 8)
                    .frame(width: cellWidth, height: 62, alignment: .top)
                    .overlay(alignment: .leading) {
                        if index > 0 { formDivider }
                    }
                }
            }
        }
        .overlay(Rectangle().stroke(Color.white.opacity(0.12), lineWidth: 0.5))
    }

    /// The wide groups hold names and free text; the rest hold a time, a place or a count.
    private static func formCellWidth(for groupTitle: String) -> CGFloat {
        switch groupTitle {
        case "AIRCRAFT", "NAME(S) PIC", "REMARKS AND ENDORSEMENTS": return 112
        default: return 76
        }
    }

    private var formDivider: some View {
        Rectangle().fill(Color.white.opacity(0.12)).frame(width: 0.5)
    }

    private func logbookEditor(_ flight: Flight) -> some View {
        LogbookOverridesEditor(
            overrides: flight.logbook ?? LogbookOverrides(),
            derivedFunction: LogbookLineBuilder.function(
                for: flight,
                overrides: nil,
                pilot: LogbookLineBuilder.PilotContext(name: appState.settings.pilotName,
                                                        isStudent: appState.settings.isStudentPilot,
                                                        instructorName: appState.settings.instructorName)),
            onSave: { updated in
                appState.updateFlightLogbook(flight, overrides: updated)
                showLogbookEditor = false
            },
            onCancel: { showLogbookEditor = false }
        )
    }

    // MARK: - Building blocks

    private func card<Content: View>(title: String, tint: Color, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .scaledFont(size: 11, weight: .bold, design: .monospaced, relativeTo: .caption2)
                .foregroundColor(tint)
                .tracking(0.8)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.panelBackground)
            VStack(alignment: .leading, spacing: 0) { content() }
                .padding(14)
        }
        .background(Color.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.white.opacity(0.06), lineWidth: 1))
    }

    private func row(_ label: String, value: String, emphasised: Bool = false,
                     mono: Bool = false, onDelete: (() -> Void)? = nil) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .scaledFont(size: mono ? 11 : 13, relativeTo: .footnote)
                .foregroundColor(emphasised ? .primaryText : .secondaryText)
            Spacer(minLength: 8)
            Text(value)
                .scaledFont(size: emphasised ? 15 : 13, weight: emphasised ? .bold : .regular,
                            design: .monospaced, relativeTo: .footnote)
                .foregroundColor(emphasised ? .aviationGold : .primaryText)
            if let onDelete {
                Button(action: onDelete) {
                    Image(systemName: "minus.circle")
                        .scaledFont(size: 14, relativeTo: .footnote)
                        .foregroundColor(.aviationRed.opacity(0.8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.Button.delete)
            }
        }
        .padding(.vertical, 3)
    }

    // MARK: - Actions

    private func rateProfile(for flight: Flight) -> AircraftRateProfile? {
        guard let key = FlightCostCalculator.profileKey(for: flight) else { return nil }
        return appState.settings.aircraftRates[key]
    }

    private func beginRateEdit(_ flight: Flight) {
        let existing = rateProfile(for: flight)
        rateText = existing.map { String(format: "%g", $0.hourlyRate) } ?? ""
        currency = existing?.currency ?? "CHF"
        basis = existing?.basis ?? .block
        showRateEditor = true
    }

    private func saveRate(for flight: Flight) {
        guard let rate = parseAmount(rateText),
              let key = FlightCostCalculator.profileKey(for: flight) else { return }
        let trimmedCurrency = currency.trimmingCharacters(in: .whitespaces)
        let profile = AircraftRateProfile(hourlyRate: rate,
                                          currency: trimmedCurrency.isEmpty ? "CHF" : trimmedCurrency,
                                          basis: basis)
        appState.settings.aircraftRates[key] = profile
        appState.saveSettings()

        // Re-snapshot this flight's cost from the new rate, keeping any fees already entered. The
        // snapshot is what stops a future rate change from silently rewriting a past flight. Each fee
        // keeps its currency: one kept as "the flight's" took the new rate's. (UX11-22)
        var entry = FlightCostCalculator.makeEntry(for: flight, profile: profile)
        entry.fees = flight.costEntry?.feesInTheirOwnCurrency ?? []
        entry.note = flight.costEntry?.note
        appState.updateFlightCost(flight, cost: entry)
        showRateEditor = false
    }

    private func addFee(to flight: Flight) {
        guard let amount = parseAmount(newFeeAmount) else { return }
        var entry = FlightCostCalculator.entry(for: flight, profile: rateProfile(for: flight)) ?? FlightCostEntry()
        // Its currency written on the line, as an aerodrome's; its answer below it. (UX11-22)
        entry.fees.append(FeeItem(label: newFeeLabel.trimmingCharacters(in: .whitespaces), amount: amount,
                                  currency: newFeeCurrency ?? entry.currency, hasAmount: true))
        appState.updateFlightCost(flight, cost: entry)
        newFeeLabel = ""
        newFeeAmount = ""
        newFeeCurrency = nil
    }

    private func removeFee(_ fee: FeeItem, from flight: Flight) {
        guard var entry = flight.costEntry else { return }
        entry.removeFee(id: fee.id)
        appState.updateFlightCost(flight, cost: entry)
    }

    /// Accepts both decimal separators — a Swiss tariff page writes CHF 23,50 and CHF 19.50 in the
    /// same table, so a pilot copying a figure will type either.
    private func parseAmount(_ text: String) -> Double? {
        let normalised = text.replacingOccurrences(of: ",", with: ".").trimmingCharacters(in: .whitespaces)
        // A fee or a rate no flight comes near is refused: nineteen digits trapped the logbook (ST11-04).
        guard let value = Double(normalised), PlausibleRange.isPlausible(value, in: PlausibleRange.moneyAmount) else { return nil }
        return value
    }

    private func exportCSV(_ line: LogbookLine, flight: Flight) {
        // The flight's own export name, route and registration included, as its GPX and JSON. (v6.1)
        csvFilename = "\(flight.exportFilename)_logbook.csv"
        exportedCSV = Data(LogbookLineBuilder.csv(for: [line]).utf8)
    }

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }

}

// MARK: - Logbook overrides editor

/// The columns the app cannot derive: function time, night, IFR and remarks.
private struct LogbookOverridesEditor: View {
    @State var overrides: LogbookOverrides
    /// What the app worked out for this flight, so the picker starts on the app's own answer rather
    /// than contradicting the card above it. (review F-logbook-9)
    let derivedFunction: LogbookFunction
    let onSave: (LogbookOverrides) -> Void
    let onCancel: () -> Void

    @State private var nightText = ""
    @State private var ifrText = ""
    @State private var nightLandingsText = ""

    var body: some View {
        NavigationStack {
            ZStack {
                Color.cockpitBackground.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        field(L10n.Logbook.picName, text: Binding(
                            get: { overrides.picName ?? "" },
                            set: { overrides.picName = $0.isEmpty ? nil : $0 }
                        ))

                        VStack(alignment: .leading, spacing: 6) {
                            Text(L10n.Logbook.function)
                                .scaledFont(size: 11, weight: .semibold, relativeTo: .caption2)
                                .foregroundColor(.dimText)
                            // `derivedFunction`, not `.pic`. With no explicit override the sheet
                            // highlighted PIC directly under a card reading "Dual" for a student —
                            // and tapping away and back onto PIC then wrote that override, logging
                            // a training flight as command time. (review F-logbook-9)
                            Picker(L10n.Logbook.function, selection: Binding(
                                get: { overrides.function ?? derivedFunction },
                                set: { overrides.function = $0 }
                            )) {
                                ForEach(LogbookFunction.allCases, id: \.self) { function in
                                    Text(LogbookLineBuilder.label(for: function)).tag(function)
                                }
                            }
                            .pickerStyle(.segmented)
                        }

                        HStack(spacing: 12) {
                            // Night and IFR as the card above prints them, h:mm; the landings a count, with no
                            // unit. All three read "(min)", the landings too. (review UX11-64)
                            timeField(L10n.Logbook.nightTime, text: $nightText)
                            timeField(L10n.Logbook.ifrTime, text: $ifrText)
                            // review F25 — the landings column is a claim, and this is how the
                            // pilot corrects it.
                            countField(L10n.Logbook.nightLandings, text: $nightLandingsText)
                        }
                        Text(L10n.Logbook.nightNotComputed)
                            .scaledFont(size: 11, relativeTo: .caption2)
                            .foregroundColor(.dimText)
                            .fixedSize(horizontal: false, vertical: true)

                        field(L10n.Logbook.remarks, text: Binding(
                            get: { overrides.remarks ?? "" },
                            set: { overrides.remarks = $0.isEmpty ? nil : $0 }
                        ))
                    }
                    .padding(20)
                    .frame(maxWidth: 520)
                }
            }
            .navigationTitle(L10n.Logbook.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.Button.cancel) { onCancel() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.Button.done) {
                        overrides.nightMinutes = LogbookLineBuilder.minutes(fromTyped: nightText)
                        overrides.ifrMinutes = LogbookLineBuilder.minutes(fromTyped: ifrText)
                        overrides.landingsNight = Int(nightLandingsText.trimmingCharacters(in: .whitespaces))
                        onSave(overrides)
                    }
                }
            }
            .onAppear {
                nightText = overrides.nightMinutes.map(Self.hoursAndMinutes) ?? ""
                ifrText = overrides.ifrMinutes.map(Self.hoursAndMinutes) ?? ""
                nightLandingsText = overrides.landingsNight.map(String.init) ?? ""
            }
        }
    }

    private func field(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .scaledFont(size: 11, weight: .semibold, relativeTo: .caption2)
                .foregroundColor(.dimText)
            TextField(label, text: text)
                .scaledFont(size: 15, relativeTo: .subheadline)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.panelBackground))
        }
    }

    /// "1:30", 0 included: the editor shows what is stored, even none.
    private static func hoursAndMinutes(_ minutes: Int) -> String {
        String(format: "%d:%02d", minutes / 60, minutes % 60)
    }

    private func timeField(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.Logbook.durationLabel(label))
                .scaledFont(size: 11, weight: .semibold, relativeTo: .caption2)
                .foregroundColor(.dimText)
            // A colon on the keypad: the number pad has none.
            TextField("0:00", text: text)
                .keyboardType(.numbersAndPunctuation)
                .scaledFont(size: 15, design: .monospaced, relativeTo: .subheadline)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.panelBackground))
        }
    }

    private func countField(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .scaledFont(size: 11, weight: .semibold, relativeTo: .caption2)
                .foregroundColor(.dimText)
            TextField("0", text: text)
                .keyboardType(.numberPad)
                .scaledFont(size: 15, design: .monospaced, relativeTo: .subheadline)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.panelBackground))
        }
    }
}
