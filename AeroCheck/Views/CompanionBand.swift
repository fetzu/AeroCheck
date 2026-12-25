import SwiftUI

// What a follower may press, and what it sees when it can't. (6.12.0)
//
// The Cockpit's four frames at the foot of every page (`ActBandLayout`), in the Cockpit's order: the check slot;
// CHECK, NEXT or MARK; DEFER or Divert; More. Until 6.12.0 the checklist had a bar of its own, DEFER left of CHECK
// and NEXT across the whole width, where the Cockpit has them elsewhere (review UX11-18). A guest who looks has
// one quiet strip in the band's place. While nothing is heard from the other device, a button that would send
// says NOT SENT and takes no tap (review UX11-15).

// MARK: - A jump from the phase list

/// The Cockpit's question about a jump, asked on the follower from what the other device says of its phases. Pure.
enum CompanionJump {
    /// What `jumpToPhase` carries.
    enum Answer: String {
        case deferred = "defer"
        case done
        /// Nothing was asked.
        case none
    }

    /// Whether the list takes a tap on `target`. Circuits skip cruise and descent: leaving them is the Cockpit's
    /// to ask. An older device only knows the next check and the one before.
    static func isOffered(_ target: ChecklistPhase, from current: ChecklistPhase, circuits: Bool, isOlder: Bool) -> Bool {
        guard target != current, !target.isSkippedInCircuitMode(circuits) else { return false }
        guard isOlder else { return true }
        return target == current.nextNavigable(circuitMode: circuits)
            || target == current.previousNavigable(circuitMode: circuits)
    }

    /// The question, or nil when the jump asks nothing (`AppState.jumpNeedsQuestion`).
    static func question(to target: ChecklistPhase, in checklist: CompanionChecklistSnapshot) -> JumpQuestion? {
        guard let list = checklist.phaseList, list.asks, let current = ChecklistPhase(rawValue: checklist.phaseRawValue),
              target.rawValue > current.rawValue + 1 else { return nil }
        let passed = ChecklistPhase.allCases.filter {
            $0.rawValue > current.rawValue && $0.rawValue < target.rawValue && list.undone.contains($0.rawValue)
        }
        guard passed.count >= AppState.jumpQuestionThreshold else { return nil }
        return JumpQuestion(target: target, checks: (list.leavingUntouched ? [current] : []) + passed, leaving: current,
                            leavingOpenItems: list.leavingUntouched ? 0 : checklist.openItemCount)
    }
}

// MARK: - The four slots

/// What one slot of a follower's band holds.
enum CompanionSlotRole: Equatable {
    /// The other device's check slot. `takesTap`: this follower may do what it does.
    case checkSlot(takesTap: Bool)
    case check
    /// A memory check to confirm.
    case memoryDone
    /// NEXT; READY FOR LINE UP out of the check before departure.
    case next
    /// Every item reached, and going on isn't this follower's: the pilot does.
    case pilotGoesOn
    case newCircuit
    case mark
    case deferItem(enabled: Bool)
    case divert(enabled: Bool)
    case more
    /// It would send, and nothing is heard from the other device.
    case notSent
    /// Kept empty: the Cockpit has something there this follower doesn't.
    case empty
}

/// Where the current check stands, as its snapshot says.
enum CompanionCheckStage: Equatable {
    case open
    case memory
    case done

    init(_ checklist: CompanionChecklistSnapshot) {
        // An older device counts a memory check done and takes no confirmation: NEXT, as before. (6.1)
        if checklist.supportsMemoryConfirm && checklist.memoryCheck && !checklist.memoryCheckDone {
            self = .memory
        } else {
            self = checklist.visibleCount == 0 || checklist.completedCount >= checklist.visibleCount ? .done : .open
        }
    }
}

/// The four roles, from the page, what this follower may do and what the other device last said. Pure, so every
/// combination is tested without a view. Nil: a guest who looks, who has no buttons.
enum CompanionBandRoles {
    static func make(page: CockpitPage, access: CompanionLinkStatus.Access, isLost: Bool,
                     checklist: CompanionChecklistSnapshot?, slot: CheckSlot?, divertOffered: Bool,
                     circuits: Bool = false) -> [CompanionSlotRole]? {
        guard access == .own || access == .work else { return nil }
        let isOwn = access == .own
        let first = slot.map { CompanionSlotRole.checkSlot(takesTap: takesTap($0, access: access)) } ?? .empty
        let newCircuit = isOwn && checklist?.offersNewCircuit == true
        let roles: [CompanionSlotRole]
        switch page {
        case .checklist:
            let stage = checklist.map(CompanionCheckStage.init)
            let second: CompanionSlotRole
            switch stage {
            case nil: second = .empty
            case .memory: second = .memoryDone
            case .open: second = .check
            case .done:
                let next = checklist.flatMap { ChecklistPhase(rawValue: $0.phaseRawValue) }?.nextNavigable(circuitMode: circuits)
                second = newCircuit ? .newCircuit : isOwn && next != nil ? .next : .pilotGoesOn
            }
            roles = [first, second, .deferItem(enabled: stage == .open && checklist?.supportsDefer == true), .more]
        case .map, .route:
            roles = [first, newCircuit ? .newCircuit : .mark, isOwn ? .divert(enabled: divertOffered) : .empty, .more]
        }
        return isLost ? roles.map(whileLost) : roles
    }

    /// The slot opens the list here, or does what this follower may do there.
    static func takesTap(_ slot: CheckSlot, access: CompanionLinkStatus.Access) -> Bool {
        slot.action == .showChecklist || CompanionCommand.checkSlotTap(
            phaseRawValue: slot.phase.rawValue, action: slot.action.rawValue).right.isGranted(to: access)
    }

    /// More stays: the nav log is on this device, and what in it would send is off.
    private static func whileLost(_ role: CompanionSlotRole) -> CompanionSlotRole {
        switch role {
        case .empty, .more, .pilotGoesOn: return role
        default: return .notSent
        }
    }

    /// A slot that has just become MARK or Divert takes no tap for a moment, as in the Cockpit
    /// (`ActSlotTapGuard`): a second tap on CHECK would mark the waypoint.
    static func holdsTaps(from old: CompanionSlotRole, to new: CompanionSlotRole) -> Bool {
        func turnsThePage(_ role: CompanionSlotRole) -> Bool {
            if case .divert = role { return true }
            return role == .mark
        }
        return turnsThePage(new) && !turnsThePage(old) && old != .notSent
    }
}

/// What the band's buttons do, on the follower's screen.
struct CompanionBandActions {
    var checkSlot: (CheckSlot) -> Void = { _ in }
    var check: () -> Void = {}
    var deferItem: () -> Void = {}
    var memoryDone: () -> Void = {}
    var next: () -> Void = {}
    /// The deferred list; nil when there is none this follower can open.
    var showDeferred: (() -> Void)? = nil
}

/// The Cockpit's four frames under a follower's page. Each slot keeps its frame whatever it holds.
struct CompanionActBand: View {
    var page: CockpitPage = .route
    let nav: CompanionNav
    let flightData: CompanionFlightData?
    let snapshot: CompanionFlightPlanSnapshot?
    var checklist: CompanionChecklistSnapshot? = nil
    let checkSlot: CheckSlot?
    var access: CompanionLinkStatus.Access = .own
    var isLost = false
    var actions = CompanionBandActions()
    /// A guest who looks, on the pilot's pages: back to the passenger's screen.
    var onPassengerView: () -> Void = {}
    var scale: CockpitScale = .current
    /// For the tests: each slot as laid out.
    var onPlace: ((Int, CGRect) -> Void)? = nil

    @Environment(\.cockpitTheme) private var theme

    var body: some View {
        // Its own measures: the Cockpit's phone band is a line tall since 6.2.0, this one keeps MARK's
        // waypoint and leg time.
        let metrics = ActBandMetrics.companion(scale: scale)
        Group {
            if let roles = CompanionBandRoles.make(
                page: page, access: access, isLost: isLost, checklist: checklist, slot: checkSlot,
                divertOffered: CompanionDivertButton.isOffered(plan: snapshot,
                                                               currentWaypointIndex: flightData?.currentWaypointIndex),
                circuits: flightData?.isCircuitMode == true) {
                ActBandLayout(metrics: metrics, onPlace: onPlace) {
                    ForEach(roles.indices, id: \.self) { index in slot(roles[index]) }
                }
            } else {
                passengerViewButton
            }
        }
        .environment(\.actSlotHeight, metrics.height)
        .padding(.horizontal, scale == .phone ? 12 : 16)
        .padding(.vertical, scale == .phone ? 10 : 12)
        .background { theme.panel.ignoresSafeArea(edges: .bottom) }
        .overlay(alignment: .top) { Rectangle().fill(theme.panelStroke).frame(height: 1) }
        .marksTheActBand()
    }

    private func slot(_ role: CompanionSlotRole) -> some View {
        CompanionSlotView(role: role, nav: nav, flightData: flightData, checklist: checklist, checkSlot: checkSlot,
                          isOwn: access == .own, isLost: isLost, actions: actions, scale: scale)
    }

    /// A guest who looks has none of the four: one button, a row tall, and the room goes to the page above.
    private var passengerViewButton: some View {
        Button(action: onPassengerView) {
            Text(L10n.Passenger.passengerView)
                .font(.aero(size: CockpitType.label(for: scale), weight: .semibold))
                .foregroundColor(theme.action)
                .frame(maxWidth: .infinity, minHeight: CockpitTarget.row(scale))
                .background(RoundedRectangle(cornerRadius: 14).fill(theme.action.opacity(0.12)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("companion.passengerView")
    }
}

/// One slot: its role's face, filling the frame it is given.
struct CompanionSlotView: View {
    let role: CompanionSlotRole
    let nav: CompanionNav
    let flightData: CompanionFlightData?
    let checklist: CompanionChecklistSnapshot?
    let checkSlot: CheckSlot?
    let isOwn: Bool
    let isLost: Bool
    let actions: CompanionBandActions
    let scale: CockpitScale

    @EnvironmentObject private var companionConnectivityManager: CompanionConnectivityManager
    @Environment(\.cockpitTheme) private var theme
    @State private var holdsTaps = false

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(!holdsTaps)
            .onChange(of: role) { old, new in
                guard CompanionBandRoles.holdsTaps(from: old, to: new) else { return }
                holdsTaps = true
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(ActSlotTapGuard.seconds))
                    holdsTaps = false
                }
            }
    }

    @ViewBuilder
    private var content: some View {
        switch role {
        case .checkSlot(let takesTap):
            if let checkSlot {
                CheckSlotButton(slot: checkSlot) { actions.checkSlot(checkSlot) }
                    .allowsHitTesting(takesTap)
                    .accessibilityRemoveTraits(takesTap ? [] : .isButton)
            }
        case .check:
            button(title: L10n.Cockpit.check, detail: scale == .phone ? nil : currentChallenge, icon: "checkmark",
                   identifier: "companion.check", action: actions.check)
                .accessibilityValue(currentChallenge ?? "")
        case .memoryDone:
            memoryDone
        case .next:
            next
        case .pilotGoesOn:
            CompanionPrimaryFace(title: L10n.Cockpit.allChecked, detail: L10n.Companion.pilotGoesOn, icon: nil,
                                 tint: theme.textSecondary, scale: scale)
                .accessibilityIdentifier("companion.pilotGoesOn")
        case .newCircuit:
            ActNewCircuitButton(actions: CockpitActions(newCircuit: {
                companionConnectivityManager.sendCommand(.newCircuit)
            }))
        case .mark:
            CompanionMarkSlot(state: CompanionMarkState.make(plan: nav.plan, flightData: flightData), scale: scale)
        case .deferItem(let enabled):
            Button(action: actions.deferItem) {
                ActNarrowLabel(icon: "clock.arrow.circlepath", title: L10n.Cockpit.deferItem, tint: theme.warning)
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.4)
            .accessibilityLabel(L10n.Cockpit.deferItem)
            .accessibilityHint(L10n.Cockpit.deferHint)
            .accessibilityIdentifier("companion.defer")
        case .divert(let enabled):
            CompanionDivertButton(isEnabled: enabled)
        case .more:
            CompanionMoreMenu(plan: nav.plan, flightData: flightData, isOwn: isOwn, isLost: isLost,
                              isDivertOffered: CompanionDivertButton.isOffered(
                                plan: companionConnectivityManager.lastFlightPlanSnapshot, currentWaypointIndex: flightData?.currentWaypointIndex),
                              deferredSummary: checklist.map {
                                  L10n.Deferred.summary(checks: $0.deferredChecks.count, items: $0.deferredItemCount)
                              },
                              onShowDeferred: actions.showDeferred)
        case .notSent:
            CompanionNotSent(scale: scale)
        case .empty:
            Color.clear.accessibilityHidden(true)
        }
    }

    /// ✓ CLIMB CHECK DONE ("DONE" over "CLIMB" on the phone, the act band's words there); and, where the other device says it goes on, the next check opened in the same tap.
    private var memoryDone: some View {
        let phase = checklist.flatMap { ChecklistPhase(rawValue: $0.phaseRawValue) }
        let name = phase?.shortTitle ?? checklist?.phaseTitle ?? ""
        let next = checklist?.memoryCheckNextRawValue.flatMap(ChecklistPhase.init(rawValue:))
        let then = next.map { L10n.Cockpit.fromMemoryThenNext($0.shortTitle) } ?? L10n.Cockpit.fromMemory
        return button(title: scale == .phone ? L10n.Cockpit.memoryCheckDoneShort : L10n.Cockpit.memoryCheckDone(name),
                      detail: scale == .phone ? phase?.phoneWord ?? name : then, icon: "checkmark", identifier: "companion.memoryDone",
                      action: actions.memoryDone)
            .accessibilityLabel(L10n.Cockpit.memoryCheckDone(name))
            .accessibilityValue(then)
    }

    private var next: some View {
        let phase = checklist.flatMap { ChecklistPhase(rawValue: $0.phaseRawValue) }
        let target = phase?.nextNavigable(circuitMode: flightData?.isCircuitMode == true)
        let label = CockpitNextLabel(leaving: phase, to: target, deferred: checklist?.deferredItemIds.count ?? 0)
        return button(title: scale == .phone ? label.phoneTitle : label.title,
                      detail: scale == .phone ? target?.phoneWord : label.subtitle, icon: label.icon,
                      identifier: "companion.next", action: actions.next)
            .accessibilityLabel(label.title)
            .accessibilityValue(label.subtitle)
            .accessibilityHint(label.accessibilityHint ?? "")
            .modifier(PulseModifier(isActive: true))
    }

    private func button(title: String, detail: String?, icon: String, identifier: String,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            CompanionPrimaryFace(title: title, detail: detail, icon: icon, tint: nil, scale: scale)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
    }

    /// The challenge CHECK checks: on the iPad's face, and said on the phone, whose list has it above.
    private var currentChallenge: String? {
        guard let checklist, checklist.items.indices.contains(checklist.highlightedIndex) else { return nil }
        return checklist.items[checklist.highlightedIndex].challenge
    }
}

/// The second slot's face: the word, and what it is about under it. Filled in the touch colour, or outlined in
/// `tint` where it takes no tap.
struct CompanionPrimaryFace: View {
    let title: String
    let detail: String?
    let icon: String?
    let tint: Color?
    let scale: CockpitScale

    @Environment(\.cockpitTheme) private var theme

    var body: some View {
        Group {
            if scale == .phone {
                ActFaceText(blocks: ActMarkButton.phoneBlocks(title: title, name: detail, time: nil))
            } else {
                ActFaceText(blocks: Self.kneeboardBlocks(title: title, detail: detail), icon: icon,
                            iconSize: CockpitType.response)
            }
        }
        .foregroundColor(tint ?? theme.actionText)
        .padding(.horizontal, scale == .phone ? ActFace.inset : 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 18).fill(tint?.opacity(0.12) ?? theme.action))
        .overlay {
            if let tint { RoundedRectangle(cornerRadius: 18).stroke(tint.opacity(0.5), lineWidth: 1.5) }
        }
        .contentShape(Rectangle())
    }

    /// As the Cockpit sets CHECK and NEXT (`CockpitThumbButton.fittedBlocks`).
    static func kneeboardBlocks(title: String, detail: String?) -> [ActFaceBlock] {
        let label = CockpitType.label(for: .kneeboard)
        var blocks = [ActFaceBlock(text: title, size: CockpitType.button(for: .kneeboard), maxLines: 2, floor: label,
                                   prefersFewerLines: true)]
        if let detail, !detail.isEmpty {
            blocks.append(ActFaceBlock(text: detail, size: label, bold: false, maxLines: 3, floor: label, opacity: 0.85))
        }
        return blocks
    }
}

/// NOT SENT, in the place of a button that would send while nothing is heard: it says so before the tap, and takes
/// none. In the caution colour, at full strength over the dimmed page. (UX11-15)
struct CompanionNotSent: View {
    let scale: CockpitScale
    @Environment(\.cockpitTheme) private var theme

    var body: some View {
        ActFaceText(blocks: Self.blocks(scale))
            .foregroundColor(theme.warning)
            .padding(.horizontal, ActBandMetrics.narrowPadding(scale))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(theme.warning.opacity(0.7), lineWidth: 1.5))
            .accessibilityIdentifier("companion.notSent")
    }

    /// On two lines: it goes into the narrow slots too.
    static func blocks(_ scale: CockpitScale) -> [ActFaceBlock] {
        [ActFaceBlock(text: ActBandText.twoLines(L10n.Companion.notSent), size: CockpitType.row(for: scale), maxLines: 2,
                      floor: CockpitType.label(for: scale))]
    }
}
