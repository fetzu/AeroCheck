import Combine
import CoreLocation
import SwiftUI

/// Another device's flight, on this one. (6.12.0: any iPhone or iPad, the pilot's own or a guest's)
/// - Over every page: the read band, as in the Cockpit (the strip, NEXT, NOW and NEXT's frequencies).
/// - The pages, with the Cockpit's picker: CHECKLIST on the ground, MAP once airborne, ROUTE; a pick holds until the
///   flight suggests another. CHECKLIST is the same hero and rows as the Cockpit's; MAP its chart, on this device's
///   own layers (`CompanionMapPage`); ROUTE its legs and radio (`CompanionNavScreen.swift`).
/// - At the foot of both, the Cockpit's four frames (`CompanionActBand`).
/// - A guest who looks has a passenger's screen instead (`PassengerScreen`), these pages one tap away.
///
/// While nothing is heard from the other device the whole screen says so: its age across the top, the page dimmed,
/// NOT SENT on what would send (UX11-15); the figures and the aircraft go on from this device's GPS if it has a fix
/// (`FollowedPosition`). With no flight to show, one plain screen says why (`CompanionNoFlight`).
///
/// Theming: the view renders in the other device's resolved day/sunlight/night cockpit theme (streamed in the
/// flight data), overriding this device's own so the two screens match. (companion v2)
struct CompanionFlightView: View {
    @EnvironmentObject var companionConnectivityManager: CompanionConnectivityManager
    /// This device's own GPS: what stands in for the stream's position over a lost link.
    @EnvironmentObject private var locationManager: LocationManager
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var pageChoice: CockpitPageChoice
    /// The position and the plan MAP reads.
    @StateObject private var followed = FollowedFlight()
    /// A guest who looks asked for the pilot's pages. (g2 A)
    @State private var showsPilotView = false
    @State private var showsSafetyNotice = false
    /// This screen started this device's GPS, and stops it.
    @State private var startedOwnGPS = false

    /// `initialPage`: a page picked from the start, as a tap would (the stack-budget test's ROUTE).
    init(initialPage: CockpitPage? = nil) {
        _pageChoice = State(initialValue: CockpitPageChoice(override: initialPage))
    }
    /// The hold on the COMPANION tag that leaves Companion mode, 0 to 1: the tag fills red from the left
    /// for as long as the hold takes, as END FLIGHT's button does, and empties if released early. (6.1.0)
    @State private var exitHoldProgress: CGFloat = 0
    @State private var showExitConfirm = false
    /// The moment the link's age was last judged at: moved only when the verdict changes, so the screen doesn't run
    /// again each second for the tick alone. (6.10.0)
    @State private var now = Date()
    /// NEXT's review of the items still open, as on the Cockpit. (v6.0 review, decision 2)
    @State private var openItemsReview: CompanionOpenItemsReview?
    @State private var showDeferredList = false
    /// The deferred check being run from the list, by phase. (v6.0 review, J1)
    @State private var runningCheck: Int?
    /// The phase list, the phase picked in it (jumped to once the list is gone, one sheet at a time), and the
    /// Cockpit's question about the checks it leaves. (6.12.0, t9)
    @State private var showPhaseList = false
    @State private var pendingJump: ChecklistPhase?
    @State private var jumpQuestion: JumpQuestion?
    /// ✓ DONE just sent for a memory check, offered back for six seconds as on the iPad (6.1); and a switch
    /// sent from NEXT (6.4.3). One undo at a time, as on the iPad.
    @State private var memoryUndo: NavUndoOffer?
    /// When NEXT last sent a switch: a second tap within the iPad's own second is the same tap.
    @State private var radioTapAt: Date?
    /// The check this phone's slot just sent the iPad to: CHECKLIST once the iPad is there with a list to
    /// run (`CompanionSlotFollow`). (6.3.0)
    @State private var following: CompanionSlotFollow.Pending?
    /// One for the app: a timer made in the view was made again at each of its passes. (6.10.0)
    private static let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private var flightData: CompanionFlightData? { companionConnectivityManager.lastReceivedData }
    private var flightPlan: CompanionFlightPlanSnapshot? { companionConnectivityManager.lastFlightPlanSnapshot }
    private var checklist: CompanionChecklistSnapshot? { companionConnectivityManager.lastReceivedChecklist }

    private var isFlightActive: Bool { flightData?.isFlightActive == true }
    private var isAirborne: Bool {
        guard let d = flightData else { return false }
        return d.lineUpTime != nil && d.landingTime == nil
    }
    private var isConnected: Bool { companionConnectivityManager.connectionState == .connected }

    // MARK: - What this follower may do

    /// As the last flight data said it: kept while the link is down, when the manager holds no link to ask.
    private var status: CompanionFollowedLink? { flightData.map(CompanionFollowedLink.init) }
    private var access: CompanionLinkStatus.Access {
        Self.shownAccess(status?.access ?? .waiting, needsSafetyNotice: appState.needsDisclaimerAcceptance)
    }
    /// The pilot lets a passenger's device do more than look, and the pilot's notice stands before it.
    private var mayWorkOnceAccepted: Bool { access != (status?.access ?? .waiting) }

    /// Working along is a pilot's: until the pilot's safety notice is accepted on this device, it looks.
    static func shownAccess(_ access: CompanionLinkStatus.Access, needsSafetyNotice: Bool) -> CompanionLinkStatus.Access {
        access.follows && needsSafetyNotice ? .look : access
    }
    /// The pilot's own device: the phase, the route and the radio too.
    private var isOwn: Bool { access == .own }
    /// A guest who looks, on the passenger's screen.
    private var isPassenger: Bool { access == .look && !showsPilotView }
    /// It may work the checklist, and the link takes it now.
    private var worksNow: Bool { (isOwn || access == .work) && !isLost }

    /// By when the data arrived on this device, not by the other's timestamp: the two clocks differ by a
    /// few seconds, and the banner came and went on a link that was fine. (6.2.0)
    private var isLost: Bool { isLost(at: now) }

    private func isLost(at moment: Date) -> Bool {
        CompanionLinkAge.isLost(connected: isConnected, receivedAt: companionConnectivityManager.lastReceivedDataAt,
                                now: moment)
    }

    /// The other device, as the screens name it.
    private var otherDevice: String { companionConnectivityManager.followedDeviceName ?? L10n.Companion.theOtherDevice }

    // MARK: - Theme parity (mirror the iPad's day/sunlight/night cockpit theme)

    private var themeMode: CockpitThemeMode {
        CockpitThemeMode(rawValue: flightData?.cockpitThemeMode ?? "day") ?? .day
    }
    private var theme: CockpitTheme { CockpitTheme.resolve(themeMode) }

    var body: some View {
        Group {
            if let turnedAway = companionConnectivityManager.turnedAway {
                CompanionTurnedAwayScreen(turnedAway: turnedAway,
                                          onAskAgain: { companionConnectivityManager.askToFollowAgain() },
                                          onClose: { companionConnectivityManager.closeTurnedAway() })
            } else if let record = companionConnectivityManager.passengerClosing {
                PassengerClosing(record: record) { companionConnectivityManager.dismissPassengerClosing() }
            } else {
                GeometryReader { geometry in
                    screen(isWide: CockpitLayout.make(width: geometry.size.width, height: geometry.size.height) == .wide)
                }
            }
        }
        .background(theme.background)
        // The landed card, as on the iPad, answered from here too. (6.1, M4)
        .overlay { landedCardOverlay }
        .preferredColorScheme(.dark)
        // Render the reused checklist hero/rows in the SAME theme as the iPad, not this device's theme.
        .environment(\.cockpitTheme, theme)
        .environment(\.isNightMode, themeMode == .night)
        .onReceive(Self.tick) { date in
            if isLost(at: date) != isLost { now = date }
            followSlotTap()
            updateFollowed()
        }
        .onChange(of: companionConnectivityManager.lastReceivedDataAt, initial: true) { updateFollowed() }
        .onChange(of: isLost) { _, lost in
            useOwnGPS(lost && isFlightActive)
            updateFollowed()
        }
        .onDisappear { useOwnGPS(false) }
        .onChange(of: suggestedPage) { pageChoice.suggestionChanged() }
        .onChange(of: checklist?.phaseRawValue) { followSlotTap() }
        .alert(L10n.Companion.exitConfirmTitle, isPresented: $showExitConfirm) {
            Button(L10n.Companion.exitConfirmLeave, role: .destructive) {
                companionConnectivityManager.switchToStandalone()
            }
            Button(L10n.Button.cancel, role: .cancel) { }
        } message: {
            Text(L10n.Companion.exitConfirmMessage)
        }
    }

    private func screen(isWide: Bool) -> some View {
        VStack(spacing: 0) {
            headerBar
                .overlay { if isLost && flightData != nil { linkBar } }
            if isFlightActive && isPassenger {
                SeparateView {
                    PassengerScreen(flight: followed, record: companionConnectivityManager.passengerRecord,
                                    data: flightData?.positioned(followed.position, ownFix: ownFix), snapshot: flightPlan,
                                    onPilotView: { showsPilotView = true },
                                    onWorkAlong: mayWorkOnceAccepted ? { showsSafetyNotice = true } : nil)
                }
            } else if isFlightActive && access.follows {
                SeparateView { readBand(isWide: isWide) }
                    .opacity(isLost && !isOnOwnGPS ? CompanionLinkAge.opacity : 1)
                pagePicker(isWide: isWide)
                SeparateView { pageContent(isWide: isWide) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // MAP dims itself: not while the aircraft on it is where this device's GPS says.
                    .opacity(isLost && page != .map ? CompanionLinkAge.opacity : 1)
                    .overlay(alignment: .bottom) {
                        if let offer = memoryUndo, !isLost {
                            NavUndoToast(offer: offer) { memoryUndo = nil }
                                .padding(.horizontal, 12)
                                .padding(.bottom, 8)
                        }
                    }
                SeparateView { actBand }
            } else {
                CompanionPlainScreen(reason: CompanionNoFlight(status: status, isConnected: isConnected),
                                     device: otherDevice)
                if isConnected, access == .waiting || access == .look {
                    PassengerMapOffer(route: [], here: ownFix?.coordinate, country: Locale.current.region?.identifier).padding(16)
                }
                if appState.deviceUse == .passenger { IAmAPilotButton(manager: companionConnectivityManager) }
            }
        }
        .modifier(CockpitMoreHost())
        .modifier(sheets)
        .fullScreenCover(isPresented: $showsSafetyNotice) {
            DisclaimerView(mode: .gate, onBack: { showsSafetyNotice = false }) {
                appState.acceptDisclaimer()
                showsSafetyNotice = false
            }
        }
    }

    /// The age of what is shown, over the header. (UX11-15)
    private var linkBar: some View {
        CompanionLinkBar(receivedAt: companionConnectivityManager.lastReceivedDataAt,
                         lookingFor: isConnected ? nil : otherDevice, isOnOwnGPS: isOnOwnGPS,
                         // A passenger's device has nothing of its own to go back to: it goes on looking.
                         onStandalone: isConnected || appState.deviceUse == .passenger ? nil : { companionConnectivityManager.switchToStandalone() })
    }

    // MARK: - The pages

    private var suggestedPage: CockpitPage { isAirborne ? .map : .checklist }
    private var page: CockpitPage { pageChoice.page(suggested: suggestedPage) }

    /// A page picked by the pilot: the picker, the read band's lines, the slot's "open the list".
    private func pick(_ page: CockpitPage) { pageChoice.pick(page, suggested: suggestedPage) }

    private func pagePicker(isWide: Bool) -> some View {
        let selection = Binding(get: { page }, set: { pick($0) })
        return Group {
            if isWide {
                CockpitPagePicker(selection: selection)
            } else {
                // The words alone where the icons don't fit, as in the Cockpit.
                ViewThatFits(in: .horizontal) {
                    CockpitPagePicker(selection: selection, fillsWidth: true)
                    CockpitPagePicker(selection: selection, fillsWidth: true, showsIcons: false)
                }
            }
        }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, isWide ? 16 : 12)
            .padding(.top, isWide ? ReadBandMetrics.blockGap : 6)
            .padding(.bottom, 6)
    }

    @ViewBuilder
    private func pageContent(isWide: Bool) -> some View {
        // The lists' own 12 pt, to the Cockpit's 16 on an iPad; the chart goes edge to edge.
        switch page {
        case .checklist:
            checklistPage.padding(.horizontal, isWide ? 4 : 0)
        case .map:
            CompanionMapPage(flight: followed, layout: isWide ? .wide : .narrow)
        case .route:
            CompanionNavPage(flightData: flightData, snapshot: flightPlan, isWide: isWide)
                .padding(.horizontal, isWide ? 4 : 0)
        }
    }

    /// The Cockpit's read band on an iPad, whole; the phone's own, with the turn arrow and NOW beside NEXT.
    @ViewBuilder
    private func readBand(isWide: Bool) -> some View {
        // The figures as this device can still say them. (t8)
        let shown = flightData?.positioned(followed.position, ownFix: ownFix)
        let nav = CompanionNav(flightData: shown, snapshot: flightPlan)
        let frequencies = isOnOwnGPS ? CompanionLinkAge.opacity : 1
        let onNextTap: (() -> Void)? = flightData?.radioSwitch == true && isOwn && !isLost ? { switchRadio() } : nil
        if isWide {
            CockpitReadRows(layout: .wide, strip: StripReading(companion: shown, isBlank: isLost && !isOnOwnGPS), next: NextFigures(companion: nav),
                            now: flightData?.nowFrequency.map { PhaseFrequency(companion: $0, role: .current) },
                            nextFrequency: flightData?.nextFrequency.map { PhaseFrequency(companion: $0, role: .next) },
                            onShowRoute: { pick(.route) }, onNextTap: onNextTap, frequenciesOpacity: frequencies)
                .padding(.top, 4)
        } else {
            CompanionReadBand(flightData: shown, nav: nav, onShowNav: { pick(.route) }, onNextTap: onNextTap,
                              frequenciesOpacity: frequencies)
        }
    }

    // MARK: - Whose position (t8)

    /// This device's last fix. The latest, not the pipeline's: that one takes fixes 5 m apart, and a slow taxi would
    /// look like no fix.
    private var ownFix: CLLocation? { locationManager.latestFix ?? locationManager.currentLocation }
    private var isOnOwnGPS: Bool { isLost && followed.position == .thisDevice }

    private func updateFollowed() {
        guard isFlightActive, access.follows else { return }
        followed.update(data: flightData, receivedAt: companionConnectivityManager.lastReceivedDataAt,
                        snapshot: flightPlan, isLost: isLost, ownFix: ownFix)
    }

    /// This device's GPS runs while the link is lost, where it is allowed already, and no longer: a guest's battery
    /// pays for nothing else.
    private func useOwnGPS(_ on: Bool) {
        guard on != startedOwnGPS else { return }
        startedOwnGPS = on
        if on { locationManager.startLocationUpdatesIfAllowed() } else { locationManager.stopLocationUpdates() }
    }

    private var actBand: some View {
        CompanionActBand(
            page: page, nav: CompanionNav(flightData: flightData, snapshot: flightPlan), flightData: flightData,
            snapshot: flightPlan, checklist: checklist, checkSlot: checkSlot, access: access, isLost: isLost,
            actions: CompanionBandActions(
                checkSlot: tapCheckSlot,
                check: { if let checklist { companionConnectivityManager.sendCommand(Self.checkCommand(for: checklist)) } },
                deferItem: { if let checklist { companionConnectivityManager.sendCommand(Self.deferCommand(for: checklist)) } },
                memoryDone: {
                    guard let checklist else { return }
                    confirmMemoryCheck(checklist, phaseRawValue: checklist.phaseRawValue,
                                       andNext: checklist.memoryCheckNextRawValue != nil)
                },
                next: { if let checklist { requestNextPhase(checklist) } },
                showDeferred: checklist.map(opensDeferredList) == true ? { showDeferredList = true } : nil),
            onPassengerView: { showsPilotView = false })
    }

    // MARK: - The sheets

    private var sheets: CompanionSheets {
        CompanionSheets(
            openItemsReview: $openItemsReview, showDeferredList: $showDeferredList, showPhaseList: $showPhaseList,
            jumpQuestion: $jumpQuestion,
            onContinue: { review in
                openItemsReview = nil
                goToNextPhase(from: review.phase)
            },
            deferred: { AnyView(deferredSheet) },
            onDeferredClosed: { runningCheck = nil },
            phaseList: { AnyView(phaseList) },
            onPhaseListClosed: {
                if let target = pendingJump { requestJump(to: target) }
                pendingJump = nil
            },
            onJump: { question, answer in
                jumpQuestion = nil
                jump(to: question.target, answer: answer)
            },
            theme: theme, cover: CompanionSheetCover(isLost: isLost, receivedAt: companionConnectivityManager.lastReceivedDataAt))
    }

    // MARK: - Going to another check (t9)

    /// NEXT, bound to the check it was tapped in; as an older device takes it.
    private func goToNextPhase(from phase: ChecklistPhase) {
        companionConnectivityManager.sendCommand(checklist?.phaseList == nil ? .nextChecklistPhase
                                                 : .nextPhase(phaseRawValue: phase.rawValue))
    }

    /// A pick in the phase list. Past the Cockpit's threshold the checks it leaves are asked about first.
    private func requestJump(to target: ChecklistPhase) {
        guard let checklist else { return }
        if checklist.phaseList == nil {
            // Before 6.12.0: only the neighbours are offered, each its own command.
            companionConnectivityManager.sendCommand(target.rawValue > checklist.phaseRawValue
                                                     ? .nextChecklistPhase : .previousChecklistPhase)
        } else if let question = CompanionJump.question(to: target, in: checklist) {
            jumpQuestion = question
        } else {
            jump(to: target, answer: .none)
        }
    }

    private func jump(to target: ChecklistPhase, answer: CompanionJump.Answer) {
        companionConnectivityManager.sendCommand(.jumpToPhase(phaseRawValue: target.rawValue, openItems: answer.rawValue))
    }

    @ViewBuilder
    private var phaseList: some View {
        if let checklist, let current = ChecklistPhase(rawValue: checklist.phaseRawValue) {
            let list = checklist.phaseList
            let circuits = flightData?.isCircuitMode == true
            PhaseList(
                current: current, circuits: circuits,
                status: { phase in
                    guard let list, list.statuses.indices.contains(phase.rawValue) else { return .notStarted }
                    return PhaseCompletionStatus(rawValue: list.statuses[phase.rawValue]) ?? .notStarted
                },
                isEnabled: { CompanionJump.isOffered($0, from: current, circuits: circuits, isOlder: list == nil) },
                onSelect: { phase in
                    pendingJump = phase
                    showPhaseList = false
                },
                onClose: { showPhaseList = false })
        }
    }

    /// How long the COMPANION tag is held to leave Companion mode.
    private static let exitHoldDuration: TimeInterval = 1.0

    // MARK: - Header

    private var headerBar: some View {
        HStack(alignment: .top) {
            HStack(spacing: 7) {
                // GUEST on a friend's device: what it may do is the pilot's to say.
                // On a passenger's device before the answer too: the other word means nothing to them.
                Text(access.isGuest || (appState.deviceUse == .passenger && access != .own) ? L10n.Companion.guestTag : "COMPANION")
                    .font(.aero(size: CockpitType.label, weight: .bold, design: .monospaced))
                    .foregroundColor(theme.actionText)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background {
                        theme.action
                            .overlay(alignment: .leading) {
                                GeometryReader { geo in
                                    theme.danger.frame(width: geo.size.width * exitHoldProgress)
                                }
                            }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 3))
                    .onLongPressGesture(minimumDuration: Self.exitHoldDuration, pressing: { pressing in
                        if reduceMotion {
                            exitHoldProgress = pressing ? 1 : 0   // no sweep; the hold is still required (UX-18)
                        } else {
                            withAnimation(.linear(duration: pressing ? Self.exitHoldDuration : 0.2)) {
                                exitHoldProgress = pressing ? 1 : 0
                            }
                        }
                    }, perform: {
                        exitHoldProgress = 0
                        showExitConfirm = true
                    })
                    .accessibilityLabel(L10n.Companion.companionMode)
                    .accessibilityHint(L10n.Companion.holdToExit)

                Text(flightData.flatMap { $0.aircraftRegistration.isEmpty ? nil : $0.aircraftRegistration } ?? "---")
                    .font(.aero(size: CockpitType.label, weight: .bold, design: .monospaced))
                    .foregroundColor(theme.textPrimary)
                    .opacity(access.follows && !isPassenger ? 1 : 0)   // nothing of the flight before the pilot's yes
                    .accessibilityHidden(!access.follows || isPassenger)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 5) {
                if !isPassenger {
                    gpsChip
                        .opacity(access.follows ? 1 : 0)
                        .accessibilityHidden(!access.follows)
                }
                connectionStatusRow
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        // A passenger's has one line: the link's bar over it still needs the room of two.
        .frame(minHeight: 54, alignment: .top)
        .background(theme.background.opacity(0.95))
    }

    /// Connection status using the app's StatusIndicator design language + the connected device name.
    private var connectionStatusRow: some View {
        HStack(spacing: 5) {
            // The line keeps its height without a name (the iPad ended the link): the header lost 13 pt
            // and the switch under it moved up. (6.1.0)
            Text(companionConnectivityManager.connectedDeviceName ?? " ")
                .font(.aero(size: CockpitType.label)).foregroundColor(theme.textSecondary).lineLimit(1)
            StatusIndicator(connectionStatus, size: 8)
        }
    }

    private var connectionStatus: StatusIndicator.Status {
        switch companionConnectivityManager.connectionState {
        case .connected: return .active
        case .connecting, .reconnecting, .pairing: return .warning
        case .disconnected: return .error
        }
    }

    /// The flight's GPS and its signal; "this device" when the other one flies on this one's position.
    /// (companion v2 — GPS clarity; no kind named since 6.12.0, when either can be an iPad)
    private var gpsChip: some View {
        HStack(spacing: 5) {
            Text("GPS").font(.aero(size: CockpitType.label, weight: .medium, design: .monospaced)).foregroundColor(theme.textSecondary)
            if flightData?.gpsSource == "peer" {
                Text(L10n.Companion.thisDevice).font(.aero(size: CockpitType.label)).foregroundColor(theme.textPrimary)
            }
            Circle().fill(gpsColor).frame(width: 10, height: 10)
        }
        // Merge the fragments so VoiceOver reads "GPS <source>" as one element instead of three. (v4.1.0)
        .accessibilityElement(children: .combine)
        // Signal quality was an 8 pt COLOURED DOT and nothing else — invisible to VoiceOver, and
        // green/amber/red is the worst possible palette for a colour vision deficiency. Speak it.
        // (UX-10)
        .accessibilityValue(gpsQualityLabel)
    }

    /// Spoken counterpart to `gpsColor`. Same four states, in words.
    private var gpsQualityLabel: String {
        switch flightData?.gpsSignalStatus {
        case "good":     return L10n.Accessibility.gpsGood
        case "degraded": return L10n.Accessibility.gpsDegraded
        case "lost":     return L10n.Accessibility.gpsLost
        default:         return L10n.Accessibility.gpsUnknown
        }
    }

    private var gpsColor: Color {
        switch flightData?.gpsSignalStatus {
        // The theme's tokens, which follow day, night and sunlight; the fixed colours stayed at full
        // brightness at night. (v6.0 review)
        case "good": return theme.onTarget
        case "degraded": return theme.warning
        case "lost": return theme.danger
        default: return .gray
        }
    }

    // MARK: - The radio (6.4.3)

    /// NEXT tapped: the iPad switches to it (a LISTEN heard) if its NEXT is still that frequency, and the
    /// switch is offered back here for six seconds, as the iPad offers it there.
    private func switchRadio() {
        guard let next = flightData?.nextFrequency else { return }
        let tapped = Date()
        if let last = radioTapAt, tapped.timeIntervalSince(last) < CockpitRadio.doubleTapInterval { return }
        radioTapAt = tapped
        let frequency = next.frequency
        companionConnectivityManager.sendCommand(.switchRadio(frequency: frequency))
        let message = next.listen == true ? L10n.Read.heard(next.station) : L10n.Read.switched(next.station)
        memoryUndo = NavUndoOffer(message: message) {
            companionConnectivityManager.sendCommand(.undoRadioSwitch(frequency: frequency))
        }
    }

    // MARK: - The check slot

    /// The iPad's check slot, from its snapshot: the same name, line and colour, and its tap sent back.
    /// Only from an iPad that sends it; its room kept otherwise, as on the Cockpit.
    private var checkSlot: CheckSlot? {
        guard let cl = checklist, cl.supportsFlightCues, let data = cl.checkSlotData else { return nil }
        return try? JSONDecoder().decode(CheckSlot.self, from: data)
    }

    /// The slot's tap: CHECKLIST is this device's own page; everything else is the iPad's, sent there. A
    /// confirmation is offered back for six seconds, as on the iPad.
    private func tapCheckSlot(_ slot: CheckSlot) {
        if slot.action == .showChecklist {
            pick(.checklist)
            return
        }
        companionConnectivityManager.sendCommand(.checkSlotTap(phaseRawValue: slot.phase.rawValue,
                                                               action: slot.action.rawValue))
        if let target = CompanionSlotFollow.target(of: slot) { following = .init(phase: target, since: Date()) }
        if slot.action == .confirmFromMemory || slot.action == .advanceAndConfirm {
            let raw = slot.phase.rawValue
            memoryUndo = NavUndoOffer(message: L10n.Cockpit.doneFromMemoryToast(slot.phase.shortTitle), style: .outlined) {
                companionConnectivityManager.sendCommand(.undoMemoryCheck(phaseRawValue: raw))
            }
        }
    }

    /// The phone following its own slot's tap: CHECKLIST once the iPad shows the check it was sent to,
    /// with a list to run. A tap the iPad dropped, or a check it doesn't open, leaves the page as it is.
    private func followSlotTap() {
        guard let pending = following else { return }
        switch CompanionSlotFollow.outcome(of: pending, phaseRawValue: checklist?.phaseRawValue,
                                           slot: checkSlot, now: Date()) {
        case .wait:
            return
        case .showChecklist:
            following = nil
            pick(.checklist)
        case .stop:
            following = nil
        }
    }

    /// The landed card over the phone's screen while it is up on the iPad; an answer from here is the
    /// iPad's. The backdrop ignores taps, as there.
    @ViewBuilder
    private var landedCardOverlay: some View {
        if let cl = checklist, cl.supportsFlightCues, let card = cl.landedCard {
            ZStack {
                Color.black.opacity(0.5).ignoresSafeArea()
                LandedCardView(aerodrome: card.aerodrome, time: formattedTime(card.touchdown),
                               landingCheckSettled: card.landingCheckSettled) { answer in
                    companionConnectivityManager.sendCommand(.answerLandedCard(cardId: card.id, answer: answer.rawValue))
                }
                .modifier(CompanionSheetCover(isLost: isLost, receivedAt: companionConnectivityManager.lastReceivedDataAt))
            }
        }
    }

    /// An angle folded into -180…180°: the next line's turn arrow (`CompanionNav.next`). In one step: the
    /// `while rel > 180 { rel -= 360 }` it replaces
    /// never ended on a course of 1e300 from the master (subtracting 360 changes nothing at that
    /// magnitude), freezing the phone. The wire bounds the course now; this holds without them.
    static func signedAngle(_ degrees: Double) -> Double {
        guard degrees.isFinite else { return 0 }
        var r = degrees.truncatingRemainder(dividingBy: 360)
        if r > 180 { r -= 360 } else if r < -180 { r += 360 }
        return r
    }

    // MARK: - CHECKLIST
    //
    // The Cockpit's checklist, driven over the link: the list at the Cockpit's scale, a tap on it checking the
    // current item as on the phone (I2), and the deferred list. CHECK, DEFER and NEXT are the act band's. Every
    // action is the other device's own, sent as a command; it stays the source of truth and its snapshot redraws
    // this. (v6.0 review, decision 2; 6.12.0)

    /// ✓ DONE: the iPad records it, and this screen offers it back for six seconds. `andNext`: the same
    /// tap goes on to the next check, as on the iPad's checklist page, and UNDO takes both back. (6.1)
    private func confirmMemoryCheck(_ cl: CompanionChecklistSnapshot, phaseRawValue: Int, andNext: Bool = false) {
        companionConnectivityManager.sendCommand(andNext ? .confirmMemoryCheckAndNext(phaseRawValue: phaseRawValue)
                                                         : .confirmMemoryCheck(phaseRawValue: phaseRawValue))
        let title = ChecklistPhase(rawValue: phaseRawValue)?.shortTitle ?? cl.phaseTitle
        memoryUndo = NavUndoOffer(message: L10n.Cockpit.doneFromMemoryToast(title), style: .outlined) {
            companionConnectivityManager.sendCommand(.undoMemoryCheck(phaseRawValue: phaseRawValue))
        }
    }

    private var checklistPage: some View {
        Group {
            if let cl = checklist {
                VStack(spacing: 0) {
                    checklistPhaseHeader(cl)
                    if cl.deferredItemCount > 0 || !cl.deferredChecks.isEmpty {
                        deferredItemsEntry(cl)
                    }
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(cl.items.enumerated()), id: \.element.id) { index, item in
                                    checklistRow(cl, index: index, item: item).id(index)
                                }
                                // Hidden (memorizable) content placeholder, mirroring the iPad. Hold to
                                // reveal — reveals on BOTH devices. (item 1c)
                                if cl.hiddenItemCount > 0 {
                                    hiddenContentPlaceholder(count: cl.hiddenItemCount)
                                }
                                if let completion = phaseCompletionText(cl), !completion.isEmpty {
                                    Rectangle().fill(theme.panelStroke).frame(height: 1).padding(.vertical, 12)
                                    HStack { Spacer()
                                        Text(completion).font(.aero(size: CockpitType.label, weight: .bold, design: .monospaced)).foregroundColor(theme.onTarget)
                                        Spacer() }
                                }
                            }
                            .padding(.horizontal, 12).padding(.vertical, 8)
                        }
                        .onChange(of: cl.highlightedIndex) { _, idx in
                            withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(idx, anchor: UnitPoint(x: 0.5, y: 0.12)) } // (UX-18)
                        }
                        // And on arriving in this mode, so the current item isn't left under the thumb bar.
                        .onAppear { proxy.scrollTo(cl.highlightedIndex, anchor: UnitPoint(x: 0.5, y: 0.12)) }
                    }
                    // A tap on the list checks the highlighted item, as on the phone Cockpit (I2).
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if worksNow && CompanionCheckStage(cl) == .open {
                            companionConnectivityManager.sendCommand(Self.checkCommand(for: cl))
                        }
                    }
                    if cl.shownByPro {
                        Text(L10n.Companion.shownByPro(flightData?.aircraftRegistration ?? ""))
                            .font(.aero(size: CockpitType.label)).foregroundColor(theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14).padding(.vertical, 6)
                            .accessibilityIdentifier("companion.shownByPro")
                    }
                }
            } else {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "checklist").font(.aero(size: 40)).foregroundColor(theme.textSecondary)
                    Text(L10n.Companion.checklistUnavailable).font(.aero(size: CockpitType.label)).foregroundColor(theme.textSecondary)
                        .multilineTextAlignment(.center).padding(.horizontal, 30)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    /// The phase, and how far its list is: on the pilot's own device a button to the phase list, as the Cockpit's
    /// title is. The arrows that were beside it went a phase back or on without the Cockpit's question. (t9, 6.12.0)
    private func checklistPhaseHeader(_ cl: CompanionChecklistSnapshot) -> some View {
        Button { showPhaseList = true } label: {
            HStack(spacing: 8) {
                Text(cl.phaseTitle).font(.aero(size: CockpitType.label, weight: .bold)).foregroundColor(theme.textPrimary)
                    .textCase(.uppercase).lineLimit(1).minimumScaleFactor(0.7)
                Spacer(minLength: 8)
                if cl.visibleCount > 0 {
                    Text("\(min(cl.completedCount, cl.visibleCount)) / \(cl.visibleCount)")
                        .font(.aero(size: CockpitType.label, design: .monospaced)).foregroundColor(theme.textSecondary)
                }
                if isOwn {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.aero(size: CockpitType.label, weight: .semibold))
                        .foregroundColor(theme.action)
                }
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: CockpitTarget.control)
            .background(Capsule().fill(theme.textPrimary.opacity(isOwn ? 0.10 : 0.04)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(isOwn && !isLost)
        .accessibilityElement(children: .combine)
        .accessibilityRemoveTraits(isOwn ? [] : .isButton)
        .accessibilityHint(isOwn ? L10n.Sheet.selectPhase : "")
        .accessibilityIdentifier("companion.phase")
        .padding(.horizontal, 12).padding(.vertical, 4)
    }

    @ViewBuilder
    private func checklistRow(_ cl: CompanionChecklistSnapshot, index: Int, item: CompanionChecklistItem) -> some View {
        let isDeferred = index < cl.highlightedIndex && cl.deferredItemIds.contains(item.id)
        if index < cl.highlightedIndex && !item.isHeader && cl.supportsDefer && worksNow {
            // A tap on a checked row reopens that item alone; on an open one, checks it. As on the
            // iPad, and over the list's own tap, which checks the current item. (v6.0 review, K-C)
            Button {
                companionConnectivityManager.sendCommand(.toggleChecklistItem(phaseRawValue: cl.phaseRawValue, itemId: item.id))
            } label: {
                ChecklistItemRow(
                    item: ChecklistItem(challenge: item.challenge, response: item.response, isHeader: item.isHeader),
                    showSeparator: index < cl.items.count - 1,
                    isHighlighted: false,
                    isCompleted: !isDeferred,
                    isDeferred: isDeferred
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(isDeferred ? L10n.Cockpit.checkAgainHint : L10n.Cockpit.reopenHint)
        } else if index == cl.highlightedIndex {
            CockpitHeroChecklistItem(
                challenge: item.challenge,
                response: item.response,
                progressText: "\(index + 1) / \(cl.items.count)",
                showAdvanceHint: false
            ).padding(.vertical, 4)
        } else {
            // Passed over with DEFER on the iPad: drawn deferred, as there, not ticked as done.
            // (v6.0 review, B2)
            ChecklistItemRow(
                item: ChecklistItem(challenge: item.challenge, response: item.response, isHeader: item.isHeader),
                showSeparator: index < cl.items.count - 1,
                isHighlighted: false,
                isCompleted: index < cl.highlightedIndex && !isDeferred,
                isDeferred: isDeferred
            )
        }
    }

    /// The Cockpit's deferred-items row. It opens the list when the iPad sent it (a viewer entitled to
    /// the text); otherwise it only says how many, as the list would have nothing to show.
    private func opensDeferredList(_ cl: CompanionChecklistSnapshot) -> Bool {
        worksNow && cl.supportsDefer && (!cl.deferredGroups.isEmpty || cl.deferredChecks.contains { !$0.items.isEmpty }
                                         || (cl.supportsMemoryConfirm && cl.deferredChecks.contains { $0.fromMemory }))
    }

    @ViewBuilder
    private func deferredItemsEntry(_ cl: CompanionChecklistSnapshot) -> some View {
        if opensDeferredList(cl) {
            DeferredItemsChip(checks: cl.deferredChecks.count, count: cl.deferredItemCount) { showDeferredList = true }
                .padding(.horizontal, 12).padding(.bottom, 4)
        } else {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text(L10n.Deferred.summary(checks: cl.deferredChecks.count, items: cl.deferredItemCount))
                Spacer(minLength: 0)
            }
            .font(.aero(size: CockpitType.label, weight: .semibold))
            .foregroundColor(theme.warning)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: CockpitTarget.control)
            .background(RoundedRectangle(cornerRadius: 12).fill(theme.warning.opacity(0.12)))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(theme.warning.opacity(0.6), lineWidth: 1))
            .padding(.horizontal, 12).padding(.bottom, 4)
            .accessibilityElement(children: .combine)
        }
    }

    /// The iPad's deferred list, or the check being run from it, from the snapshot. Every action is
    /// sent; the next snapshot redraws this. (v6.0 review, decision 2 and J1)
    @ViewBuilder
    private var deferredSheet: some View {
        let checks = checklist?.deferredChecks ?? []
        if let raw = runningCheck, let check = checks.first(where: { $0.phaseRawValue == raw }), !check.items.isEmpty {
            DeferredCheckRunView(
                title: check.phaseTitle,
                backTitle: checklist.flatMap { ChecklistPhase(rawValue: $0.phaseRawValue)?.shortTitle } ?? "",
                rows: check.items.map { .init(id: $0.id, item: ChecklistItem(challenge: $0.challenge, response: $0.response, isHeader: $0.isHeader)) },
                highlightedIndex: check.highlightedIndex,
                deferredIds: Set(check.deferredItemIds),
                onCheck: { companionConnectivityManager.sendCommand(.checkInDeferredCheck(phaseRawValue: raw)) },
                onDefer: { companionConnectivityManager.sendCommand(.deferInDeferredCheck(phaseRawValue: raw)) },
                onBack: { runningCheck = nil })
        } else {
            let confirmsFromMemory = checklist?.supportsMemoryConfirm == true
            DeferredItemsList(
                checks: checks.filter { !$0.items.isEmpty || ($0.fromMemory && confirmsFromMemory) }.map {
                    .init(phaseRawValue: $0.phaseRawValue, title: $0.phaseTitle, remaining: $0.remaining, total: $0.total,
                          fromMemory: $0.fromMemory && confirmsFromMemory)
                },
                groups: deferredListGroups,
                onRun: { runningCheck = $0 },
                onConfirmFromMemory: { raw in
                    companionConnectivityManager.sendCommand(.confirmMemoryCheck(phaseRawValue: raw))
                },
                onCheck: { id, phaseRawValue in
                    companionConnectivityManager.sendCommand(.checkDeferredItem(phaseRawValue: phaseRawValue, itemId: id))
                },
                onClose: { showDeferredList = false })
        }
    }

    private var deferredListGroups: [DeferredItemsList.Group] {
        (checklist?.deferredGroups ?? []).map { group in
            DeferredItemsList.Group(
                phaseRawValue: group.phaseRawValue, title: group.phaseTitle,
                items: group.items.map { .init(id: $0.id, item: ChecklistItem(challenge: $0.challenge, response: $0.response)) })
        }
    }

    /// NEXT: with items still open, list them before leaving the phase, as the iPad does (v6.0 · B2).
    /// A viewer without the items' text gets the count.
    private func requestNextPhase(_ cl: CompanionChecklistSnapshot) {
        // A memory check not confirmed: reviewed, then deferred whole by the iPad, as there. (6.1)
        guard let phase = ChecklistPhase(rawValue: cl.phaseRawValue) else { return }
        if CompanionCheckStage(cl) == .memory {
            openItemsReview = CompanionOpenItemsReview(phase: phase, items: [], count: 0, memoryCheck: true)
            return
        }
        guard cl.openItemCount > 0 else {
            goToNextPhase(from: phase)
            return
        }
        let open = cl.items.enumerated()
            .filter { $0.offset >= cl.highlightedIndex && !$0.element.isHeader }
            .map { ChecklistItem(challenge: $0.element.challenge, response: $0.element.response) }
        openItemsReview = CompanionOpenItemsReview(phase: phase, items: open, count: cl.openItemCount)
    }

    /// "Hidden Checklist Content" placeholder — matches the iPad's learning-mode indicator. Hold to
    /// reveal; the reveal command flips the master's reveal state, which streams the items to BOTH.
    private func hiddenContentPlaceholder(count: Int) -> some View {
        VStack(spacing: 8) {
            Rectangle().fill(theme.warning.opacity(0.3)).frame(height: 1).padding(.top, 12)
            HStack(spacing: 10) {
                Image(systemName: "eye.slash.fill").font(.aero(size: CockpitType.row)).foregroundColor(theme.warning)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.ChecklistAction.hiddenItemsTitle)
                        .font(.aero(size: CockpitType.label, weight: .bold)).foregroundColor(theme.warning)
                    Text(L10n.ChecklistAction.hiddenItemsCount(count, count == 1 ? "" : "s"))
                        .font(.aero(size: CockpitType.label)).foregroundColor(theme.textSecondary)
                }
                Spacer()
                if worksNow {
                    Text(L10n.Companion.holdToReveal).font(.aero(size: CockpitType.label, weight: .medium)).foregroundColor(theme.textDim)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 12)
            .frame(minHeight: CockpitTarget.control)
            .background(
                RoundedRectangle(cornerRadius: 8).fill(theme.warning.opacity(0.1))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(theme.warning.opacity(0.3), lineWidth: 1))
            )
            .onLongPressGesture(minimumDuration: 0.4) {
                guard worksNow else { return }
                let generator = UIImpactFeedbackGenerator(style: .medium)
                generator.impactOccurred()
                companionConnectivityManager.sendCommand(.revealHiddenItems)
            }
        }
    }

    private func phaseCompletionText(_ cl: CompanionChecklistSnapshot) -> String? {
        guard cl.completedCount >= cl.visibleCount, cl.visibleCount > 0,
              let phase = ChecklistPhase(rawValue: cl.phaseRawValue) else { return nil }
        return phase.completionText
    }

    // MARK: - Formatting

    private func formattedTime(_ date: Date?) -> String {
        CompanionClock.text(date, utc: flightData?.alwaysUseUTC == true)
    }
}

/// What NEXT's review lists on the viewer.
struct CompanionOpenItemsReview: Identifiable {
    let phase: ChecklistPhase
    let items: [ChecklistItem]
    let count: Int
    /// A memory check left unconfirmed. (6.1)
    var memoryCheck: Bool = false
    var id: Int { phase.rawValue }
}

/// The sheets of the follower's screen, off a body that is long enough for the compiler. Each is dimmed, with the
/// age over it, while the link is lost. (6.12.0)
private struct CompanionSheets: ViewModifier {
    @Binding var openItemsReview: CompanionOpenItemsReview?
    @Binding var showDeferredList: Bool
    @Binding var showPhaseList: Bool
    @Binding var jumpQuestion: JumpQuestion?
    let onContinue: (CompanionOpenItemsReview) -> Void
    let deferred: () -> AnyView
    let onDeferredClosed: () -> Void
    let phaseList: () -> AnyView
    let onPhaseListClosed: () -> Void
    let onJump: (JumpQuestion, CompanionJump.Answer) -> Void
    let theme: CockpitTheme
    let cover: CompanionSheetCover

    func body(content: Content) -> some View {
        content
            .sheet(item: $openItemsReview) { review in
                OpenItemsReviewSheet(
                    phase: review.phase, items: review.items, openCount: review.count, memoryCheck: review.memoryCheck,
                    onBack: { openItemsReview = nil }, onContinue: { onContinue(review) })
                .modifier(cover)
                .environment(\.cockpitTheme, theme)
            }
            .sheet(isPresented: $showDeferredList, onDismiss: onDeferredClosed) {
                deferred().modifier(cover).environment(\.cockpitTheme, theme)
            }
            .sheet(isPresented: $showPhaseList, onDismiss: onPhaseListClosed) {
                phaseList().modifier(cover).environment(\.cockpitTheme, theme)
            }
            .sheet(item: $jumpQuestion) { question in
                JumpQuestionSheet(
                    target: question.target, checks: question.checks, leaving: question.leaving,
                    leavingOpenItems: question.leavingOpenItems, onDefer: { onJump(question, .deferred) },
                    onAlreadyDone: { onJump(question, .done) }, onStay: { jumpQuestion = nil })
                .modifier(cover)
                .environment(\.cockpitTheme, theme)
            }
    }
}

// MARK: - The phone following its slot's tap

/// The phone's NAV slot sends the iPad on to a check ("PARKING · next check"): the iPad's page goes to
/// that check's list by its own rule (`CockpitPageRule`), and the phone now follows, to CHECKLIST, once
/// the snapshot shows the iPad there and the slot offers the list. It used to stay on NAV, its slot then
/// reading "PARKING" again (the list to open), so the check took two taps from the phone. (6.3.0, the
/// author's device check comp-3)
enum CompanionSlotFollow {
    struct Pending: Equatable {
        let phase: ChecklistPhase
        let since: Date
    }

    enum Outcome: Equatable {
        /// The snapshot hasn't caught up yet.
        case wait
        case showChecklist
        /// Done: the iPad shows a check with no list to run (a memory check), or the tap came to nothing.
        case stop
    }

    /// How long the phone waits for the iPad to get there: a dropped tap leaves the page alone.
    static let patience: TimeInterval = 6

    /// The check a slot's tap sends the iPad to, when it is one whose list the pilot then runs.
    static func target(of slot: CheckSlot) -> ChecklistPhase? {
        switch slot.action {
        case .advance, .goToLanding: return slot.phase
        case .confirmFromMemory, .showChecklist, .confirmFreda, .advanceAndConfirm: return nil
        }
    }

    static func outcome(of pending: Pending, phaseRawValue: Int?, slot: CheckSlot?, now: Date) -> Outcome {
        if now.timeIntervalSince(pending.since) > patience { return .stop }
        guard let phaseRawValue, phaseRawValue == pending.phase.rawValue else { return .wait }
        return slot?.phase == pending.phase && slot?.action == .showChecklist ? .showChecklist : .stop
    }
}


extension CompanionFlightView {
    /// CHECK as the phone sends it: bound to the item its snapshot showed, where the iPad takes that (6.11.1), else
    /// the bare command an older iPad knows. (review ST11-02)
    static func checkCommand(for checklist: CompanionChecklistSnapshot) -> CompanionCommand {
        checklist.supportsItemBoundCheck
            ? .checkChecklistItem(phaseRawValue: checklist.phaseRawValue, index: checklist.highlightedIndex)
            : .advanceChecklistItem
    }

    /// DEFER, the same way. (review ST11-02)
    static func deferCommand(for checklist: CompanionChecklistSnapshot) -> CompanionCommand {
        checklist.supportsItemBoundCheck
            ? .deferChecklistItemAt(phaseRawValue: checklist.phaseRawValue, index: checklist.highlightedIndex)
            : .deferChecklistItem
    }
}
