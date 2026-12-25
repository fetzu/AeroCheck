import SwiftUI

// Who follows this flight, on the device that runs it. (6.12.0)
//
// The list behind Menu › Companion Mode, where the pilot lets a device in, says whether a guest looks or works
// with them, and ends it; and the question a device asks on the ground, as a sheet with the same choices. In
// flight nothing comes up: Menu has a mark with the count, and the device waits in the list. (t4 A)

// MARK: - A line of the list

/// A device in the list, connected or not: what it says about it, and what can be answered.
struct CompanionListRow: Identifiable, Equatable {
    let key: CompanionFollowerKey
    let name: String?
    let access: CompanionLinkStatus.Access
    let keep: Bool
    var isAway = false
    var version: CompanionFollower.Version = .current
    /// It can be recognised when it comes back (`CompanionFollower.canBeTrusted`).
    var isRecognised = true
    /// It came in with the flight's code: a guest, never the pilot's own.
    var isByCode = false

    var id: CompanionFollowerKey { key }

    init(_ follower: CompanionFollower) {
        key = follower.key
        name = follower.name
        access = follower.access
        keep = follower.keep
        version = follower.version
        isRecognised = follower.canBeTrusted
        isByCode = follower.isByCode
    }

    init(_ away: CompanionAwayDevice) {
        key = away.key
        name = away.name
        access = away.access
        keep = away.keep
        isAway = true
    }

    init(_ request: CompanionAuthorizationRequest) {
        key = request.key
        name = request.deviceName
        access = .waiting
        keep = false
        version = request.canBeGuest ? .current : .older
        isRecognised = request.canRemember
        isByCode = request.isByCode
    }

    var title: String { name ?? L10n.Companion.aPairedDevice }

    var status: String {
        switch access {
        case .own: return L10n.Companion.ownStatus
        case .look, .work:
            return [access == .work ? L10n.Companion.guestWorks : L10n.Companion.guestLooks,
                    keep ? L10n.Companion.mayKeepShort : nil,
                    isAway ? L10n.Companion.notConnectedNow : nil].compactMap { $0 }.joined(separator: " · ")
        case .refused: return L10n.Companion.notFollowing
        case .waiting, .full, .update:
            if version == .older { return L10n.Companion.asksOlder }
            return isRecognised ? L10n.Companion.asks : L10n.Companion.asksUnrecognised
        }
    }

    /// The answers on offer, in the order of the buttons. An older build can only be the pilot's own device, and one
    /// Wi-Fi Aware won't name may only look (`CompanionLeaderSession.isPossible`).
    enum Choice: Equatable { case look, work, own, notThisFlight }
    var choices: [Choice] {
        if version == .older { return isRecognised ? [.own, .notThisFlight] : [.notThisFlight] }
        if isByCode { return [.look, .work, .notThisFlight] }
        return isRecognised ? [.look, .work, .own, .notThisFlight] : [.look, .notThisFlight]
    }

    /// Every device connected, then those answered about and away.
    static func rows(followers: [CompanionFollower], away: [CompanionAwayDevice]) -> [CompanionListRow] {
        followers.map(CompanionListRow.init) + away.map(CompanionListRow.init)
    }

    /// The rows in the places they had: a device that drops or comes back doesn't move the others under the
    /// pilot's finger. New ones go at the end.
    static func inPlace(_ rows: [CompanionListRow], order: [CompanionFollowerKey]) -> [CompanionListRow] {
        order.compactMap { key in rows.first { $0.key == key } } + rows.filter { !order.contains($0.key) }
    }
}

// MARK: - The buttons

/// A button of the list, at the size of a row opened in flight.
struct CompanionChoiceButton: View {
    enum Look { case plain, selected, ending }

    let title: String
    var look: Look = .plain
    let action: () -> Void
    @Environment(\.cockpitTheme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.aero(size: CockpitType.label, weight: .semibold))
                .foregroundColor(look == .selected ? theme.actionText : look == .ending ? theme.danger : theme.action)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: CockpitTarget.row)
                .background(RoundedRectangle(cornerRadius: 12)
                    .fill(look == .selected ? theme.action : look == .ending ? .clear : theme.action.opacity(0.12)))
                .overlay(RoundedRectangle(cornerRadius: 12)
                    .stroke((look == .ending ? theme.danger : theme.action).opacity(0.45), lineWidth: 1))
                .contentShape(Rectangle())
                .opacity(isEnabled ? 1 : 0.4)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(look == .selected ? .isSelected : [])
    }
}

/// What can be answered to a device that asks: the tick, then the choices, two to a line. The same in the list
/// and in the sheet.
struct CompanionAskControls: View {
    let row: CompanionListRow
    let answer: (CompanionAnswer) -> Void
    @State private var mayKeep = false
    @Environment(\.cockpitTheme) private var theme

    private var choices: [CompanionListRow.Choice] { row.choices }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if choices.contains(.look) { CompanionKeepTick(isOn: $mayKeep) }
            ForEach(Array(stride(from: 0, to: choices.count, by: 2)), id: \.self) { first in
                HStack(spacing: 10) {
                    ForEach(choices[first..<min(first + 2, choices.count)], id: \.self) { choice in
                        button(choice)
                    }
                }
            }
            if choices.contains(.own) {
                Text(L10n.Companion.ownDeviceHint)
                    .font(.aero(size: CockpitType.label))
                    .foregroundColor(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Until its version is known, for three seconds at most, only a no can be given.
    @ViewBuilder
    private func button(_ choice: CompanionListRow.Choice) -> some View {
        let isKnown = row.version != .unknown
        switch choice {
        case .look:
            CompanionChoiceButton(title: L10n.Companion.letItLook) { answer(.look(keep: mayKeep)) }.disabled(!isKnown)
                .accessibilityIdentifier("companion.look")
        case .work:
            CompanionChoiceButton(title: L10n.Companion.lookAndWork) { answer(.work(keep: mayKeep)) }.disabled(!isKnown)
                .accessibilityIdentifier("companion.work")
        case .own:
            CompanionChoiceButton(title: L10n.Companion.myOwnDevice) { answer(.own) }.disabled(!isKnown)
                .accessibilityIdentifier("companion.own")
        case .notThisFlight:
            CompanionChoiceButton(title: L10n.Companion.notThisFlight, look: .ending) { answer(.notThisFlight) }
                .accessibilityIdentifier("companion.notThisFlight")
        }
    }
}

/// "May keep the flight", with what that is.
struct CompanionKeepTick: View {
    @Binding var isOn: Bool
    @Environment(\.cockpitTheme) private var theme

    var body: some View {
        Button { isOn.toggle() } label: {
            HStack(spacing: 12) {
                Image(systemName: isOn ? "checkmark.square.fill" : "square")
                    .font(.aero(size: CockpitType.row))
                    .foregroundColor(theme.action)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.Companion.mayKeep)
                        .foregroundColor(theme.textPrimary)
                    Text(L10n.Companion.mayKeepHint)
                        .foregroundColor(theme.textSecondary)
                }
                .font(.aero(size: CockpitType.label))
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: CockpitTarget.row, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("companion.mayKeep")
    }
}

/// The short way in for a passenger: one tap brings Apple's screen up, and pairing is the pilot's yes for this flight. On the
/// ground only, as any pairing: it takes the service for itself, so the link of those who follow drops. (6.12.0)
struct CompanionLetPassengerFollow: View {
    @ObservedObject var manager: CompanionConnectivityManager
    @State private var mayKeep = false
    @State private var isPairing = false
    @Environment(\.cockpitTheme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CompanionChoiceButton(title: L10n.Companion.letPassengerFollow) {
                manager.invitePassenger(mayKeep: mayKeep)
                isPairing = true
            }
            .disabled(manager.followingCount >= manager.mostFollowers)
            .accessibilityIdentifier("companion.letPassengerFollow")
            CompanionKeepTick(isOn: $mayKeep)
            Text(L10n.Companion.letPassengerFollowHint)
                .font(.aero(size: CockpitType.label))
                .foregroundColor(theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .modifier(CompanionPairingCover(isPresented: $isPairing, manager: manager, isForAPassenger: true))
    }
}

// MARK: - Menu › Companion Mode

/// The devices that follow this flight, and those that ask: one card each.
struct CompanionFollowersPage: View {
    @ObservedObject var manager: CompanionConnectivityManager
    @Environment(AppState.self) private var appState
    @Environment(\.cockpitTheme) private var theme
    @State private var order: [CompanionFollowerKey] = []
    @State private var isPairing = false

    private var rows: [CompanionListRow] {
        CompanionListRow.inPlace(CompanionListRow.rows(followers: manager.followers, away: manager.awayDevices),
                                 order: order)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(verbatim: "\(L10n.Companion.whoFollows) · "
                     + L10n.Companion.followingCount(manager.followingCount, of: manager.mostFollowers))
                    .font(.aero(size: CockpitType.row, weight: .bold))
                    .foregroundColor(theme.textPrimary)
                if rows.isEmpty {
                    note(L10n.Companion.nobodyFollows)
                }
                ForEach(rows) { row in card(row) }
                note(L10n.Companion.whatAFollowerSees)
                // Pairing takes the service for itself, so the link of those who follow drops: on the ground only.
                if manager.isWiFiAwareSupported,
                   CompanionAskRule.asksAtOnce(isFlightActive: appState.isFlightActive, phase: appState.currentPhase) {
                    CompanionLetPassengerFollow(manager: manager)
                    PassengerAppCode(isInCockpit: true)
                    CompanionChoiceButton(title: L10n.Companion.pairNewDevice) { isPairing = true }
                        .accessibilityIdentifier("companion.pair")
                    note(L10n.Companion.pairingDropsFollowers)
                }
            }
            .padding(16)
        }
        .background(theme.background)
        .navigationTitle(L10n.Companion.companionMode)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { keepOrder() }
        .onChange(of: rows.map(\.key)) { keepOrder() }
        .modifier(CompanionPairingCover(isPresented: $isPairing, manager: manager))
    }

    private func keepOrder() {
        order += rows.map(\.key).filter { !order.contains($0) }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.aero(size: CockpitType.label))
            .foregroundColor(theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func card(_ row: CompanionListRow) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.title)
                    .font(.aero(size: CockpitType.row, weight: .semibold))
                    .foregroundColor(theme.textPrimary)
                Text(row.status)
                    .font(.aero(size: CockpitType.label))
                    .foregroundColor(theme.textSecondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            controls(row)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: CockpitTarget.row, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(theme.card))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(theme.panelStroke, lineWidth: 1))
    }

    @ViewBuilder
    private func controls(_ row: CompanionListRow) -> some View {
        switch row.access {
        case .own:
            EmptyView()
        case .look, .work:
            HStack(spacing: 10) {
                CompanionChoiceButton(title: L10n.Companion.looks, look: row.access == .look ? .selected : .plain) {
                    manager.answer(row.key, .look(keep: row.keep))
                }
                if row.isRecognised {
                    CompanionChoiceButton(title: L10n.Companion.worksWithYou,
                                          look: row.access == .work ? .selected : .plain) {
                        manager.answer(row.key, .work(keep: row.keep))
                    }
                }
                CompanionChoiceButton(title: L10n.Companion.end, look: .ending) {
                    manager.answer(row.key, .notThisFlight)
                }
                .accessibilityLabel(L10n.Companion.endAccessibility(row.title))
            }
        case .refused:
            CompanionChoiceButton(title: L10n.Companion.letItLook) { manager.answer(row.key, .look(keep: false)) }
        case .waiting, .full, .update:
            CompanionAskControls(row: row) { manager.answer(row.key, $0) }
        }
    }
}

// MARK: - The question on the ground

/// A device asks to follow, with no flight, in Preflight or At the Hangar: the list's choices, at once. Closed
/// without an answer, the device waits in the list. (6.12.0; an alert that asked about control, before)
private struct CompanionAskSheet: View {
    let request: CompanionAuthorizationRequest
    let manager: CompanionConnectivityManager
    @Environment(\.cockpitTheme) private var theme

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(L10n.Companion.asksToFollow(request.deviceName))
                        .font(.aero(size: CockpitType.row, weight: .bold))
                        .foregroundColor(theme.textPrimary)
                    Text(note)
                        .font(.aero(size: CockpitType.label))
                        .foregroundColor(theme.textSecondary)
                    CompanionAskControls(row: CompanionListRow(request)) { manager.answer(request.key, $0) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(16)
            }
            .background(theme.background)
            .navigationTitle(L10n.Companion.companionMode)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.Button.close) { manager.setAside(request) }
                }
            }
        }
        .presentationBackground(theme.background)
        .preferredColorScheme(.dark)
        // Close says "later"; a swipe would say it by accident, on a kneeboard.
        .interactiveDismissDisabled()
    }

    private var note: String {
        if !request.canBeGuest { return L10n.Companion.olderCannotBeGuest }
        return request.canRemember ? L10n.Companion.askNote : L10n.Companion.askNoteUnrecognised
    }
}

/// Puts the question on the screen. Mounted at the root and on the Settings page, which covers it: whichever is
/// on screen shows it, and one answer closes both. (SEC-C40)
struct CompanionAskPresenter: ViewModifier {
    @ObservedObject var manager: CompanionConnectivityManager

    func body(content: Content) -> some View {
        content.sheet(item: Binding(
            get: { manager.pendingAuthorization },
            set: { shown in
                if shown == nil, let request = manager.pendingAuthorization {
                    manager.authorizationPromptDismissed(request)
                }
            }
        )) { request in
            CompanionAskSheet(request: request, manager: manager)
        }
    }
}

// MARK: - The marks in the Cockpit

/// How many devices ask to follow, on the corner of the Cockpit's Menu button: nothing else says so in flight,
/// and nothing moves for it. (t4 A)
struct CompanionAskingMark: View {
    let count: Int
    @Environment(\.cockpitTheme) private var theme

    var body: some View {
        if count > 0 {
            Text(verbatim: "\(count)")
                .font(.aero(size: CockpitType.label, weight: .bold, design: .monospaced))
                .foregroundColor(theme.actionText)
                .frame(minWidth: CockpitType.size(kneeboard: 30, phone: 24), minHeight: CockpitType.size(kneeboard: 30, phone: 24))
                .background(Circle().fill(theme.action))
                .overlay(Circle().stroke(theme.background, lineWidth: 2))
                .accessibilityHidden(true)   // the button says it
        }
    }
}

/// The devices that follow, in the iPad's header: a phone, an iPad, or several. How many is in Menu.
struct CompanionFollowingMark: View {
    let followers: [CompanionFollower]
    @Environment(\.cockpitTheme) private var theme

    /// One phone, one iPad, or several devices.
    static func symbol(for devices: [String?]) -> String {
        if devices.count > 1 { return "ipad.and.iphone" }
        return devices.first == "pad" ? "ipad" : "iphone"
    }

    private var following: [CompanionFollower] { followers.filter(\.access.follows) }

    var body: some View {
        if !following.isEmpty {
            HStack(spacing: 4) {
                Image(systemName: Self.symbol(for: following.map(\.device))).font(.aero(size: 16))
                StatusIndicator(.active, size: 8)
            }
            .foregroundColor(theme.onTarget)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(L10n.Companion.followingSpoken(following.count))
        }
    }
}
