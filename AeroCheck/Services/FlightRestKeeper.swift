import Foundation

/// Puts the device to rest with a flight left open, and wakes it: the app's own flight only, never a dry run's (its
/// world has its own `AppState`) nor a replay's. The rule is `FlightRestRule`. (review PF11-01, 6.12.0)
@MainActor
final class FlightRestKeeper {
    /// What the reminder needs of `NotificationService`.
    struct Reminders {
        var schedule: (_ aircraft: String, _ delay: TimeInterval) -> Void
        var cancel: () -> Void
    }

    static let checkEvery: TimeInterval = 15
    private static let reminderKey = "openFlightReminder"

    private let appState: AppState
    private let location: LocationManager
    private let companion: CompanionConnectivityManager
    private let reminders: Reminders
    private let defaults: UserDefaults
    private var timer: Timer?
    private var lastUse: Date?

    init(appState: AppState, location: LocationManager, companion: CompanionConnectivityManager, reminders: Reminders,
         defaults: UserDefaults) {
        self.appState = appState
        self.location = location
        self.companion = companion
        self.reminders = reminders
        self.defaults = defaults
        location.onMovementAtRest = { [weak self] in self?.wake("the aircraft moved") }
    }

    /// At launch, and as a flight starts or ends.
    func flightChanged(now: Date = FlightClock.now) {
        lastUse = now
        wake("another flight, or none", now: now)
        if !appState.isFlightActive || reminder?.flightId != appState.currentFlight?.id { cancelReminder(now: now) }
        timer?.invalidate()
        timer = nil
        guard appState.isFlightActive else { return }
        let timer = Timer(timeInterval: Self.checkEvery, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.check() }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// A finger on the app, or a phase chosen on it or from the Watch.
    func noteUse(now: Date = FlightClock.now) {
        guard appState.isFlightActive else { return }
        lastUse = now
        wake("the app is used", now: now)
    }

    func check(now: Date = FlightClock.now) {
        guard appState.isFlightActive, appState.rest == nil, FlightClock.virtual == nil, let flight = appState.currentFlight,
              let reason = FlightRestRule.reason(engineStop: appState.engineShutdownTime, landing: appState.landingTime,
                                                 motion: location.motion, lastUse: lastUse, now: now) else { return }
        AppLog.general.publicNotice("Flight left open: the device rests")
        appState.rest = FlightRest(flightId: flight.id, reason: reason, since: now)
        location.rest()
        companion.rest()
        if let next = OpenFlightReminder.next(for: flight.id, after: reminder, now: now) {
            reminder = next
            reminders.schedule(flight.aircraftRegistration ?? flight.displayName, next.at.timeIntervalSince(now))
        }
    }

    private func wake(_ why: String, now: Date = FlightClock.now) {
        guard appState.rest != nil else { return }
        AppLog.general.publicNotice("Flight left open: awake, \(why)")
        appState.rest = nil
        location.wake()
        companion.wake()
        cancelReminder(now: now)
    }

    /// One given stays written down, so that the flight has no second.
    private func cancelReminder(now: Date) {
        reminders.cancel()
        if reminder?.wasGiven(by: now) == false { reminder = nil }
    }

    private var reminder: OpenFlightReminder? {
        get { defaults.data(forKey: Self.reminderKey).flatMap { try? JSONDecoder().decode(OpenFlightReminder.self, from: $0) } }
        set { defaults.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.reminderKey) }
    }
}
