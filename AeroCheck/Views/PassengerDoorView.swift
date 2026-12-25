import SwiftUI

// A passenger's way in: who flies, one short notice, and the flight to join. (6.12.0, the author's answers of 25 Dec 2026)
//
// A friend who comes along for one flight went through the pilot's safety notice, five pages of setup and Settings
// before they could follow it. None of that is theirs.

// MARK: - The first screen

/// "I'm a pilot" or "I'm a passenger": once, on a new install. (p2 A)
struct WhoFliesView: View {
    let onChoose: (DeviceUse) -> Void

    var body: some View {
        DoorPage {
            Image("AppIconImage")
                .resizable()
                .frame(width: 88, height: 88)
                .clipShape(RoundedRectangle(cornerRadius: 20))
                .accessibilityHidden(true)
            DoorTitle(title: L10n.Door.welcome, text: L10n.Door.howDoYouFly)
            VStack(spacing: 14) {
                choice(.pilot, icon: "airplane", L10n.Door.pilot, L10n.Door.pilotDetail)
                choice(.passenger, icon: "carseat.right.fill", L10n.Door.passenger, L10n.Door.passengerDetail)
            }
        } foot: { EmptyView() }
    }

    private func choice(_ use: DeviceUse, icon: String, _ title: String, _ detail: String) -> some View {
        Button { onChoose(use) } label: {
            HStack(spacing: 16) {
                Image(systemName: icon)
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundColor(.aviationGold)
                    .frame(width: 40)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.aero(.title3).weight(.bold)).foregroundColor(.primaryText)
                    Text(detail).font(.aero(.subheadline)).foregroundColor(.secondaryText)
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").foregroundColor(.dimText).accessibilityHidden(true)
            }
            .padding(18)
            .frame(maxWidth: .infinity, minHeight: 92)
            .background(RoundedRectangle(cornerRadius: 16).fill(Color.cardBackground))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.subtleOverlay(0.12), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("door.\(use.rawValue)")
    }
}

// MARK: - The notice

/// In place of the pilot's safety notice, whose four points are about someone who flies. (p3 A)
struct PassengerNoticeView: View {
    let onBack: () -> Void
    let onContinue: () -> Void

    var body: some View {
        DoorPage(onBack: onBack) {
            DoorIcon(name: "eye")
            DoorTitle(title: L10n.Door.noticeTitle, text: L10n.Door.noticeWhat)
            Text(L10n.Door.noticeSafety)
                .font(.aero(.body).weight(.semibold))
                .foregroundColor(.primaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 14).fill(Color.cardBackground))
        } foot: {
            DoorButton(title: L10n.Door.goOn, action: onContinue)
                .accessibilityIdentifier("door.continue")
        }
    }
}

// MARK: - A passenger's home

/// Pair with the pilot's device the first time; from then on, look for it. (p4 A)
struct JoinFlightView: View {
    @ObservedObject var manager: CompanionConnectivityManager
    @Environment(AppState.self) private var appState
    @State private var isPairing = false

    private enum Stage { case unavailable, pair, look, looking }

    private var stage: Stage {
        if !manager.isWiFiAwareSupported { return .unavailable }
        if manager.pairedDevices.isEmpty { return .pair }
        return appState.settings.enableCompanionMode ? .looking : .look
    }

    var body: some View {
        DoorPage {
            DoorIcon(name: stage == .unavailable ? "wifi.exclamationmark" : "airplane.departure")
            switch stage {
            case .unavailable:
                DoorTitle(title: L10n.Companion.wifiAwareUnavailable, text: L10n.Companion.wifiAwareRequirement)
            case .pair:
                DoorTitle(title: L10n.Door.join, text: L10n.Door.askThePilot)
            case .look:
                DoorTitle(title: L10n.Door.join, text: L10n.Door.lookAgain)
            case .looking:
                DoorTitle(title: L10n.Door.looking, text: L10n.Door.lookingHint)
                ProgressView().tint(.aviationGold).controlSize(.large)
            }
        } foot: {
            VStack(spacing: 10) {
                switch stage {
                case .pair:
                    DoorPicker(manager: manager).accessibilityIdentifier("door.pair")
                case .look:
                    DoorButton(title: L10n.Door.findDevice) { manager.followAsPassenger() }.accessibilityIdentifier("door.look")
                case .looking:
                    DoorButton(title: L10n.Door.anotherPilot, isQuiet: true) { isPairing = true }.accessibilityIdentifier("door.pairAnother")
                case .unavailable:
                    EmptyView()
                }
                IAmAPilotButton(manager: manager)
            }
        }
        .modifier(CompanionPairingCover(isPresented: $isPairing, manager: manager))
        .onChange(of: manager.pairedDevices.isEmpty) { _, isEmpty in
            guard !isEmpty, !isPairing else { return }   // the first pilot: paired from this page
            manager.endPairing()
            manager.followAsPassenger()
        }
        .onChange(of: isPairing) { _, shown in if !shown, !manager.pairedDevices.isEmpty { manager.followAsPassenger() } }
        .accessibilityIdentifier("door.join")
    }
}

/// Apple's picker on the page itself, for a device with no pilot yet: one tap less than through the pairing screen, which
/// stays for another pilot. The page keeps pairing mode for as long as it is there; with nothing paired nothing of ours
/// ran anyway.
private struct DoorPicker: View {
    let manager: CompanionConnectivityManager

    var body: some View {
        Group {
            #if canImport(DeviceDiscoveryUI)
            if #available(iOS 26.0, *) { CompanionPickerButton(look: .door).equatable() }
            #endif
        }
        .onAppear { manager.beginPairing() }
        .onDisappear { manager.endPairing() }
    }
}

/// To the pilot's safety notice and the onboarding, from wherever a passenger waits.
struct IAmAPilotButton: View {
    let manager: CompanionConnectivityManager
    @Environment(AppState.self) private var appState

    var body: some View {
        Button {
            manager.stopFollowingAsPassenger()
            withAnimation { appState.setDeviceUse(.pilot) }
        } label: {
            Text(L10n.Door.pilot)
                .font(.aero(.subheadline).weight(.medium))
                .foregroundColor(.secondaryText)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("door.iAmAPilot")
    }
}

// MARK: - The pages' parts

/// The words in the middle, the way on at the foot; scrolls when they don't fit.
private struct DoorPage<Content: View, Foot: View>: View {
    var onBack: (() -> Void)? = nil
    @ViewBuilder let content: Content
    @ViewBuilder let foot: Foot

    var body: some View {
        VStack(spacing: 0) {
            if let onBack {
                Button(action: onBack) {
                    Label(L10n.Button.back, systemImage: "chevron.left")
                        .font(.aero(.subheadline).weight(.medium))
                        .foregroundColor(.secondaryText)
                        .padding(.horizontal, 20)
                        .frame(minHeight: 44)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("door.back")
            }
            GeometryReader { proxy in
                ScrollView {
                    VStack(spacing: 24) { content }
                        .frame(maxWidth: 520)
                        .padding(.horizontal, 28)
                        .padding(.vertical, 20)
                        .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            foot
                .frame(maxWidth: 520)
                .padding(.horizontal, 28)
                .padding(.bottom, 20)
        }
        .background(Color.cockpitBackground.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}

private struct DoorIcon: View {
    let name: String

    var body: some View {
        Image(systemName: name)
            .font(.system(size: 40, weight: .semibold))
            .foregroundColor(.aviationGold)
            .frame(width: 88, height: 88)
            .background(RoundedRectangle(cornerRadius: 24).fill(Color.aviationGold.opacity(0.14)))
            .accessibilityHidden(true)
    }
}

private struct DoorTitle: View {
    let title: String
    let text: String

    var body: some View {
        VStack(spacing: 10) {
            Text(title).font(.aero(.title).weight(.bold)).foregroundColor(.primaryText)
            Text(text).font(.aero(.callout)).foregroundColor(.secondaryText)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct DoorButton: View {
    let title: String
    var isQuiet = false
    let action: () -> Void

    var body: some View {
        Button(action: action) { DoorButtonLabel(title: title, isQuiet: isQuiet) }
            .buttonStyle(.plain)
    }
}

/// The look alone, for Apple's picker, which is its own button.
struct DoorButtonLabel: View {
    let title: String
    var isQuiet = false

    var body: some View {
        Text(title)
            .font(.aero(.headline))
            .foregroundColor(isQuiet ? .primaryText : .onAccent)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(RoundedRectangle(cornerRadius: 14).fill(isQuiet ? Color.cardBackground : Color.aviationGold))
            .contentShape(Rectangle())
    }
}
