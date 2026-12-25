import Foundation
import UserNotifications

/// Local notifications for the flight thread. The app's first use of `UserNotifications` — everything
/// notification-shaped before this was an in-app banner, which is exactly why the one reminder that
/// matters (close your flight plan) could not exist.
///
/// Two reminders, and deliberately only two:
///
///  * **Close your flight plan.** Scheduled the moment a full-stop landing is detected on a thread
///    whose plan was filed. Skyguide's RCC alerts 30 minutes after the ETA on an unclosed VFR plan,
///    so this is the one piece of admin with a search-and-rescue consequence for forgetting it.
///  * **Preparation nudge.** A day before a scheduled departure, when there is still time to call for
///    PPR or file a plan.
///
/// Anything else the thread tracks is checked when the pilot opens the app; a companion that pings
/// all day gets its notifications turned off, and then the one that mattered is gone too.
///
/// Besides them, one notice, once per request (6.3.0): an aircraft whose checklist the pilot sent from
/// the app is in AéroCheck. It is read when the app comes to the foreground (no background work), so
/// it mostly shows with the app open, and the rule for banners in flight applies to it as to the rest.
///
/// And one for a flight left open, once per flight (6.12.0): thirty minutes after the device went to rest with it
/// (`FlightRestKeeper`). A tap opens the app, which is on that flight.
@MainActor
final class NotificationService: NSObject, ObservableObject {
    static let shared = NotificationService()

    /// Whether the user has granted permission. Read for UI copy; never gate scheduling on a stale
    /// copy of it — `schedule…` re-checks with the system.
    @Published private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined

    /// Installed by the app so a notification action can reach the thread manager without this
    /// service knowing about it. Same indirection the app already uses for
    /// `FlightPlan.magneticDeclinationProvider`.
    var markFlightPlanClosedHandler: ((UUID) -> Void)?
    /// Called when the pilot taps the notification body, so the app can open that thread.
    var openThreadHandler: ((UUID) -> Void)?
    /// Called when the pilot taps the "it's in AéroCheck" notice: the app opens the Aircraft tab. (6.3.0)
    var openAircraftRequestsHandler: (() -> Void)?
    /// Whether a banner may interrupt now, with the app open (`NotificationPresentationRule`). Installed
    /// by the app; nil (before it is, and in tests) lets every banner through.
    var mayInterrupt: (() -> Bool)?
    /// What arrived while no banner could show: in Notification Center only until `releaseHeld()`.
    private(set) var held: [UNNotificationRequest] = []

    private let center = UNUserNotificationCenter.current()

    private enum Identifier {
        static func fplClose(_ threadId: UUID) -> String { "thread.\(threadId.uuidString).fplClose" }
        static func preparation(_ threadId: UUID) -> String { "thread.\(threadId.uuidString).prepare" }
        static func aircraftRequestLive(_ ticket: String) -> String { "aircraftRequest.\(ticket).live" }
        static let openFlight = "flight.leftOpen"
    }

    private enum Category {
        static let flightPlanClose = "AEROCHECK_FPL_CLOSE"
    }

    private enum Action {
        static let markClosed = "AEROCHECK_MARK_FPL_CLOSED"
    }

    /// Userinfo key carrying the thread this notification belongs to.
    /// `nonisolated` because the `UNUserNotificationCenterDelegate` callback that reads it is
    /// nonisolated — it runs wherever the system delivers the tap. A `String` constant is Sendable,
    /// so there is nothing to protect and the isolation was only ever in the way.
    nonisolated private static let threadIdKey = "threadId"
    /// Userinfo key carrying the ticket of an aircraft request's notice. (6.3.0)
    nonisolated static let aircraftRequestKey = "aircraftRequest"

    /// A dry run's (6.4.0): asks, schedules and cancels nothing, so a flight planned, flown or closed out
    /// in a dry run's world (its thread manager, `FlightCreator`) never reaches the system's notifications.
    let isInert: Bool

    private init(inert: Bool = false) {
        isInert = inert
        super.init()
    }

    /// A service that does nothing: the dry run's world's. (6.4.0)
    static func inert() -> NotificationService { NotificationService(inert: true) }

    // MARK: - Setup

    /// Registers the delegate and the actionable category. Safe to call more than once.
    func configure() {
        center.delegate = self
        let markClosed = UNNotificationAction(
            identifier: Action.markClosed,
            title: L10n.Thread.markFlightPlanClosed,
            options: []
        )
        let category = UNNotificationCategory(
            identifier: Category.flightPlanClose,
            actions: [markClosed],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category])
        Task { await refreshAuthorizationStatus() }
    }

    func refreshAuthorizationStatus() async {
        guard !isInert else { return }
        let settings = await center.notificationSettings()
        authorizationStatus = settings.authorizationStatus
    }

    /// Ask for permission. Called when the pilot first follows a flight, not at launch — a cold
    /// permission prompt before the feature has been used is how you get denied.
    @discardableResult
    func requestAuthorization() async -> Bool {
        guard !isInert else { return false }
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            await refreshAuthorizationStatus()
            return granted
        } catch {
            AppLog.general.debugLine("Notification authorization failed: \(error.localizedDescription)")
            await refreshAuthorizationStatus()
            return false
        }
    }

    private func hasPermission() async -> Bool {
        // The inert service schedules nothing: every schedule asks this first.
        guard !isInert else { return false }
        let settings = await center.notificationSettings()
        return settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
    }

    // MARK: - Scheduling

    /// Fire the close-your-flight-plan reminder shortly after landing.
    ///
    /// `delay` is small but non-zero on purpose: the aircraft is still rolling out when the detector
    /// fires, and a notification at that moment is both useless and distracting. Two minutes puts it
    /// somewhere around the after-landing checks — that is `postFlightDelay`, used when the pilot
    /// has already pressed END FLIGHT and is sitting with the app open.
    ///
    /// `landingDelay` is the safety net for the pilot who lands, shuts down and walks away without
    /// pressing anything. It has to be long enough not to fire during the roll-out and short enough
    /// to leave usable margin inside the 30-minute RCC window, so it sits at the halfway mark. Since 6.5.0 a
    /// full stop uses the landing country's own: half its alerting delay, this where none is published
    /// (`CloseOut.reminderDelay`).
    /// Scheduling replaces by identifier, so a later END FLIGHT simply supersedes it.
    // Plain constants, readable from any isolation: they are default arguments of nonisolated callers.
    nonisolated static let postFlightDelay: TimeInterval = 120
    nonisolated static let landingDelay: TimeInterval = 15 * 60

    /// `rule` is the close-out's sentence for the country landed in (`CloseOut.rule`). (6.5.0)
    func scheduleFlightPlanCloseReminder(threadId: UUID, routeLabel: String, rule: String,
                                         delay: TimeInterval = NotificationService.postFlightDelay) async {
        guard await hasPermission() else { return }

        let content = UNMutableNotificationContent()
        content.title = L10n.Thread.closeFlightPlanTitle
        content.body = L10n.Thread.closeFlightPlanBody(routeLabel, rule: rule)
        content.sound = .default
        content.categoryIdentifier = Category.flightPlanClose
        content.userInfo = [Self.threadIdKey: threadId.uuidString]
        // Degrades to a normal notification when the time-sensitive entitlement is not provisioned,
        // so this is safe to set unconditionally.
        content.interruptionLevel = .timeSensitive

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, delay), repeats: false)
        let request = UNNotificationRequest(identifier: Identifier.fplClose(threadId),
                                            content: content,
                                            trigger: trigger)
        do {
            try await center.add(request)
            AppLog.general.debugLine("Scheduled flight-plan close reminder for thread \(threadId)")
        } catch {
            AppLog.general.debugLine("Failed to schedule close reminder: \(error.localizedDescription)")
        }
    }

    /// Nudge the pilot a day before departure, while there is still time to act on what it finds.
    /// How close to departure the nudge stops being worth sending. Below this the pilot is already
    /// on their way and a "flight tomorrow" banner is noise.
    static let minimumPreparationLead: TimeInterval = 60 * 60

    func schedulePreparationReminder(threadId: UUID,
                                     routeLabel: String,
                                     departure: Date,
                                     leadTime: TimeInterval = 24 * 60 * 60) async {
        guard await hasPermission() else { return }
        let now = Date()
        let ideal = departure.addingTimeInterval(-leadTime)
        // A departure less than the lead time away has already missed the IDEAL moment — but
        // dropping the reminder outright was worse than firing it late. The app's own pre-filled
        // departure is "tomorrow at 10:00", so every planning session after 10:00 (i.e. the normal
        // evening one) produced a fire date in the past and silently got nothing, under UI copy
        // saying the toggle exists precisely because of this reminder. Slide it to a short delay
        // instead, and only give up when the departure itself is too close for the nudge to be
        // worth anything. (review F18)
        let fireDate = ideal > now ? ideal : now.addingTimeInterval(Self.minimumPreparationLead)
        guard fireDate > now, departure.timeIntervalSince(fireDate) >= Self.minimumPreparationLead else { return }

        let content = UNMutableNotificationContent()
        content.title = L10n.Thread.prepareReminderTitle
        content.body = L10n.Thread.prepareReminderBody(routeLabel)
        content.sound = .default
        content.userInfo = [Self.threadIdKey: threadId.uuidString]

        // An absolute instant, not wall-clock components. `UNCalendarNotificationTrigger` with no
        // time zone on its components is re-evaluated in whatever zone the device is in when it
        // fires, so a pilot who plans in Switzerland and travels before the flight got the nudge an
        // hour out. The fire date is already known exactly; there is nothing to re-derive.
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, fireDate.timeIntervalSinceNow),
                                                        repeats: false)
        let request = UNNotificationRequest(identifier: Identifier.preparation(threadId),
                                            content: content,
                                            trigger: trigger)
        do {
            try await center.add(request)
        } catch {
            AppLog.general.debugLine("Failed to schedule preparation reminder: \(error.localizedDescription)")
        }
    }

    /// An aircraft request is live: the aircraft is in AéroCheck. Once per request (the store says when),
    /// at once.
    func notifyAircraftRequestLive(ticket: String, registrations: [String], aircraftType: String) async {
        guard await hasPermission() else { return }
        let content = UNMutableNotificationContent()
        content.title = L10n.AircraftRequests.liveTitle(registrations.joined(separator: ", "))
        content.body = L10n.AircraftRequests.liveBody(aircraftType)
        content.sound = .default
        content.userInfo = [Self.aircraftRequestKey: ticket]
        let request = UNNotificationRequest(identifier: Identifier.aircraftRequestLive(ticket), content: content,
                                            trigger: nil)
        do {
            try await center.add(request)
        } catch {
            AppLog.general.debugLine("Failed to post the aircraft request notice: \(error.localizedDescription)")
        }
    }

    /// A flight left open, `delay` after the device went to rest with it. (6.12.0)
    func scheduleOpenFlightReminder(aircraft: String, delay: TimeInterval) {
        openFlightReminders += 1
        let number = openFlightReminders
        Task {
            guard await hasPermission(), number == openFlightReminders else { return }
            let content = UNMutableNotificationContent()
            content.title = L10n.OpenFlight.reminderTitle(aircraft)
            content.body = L10n.OpenFlight.reminderBody
            content.sound = .default
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, delay), repeats: false)
            try? await center.add(UNNotificationRequest(identifier: Identifier.openFlight, content: content, trigger: trigger))
            // Woken while it was being handed over.
            if number != openFlightReminders { removeOpenFlightReminder() }
        }
    }

    func cancelOpenFlightReminder() {
        guard !isInert else { return }
        openFlightReminders += 1
        removeOpenFlightReminder()
    }

    private func removeOpenFlightReminder() {
        center.removePendingNotificationRequests(withIdentifiers: [Identifier.openFlight])
        center.removeDeliveredNotifications(withIdentifiers: [Identifier.openFlight])
        held.removeAll { $0.identifier == Identifier.openFlight }
    }

    private var openFlightReminders = 0

    // MARK: - Cancellation

    /// Drop the close reminder — the plan was closed, or the thread was finished or deleted.
    func cancelFlightPlanCloseReminder(threadId: UUID) {
        guard !isInert else { return }
        center.removePendingNotificationRequests(withIdentifiers: [Identifier.fplClose(threadId)])
        center.removeDeliveredNotifications(withIdentifiers: [Identifier.fplClose(threadId)])
        held.removeAll { $0.identifier == Identifier.fplClose(threadId) }
    }

    func cancelPreparationReminder(threadId: UUID) {
        guard !isInert else { return }
        center.removePendingNotificationRequests(withIdentifiers: [Identifier.preparation(threadId)])
        held.removeAll { $0.identifier == Identifier.preparation(threadId) }
        // Also clear a banner already sitting in Notification Center — otherwise "Flight tomorrow"
        // outlives the flight being cancelled or deleted, same as the close reminder above.
        center.removeDeliveredNotifications(withIdentifiers: [Identifier.preparation(threadId)])
    }

    /// Everything belonging to one thread, for deletion.
    func cancelAll(threadId: UUID) {
        cancelFlightPlanCloseReminder(threadId: threadId)
        cancelPreparationReminder(threadId: threadId)
    }

    // MARK: - With the app open, in flight

    /// How a notification shows with the app open: a banner, unless a flight is under way outside
    /// Preflight and At the Hangar (`mayInterrupt`). Then it goes to Notification Center only, and is
    /// shown again once the flight reaches At the Hangar or ends (`releaseHeld`). The pilot's attention
    /// belongs to the flight, and neither reminder is about this one. (6.2.0, the author, device check
    /// 7 Oct.) The close-your-flight-plan reminder waits too. It fires `landingDelay` (15 minutes) after
    /// a full stop, the detector's or one counted by hand (`FlightThreadManager.noteFullStopLanding`), each
    /// full stop of a circuits flight moving it on, and `postFlightDelay` (2 minutes) after END FLIGHT. One
    /// that comes while the flight is still under way (a circuit flown after a full stop, a long taxi in)
    /// shows at At the Hangar or at END FLIGHT, whichever comes first. With the app in the background the
    /// system shows both as always.
    func presentation(for request: UNNotificationRequest) -> UNNotificationPresentationOptions {
        if mayInterrupt?() ?? true { return [.banner, .sound] }
        if !held.contains(where: { $0.identifier == request.identifier }) { held.append(request) }
        return [.list]
    }

    /// Shows again what was held, now that a banner may interrupt: each request still in Notification
    /// Center (one the pilot opened or cleared meanwhile stays gone) delivered anew, at once.
    func releaseHeld() {
        guard !held.isEmpty, mayInterrupt?() ?? true else { return }
        let requests = held
        held = []
        Task {
            let delivered = Set(await center.deliveredNotifications().map(\.request.identifier))
            let waiting = requests.filter { delivered.contains($0.identifier) }
            guard !waiting.isEmpty else { return }
            center.removeDeliveredNotifications(withIdentifiers: waiting.map(\.identifier))
            for request in waiting {
                try? await center.add(UNNotificationRequest(identifier: request.identifier, content: request.content,
                                                            trigger: nil))
            }
        }
    }

    /// A notification opened from Notification Center is not shown again.
    func forgetHeld(identifier: String) {
        held.removeAll { $0.identifier == identifier }
    }

    // MARK: - Deferred actions

    /// Actions that arrived before the app could act on them.
    ///
    /// Registering the delegate at launch fixes half the problem; the other half is that the
    /// handlers reach a `FlightThreadManager` whose `threads` array is still being read off disk
    /// (iCloud-backed, so seconds). Both handlers start with a `firstIndex(where:)` that finds
    /// nothing in an empty array and returns silently — so the pilot's "Mark flight plan closed"
    /// was accepted by iOS and then dropped by the app. Queue instead, and replay once the handlers
    /// and the threads exist. (review F17)
    fileprivate enum PendingAction {
        case markClosed(UUID)
        case open(UUID)
        case openAircraftRequests
    }

    private var pendingActions: [PendingAction] = []

    fileprivate func enqueueOrRun(_ action: PendingAction) {
        switch action {
        case .markClosed(let id):
            guard let handler = markFlightPlanClosedHandler else { pendingActions.append(action); return }
            handler(id)
        case .open(let id):
            guard let handler = openThreadHandler else { pendingActions.append(action); return }
            handler(id)
        case .openAircraftRequests:
            guard let handler = openAircraftRequestsHandler else { pendingActions.append(action); return }
            handler()
        }
    }

    /// Replay anything queued before the handlers were wired. Idempotent.
    func drainPendingActions() {
        let queued = pendingActions
        pendingActions = []
        for action in queued { enqueueOrRun(action) }
    }
}

// MARK: - UNUserNotificationCenterDelegate

extension NotificationService: UNUserNotificationCenterDelegate {

    /// Show the reminder even with the app in the foreground: a pilot who is looking at the app after
    /// landing is exactly the person who still has to close the plan. In flight, not before At the
    /// Hangar (`presentation(for:)`).
    ///
    /// Both callbacks take the completion handler and call it on the main thread, never the `async`
    /// forms. A `nonisolated async` callback resumed off the main thread after its `await MainActor.run`,
    /// and the system's completion then ran there too: answering a tap updates the app's snapshot in
    /// UIKit, which asserts it is on the main thread, and the iPad crashed as soon as a "Flight tomorrow"
    /// was opened from Notification Center (6.2.0 TestFlight 468, iPadOS 27.0.1, device check 11 Oct).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler:
                                                @escaping (UNNotificationPresentationOptions) -> Void) {
        let request = HeldRequest(request: notification.request)
        let answer = MainThreadCompletion(completionHandler)
        NotificationService.onMain {
            answer.call(NotificationService.shared.presentation(for: request.request))
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let identifier = response.notification.request.identifier
        let threadId = (response.notification.request.content.userInfo[NotificationService.threadIdKey] as? String)
            .flatMap(UUID.init(uuidString:))
        let actionIdentifier = response.actionIdentifier
        let isAircraftRequest = response.notification.request.content.userInfo[NotificationService.aircraftRequestKey] != nil
        let done = MainThreadCompletion(completionHandler)
        NotificationService.onMain {
            let service = NotificationService.shared
            service.forgetHeld(identifier: identifier)
            if let threadId {
                switch actionIdentifier {
                case "AEROCHECK_MARK_FPL_CLOSED":
                    service.enqueueOrRun(.markClosed(threadId))
                default:
                    // Tapping the notification itself opens the thread.
                    service.enqueueOrRun(.open(threadId))
                }
            } else if isAircraftRequest {
                service.enqueueOrRun(.openAircraftRequests)
            }
            done.call(())
        }
    }

    /// `work` on the main actor: at once when already on the main thread (where the system calls these),
    /// else on the main queue. Internal, for the tests.
    nonisolated static func onMain(_ work: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { work() }
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
        }
    }
}

/// A system completion handler, carried to the main thread and called there. (6.2.0)
struct MainThreadCompletion<Value>: @unchecked Sendable {
    private let handler: (Value) -> Void

    init(_ handler: @escaping (Value) -> Void) { self.handler = handler }

    @MainActor func call(_ value: Value) { handler(value) }
}

extension MainThreadCompletion where Value == Void {
    init(_ handler: @escaping () -> Void) { self.handler = { _ in handler() } }
}

/// A request handed from the delegate's callback to the main actor; read only there.
private struct HeldRequest: @unchecked Sendable {
    let request: UNNotificationRequest
}

/// When a notification may interrupt the pilot with the app open. (6.2.0, the author, 7 Oct)
enum NotificationPresentationRule {
    /// On the ground with the engine off, before the flight and after it: nothing to take the pilot's
    /// attention from. A flight left open that the device rests with is as calm, whatever its phase. (6.12.0)
    static let calmPhases: Set<ChecklistPhase> = [.preflight, .hangar]

    static func mayInterrupt(isFlightActive: Bool, phase: ChecklistPhase, isResting: Bool = false) -> Bool {
        !isFlightActive || isResting || calmPhases.contains(phase)
    }
}

/// A reminder tapped (`NotificationService.openThreadHandler`, as the app installs it): its flight's
/// page opens over whatever is on screen, and on the ground that flight becomes the one followed.
///
/// Not in flight. A flight started without a page of its own (the widget, no route) closes out the
/// followed flight at END FLIGHT (`FlightThreadManager.threadToCloseOut`'s fallback): a "Flight
/// tomorrow" banner opened during it made tomorrow's flight the followed one, and the flight being
/// flown would hand its close-out (the ATC flight plan to close, the logbook line) to the wrong page.
/// The page still opens, to read. (6.2.0)
@MainActor
enum ReminderTap {
    static func open(_ threadId: UUID, appState: AppState, threads: FlightThreadManager) {
        if appState.isFlightActive {
            AppLog.general.publicLine("Reminder opened in flight: the followed flight is kept")
        } else {
            threads.setCurrentThread(threadId)
        }
        appState.pendingThreadToOpen = threadId
    }
}
