import SwiftUI

/// Settings sub-page for companion device mode configuration.
///
/// One switch says which side this device is on: "Follow Another Device", on by default on an iPhone and off
/// on an iPad. The side that runs the flight advertises, the side that follows browses. (6.12.0; the device
/// kind alone decided from v4.1)
struct CompanionSettingsView: View {
    @Environment(AppState.self) private var appState
    @EnvironmentObject var companionConnectivityManager: CompanionConnectivityManager

    @State private var enableCompanionMode: Bool = false
    @State private var isLoadingSettings: Bool = false
    @State private var showPairingSheet: Bool = false
    @State private var isScanning = false

    private let tint: Color = .aviationGold

    /// The side this device is on: runs the flight (advertises) or follows another device (browses).
    private var deviceRole: CompanionRole { companionConnectivityManager.deviceRole }

    var body: some View {
        SettingsPage {
            enableSection
            if companionConnectivityManager.isWiFiAwareSupported { followSection }
            // The paired devices whatever the toggle: pairing, pairing again and Forget need no link.
            // Shown only with Companion mode on, they were hard to reach on the iPhone, where turning it
            // on connects at once and the Companion screen takes over this page. (6.1.0)
            if enableCompanionMode || companionConnectivityManager.isWiFiAwareSupported {
                pairingSection
            }
            if enableCompanionMode {
                connectionSection
            }
            scanSection
            infoSection
            if appState.settings.developerMode {
                diagnosticsSection
            }
        }
        .navigationTitle(L10n.Companion.companionMode)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            loadSettings()
            companionConnectivityManager.autoConnectIfReady()   // opening the screen = user wants it on
        }
        .onChange(of: appState.settings) { loadSettings() }
        .onChange(of: enableCompanionMode) { _, on in
            guard !isLoadingSettings else { return }
            saveSettings()
            // Connect automatically when turned on; tear down when turned off. (v4.1 companion UX)
            if on { companionConnectivityManager.autoConnectIfReady() }
            else { companionConnectivityManager.disconnect() }
        }
        .modifier(CompanionPairingCover(isPresented: $showPairingSheet, manager: companionConnectivityManager))
        .fullScreenCover(isPresented: $isScanning) { PassengerScanner { companionConnectivityManager.join($0) } }
        // SEC-C40: a paired device asks to follow. Being paired is not enough — on a shared cockpit iPad
        // the pairing may belong to a previous user — so the person holding this one lets it in: for this
        // flight, or always when it is their own. (6.1.0; 6.12.0)
        .modifier(CompanionAskPresenter(manager: companionConnectivityManager))
    }

    // MARK: - Enable Section

    private var enableSection: some View {
        // When Wi-Fi Aware isn't available (iOS 17–25, or incompatible hardware), say so explicitly
        // instead of letting the user toggle into a silently inert configuration.
        let footer = companionConnectivityManager.isWiFiAwareSupported
            ? L10n.Companion.enableDescription
            : L10n.Companion.requiresIOS26
        return SettingsGroup(title: nil, tint: tint, footer: footer) {
            SettingsToggleRow(icon: "ipad.and.iphone", title: L10n.Companion.enableCompanionMode,
                              tint: tint, isOn: $enableCompanionMode)
        }
    }

    // MARK: - A friend's flight, by code (6.12.0)

    /// A pilot in the passenger's seat: the Camera app does it too, once iOS knows the address is the app's.
    private var scanSection: some View {
        SettingsGroup(title: nil, tint: tint, footer: L10n.PassengerCode.scanFooter) {
            SettingsButtonRow(icon: "qrcode.viewfinder", title: L10n.Door.scan, tint: tint, showsChevron: false,
                              action: { isScanning = true })
                .accessibilityIdentifier("companion.scan")
        }
    }

    // MARK: - Which side this device is on

    private var followSection: some View {
        SettingsGroup(title: nil, tint: tint, footer: L10n.Companion.followAnotherDeviceFooter) {
            SettingsToggleRow(icon: "arrow.left.arrow.right", title: L10n.Companion.followAnotherDevice, tint: tint,
                              isOn: Binding(get: { deviceRole == .viewer },
                                            set: { companionConnectivityManager.setFollowsAnotherDevice($0) }))
        }
    }

    // MARK: - Pairing Section

    private var pairingSection: some View {
        // The footer says what this device does and what to do on the other one.
        SettingsGroup(title: L10n.Companion.pairedDevices, tint: tint, footer: pairingGuidance) {
            if companionConnectivityManager.pairedDevices.isEmpty {
                SettingsValueRow(icon: "ipad.and.iphone", title: L10n.Companion.noPairedDevices,
                                 tint: tint, value: "")
            } else {
                ForEach(companionConnectivityManager.pairedDevices) { device in
                    pairedDeviceRow(device)
                }
            }

            SettingsButtonRow(icon: "plus.circle", title: L10n.Companion.pairNewDevice,
                              tint: tint, showsChevron: false,
                              action: { showPairingSheet = true })
                .disabled(!companionConnectivityManager.isWiFiAwareSupported)
        }
    }

    /// A paired device, with Forget, or Allow Again once forgotten (S9-09); for the pilot's own, Ask Each
    /// Flight (6.1.0); and for one whose question was closed, Answer (6.12.0).
    ///
    /// Single line: `name` and `pairingName` are usually identical, so showing both is redundant.
    /// Prefer whichever is present. (v4.1) Wi-Fi Aware has no API to undo a system pairing, so
    /// Forget is AéroCheck's own: the device stays paired to the system but this app will not
    /// connect to it (and drops it if it is connected now).
    private func pairedDeviceRow(_ device: CompanionPairedDevice) -> some View {
        let name = device.displayName ?? L10n.Companion.unknownDevice
        let forgotten = companionConnectivityManager.isForgotten(device)
        let alwaysAllowed = !forgotten && companionConnectivityManager.isAlwaysAllowed(device)
        let follower = forgotten ? nil : companionConnectivityManager.follower(device).map(CompanionListRow.init)
        return HStack(spacing: 10) {
            SettingsRowLabel(icon: forgotten ? "nosign" : "checkmark.circle.fill",
                             title: name,
                             subtitle: forgotten ? L10n.Companion.deviceForgotten
                                : alwaysAllowed ? L10n.Companion.ownStatus : follower?.status,
                             tint: forgotten ? .secondaryText : .aviationGreen,
                             titleColor: forgotten ? .secondaryText : .primaryText)
            if let follower, follower.access == .waiting {
                Button {
                    companionConnectivityManager.askAgain(about: follower.key)
                } label: {
                    Text(L10n.Companion.answer)
                        .font(.aero(.subheadline).weight(.semibold))
                        .foregroundColor(tint)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.Companion.answerAccessibility(name))
            }
            if alwaysAllowed {
                Button {
                    companionConnectivityManager.stopAlwaysAllowing(device)
                } label: {
                    Text(L10n.Companion.askEachFlight)
                        .font(.aero(.subheadline).weight(.semibold))
                        .foregroundColor(tint)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.Companion.askEachFlightAccessibility(name))
            }
            Button {
                if forgotten {
                    companionConnectivityManager.allowAgain(device)
                } else {
                    companionConnectivityManager.forget(device)
                }
            } label: {
                Text(forgotten ? L10n.Companion.allowDeviceAgain : L10n.Companion.forgetDevice)
                    .font(.aero(.subheadline).weight(.semibold))
                    .foregroundColor(forgotten ? tint : .aviationRed)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(forgotten ? L10n.Companion.allowDeviceAgainAccessibility(name)
                                          : L10n.Companion.forgetDeviceAccessibility(name))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    /// One-line guidance naming what this device does and what to do on the other one.
    private var pairingGuidance: String {
        deviceRole == .master ? L10n.Companion.pairingGuidanceMaster : L10n.Companion.pairingGuidanceViewer
    }

    // MARK: - Connection Section

    private var connectionSection: some View {
        SettingsGroup(title: L10n.Companion.connection, tint: tint) {
            switch companionConnectivityManager.connectionState {
            case .disconnected:
                disconnectedRow

            case .pairing:
                progressRow(L10n.Companion.pairing, color: .secondary)

            case .connecting:
                progressRow(L10n.Companion.connecting, color: .secondary)

            case .connected:
                connectedRow

            case .reconnecting:
                progressRow(L10n.Companion.reconnecting, color: .orange)
            }
        }
    }

    private func progressRow(_ text: String, color: Color) -> some View {
        HStack {
            ProgressView()
                .padding(.trailing, 8)
            Text(text)
                .foregroundColor(color)
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private var disconnectedRow: some View {
        Group {
            if companionConnectivityManager.hasPairedDevices {
                if deviceRole == .viewer {
                    SettingsButtonRow(icon: "link", title: L10n.Companion.connectToOtherDevice,
                                      tint: tint, showsChevron: false,
                                      action: { companionConnectivityManager.connectToPairedDevice() })
                } else {
                    SettingsButtonRow(icon: "antenna.radiowaves.left.and.right", title: L10n.Companion.startListening,
                                      tint: tint, showsChevron: false,
                                      action: { companionConnectivityManager.startListening() })
                }
            } else {
                SettingsValueRow(icon: "exclamationmark.circle", title: L10n.Companion.pairDeviceFirst,
                                 tint: tint, value: "")
            }
        }
    }

    private var connectedRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsRowLabel(icon: "checkmark.circle.fill",
                             title: L10n.Companion.connected,
                             subtitle: companionConnectivityManager.connectedDeviceName.map { String(format: L10n.Companion.connectedTo, $0) },
                             tint: .aviationGreen,
                             titleColor: .aviationGreen)
            Button(role: .destructive, action: {
                companionConnectivityManager.disconnect()
            }) {
                Text(L10n.Companion.disconnect)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    // MARK: - Info Section

    private var infoSection: some View {
        SettingsGroup(title: nil, tint: tint) {
            SettingsRowLabel(icon: "wifi", title: L10n.Companion.wifiAwareInfo, tint: tint)
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
            SettingsRowLabel(icon: "wifi.slash", title: L10n.Companion.noNetworkRequired, tint: tint)
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
        }
    }

    // MARK: - Diagnostics Section (developer mode)

    private var diagnosticsSection: some View {
        SettingsGroup(title: "\(L10n.Companion.diagnostics) · \(L10n.Tag.dev)", tint: tint,
                      footer: L10n.Companion.diagnosticsFooter) {
            SettingsValueRow(icon: "wifi", title: L10n.Companion.diagWifiAware, tint: tint,
                             value: companionConnectivityManager.isWiFiAwareSupported ? L10n.Companion.diagSupported : L10n.Companion.diagUnsupported)
            SettingsValueRow(icon: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone",
                             title: L10n.Companion.diagThisDevice, tint: tint,
                             value: deviceRoleDescription)
            SettingsValueRow(icon: "point.3.connected.trianglepath.dotted",
                             title: L10n.Companion.diagConnection, tint: tint,
                             value: connectionStateDescription)
            SettingsValueRow(icon: "ipad.and.iphone", title: L10n.Companion.pairedDevices, tint: tint,
                             value: "\(companionConnectivityManager.pairedDevices.count)")
            SettingsValueRow(icon: "number", title: L10n.Companion.diagService, tint: tint,
                             value: companionConnectivityManager.serviceName)

            eventLog

            SettingsButtonRow(icon: "doc.on.doc", title: L10n.Companion.diagCopy,
                              tint: tint, showsChevron: false,
                              action: copyDiagnostics)
        }
    }

    private var eventLog: some View {
        VStack(alignment: .leading, spacing: 4) {
            if companionConnectivityManager.diagnostics.isEmpty {
                Text(L10n.Companion.diagNoEvents)
                    .font(.aero(.caption))
                    .foregroundColor(.secondaryText)
            } else {
                ForEach(Array(companionConnectivityManager.diagnostics.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.aero(.caption2, design: .monospaced))
                        .foregroundColor(.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .lineLimit(2)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var deviceRoleDescription: String {
        deviceRole == .master ? L10n.Companion.diagRoleMaster : L10n.Companion.diagRoleViewer
    }

    private var connectionStateDescription: String {
        switch companionConnectivityManager.connectionState {
        case .disconnected: return L10n.Companion.disconnected
        case .pairing: return L10n.Companion.pairing
        case .connecting: return L10n.Companion.connecting
        case .connected: return L10n.Companion.connected
        case .reconnecting: return L10n.Companion.reconnecting
        }
    }

    private func copyDiagnostics() {
        let header = """
        AéroCheck companion diagnostics
        Wi-Fi Aware supported: \(companionConnectivityManager.isWiFiAwareSupported)
        This device: \(deviceRoleDescription)
        Connection: \(connectionStateDescription)
        Paired devices: \(companionConnectivityManager.pairedDevices.count)
        Service: \(companionConnectivityManager.serviceName)
        ---
        """
        UIPasteboard.general.string = header + "\n" + companionConnectivityManager.diagnostics.joined(separator: "\n")
    }

    // MARK: - Helpers

    private func loadSettings() {
        isLoadingSettings = true
        enableCompanionMode = appState.settings.enableCompanionMode
        isLoadingSettings = false
    }

    private func saveSettings() {
        appState.settings.enableCompanionMode = enableCompanionMode
        appState.saveSettings()
    }
}
