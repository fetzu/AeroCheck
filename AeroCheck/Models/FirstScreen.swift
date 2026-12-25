import Foundation

/// Who uses this device. (6.12.0)
enum DeviceUse: String {
    case pilot
    /// Someone who joins a pilot's flight and flies none: no safety notice for a pilot in command, no onboarding, no
    /// question about the location.
    case passenger
}

/// What the app opens on, in one place. Pure. (6.12.0, the author's answers of 25 Dec 2026)
enum FirstScreen: Equatable {
    /// "I'm a pilot" or "I'm a passenger", on a new install only.
    case whoFlies
    /// The pilot's safety notice.
    case safetyNotice
    case onboarding
    case passengerNotice
    /// A passenger's home.
    case joinFlight
    /// Another device's flight.
    case companion
    /// This device's flight, or the ground.
    case app

    static func make(use: DeviceUse?, needsSafetyNotice: Bool, isNew: Bool, hasSeenOnboarding: Bool, hasSeenPassengerNotice: Bool,
                     showsCompanion: Bool, isFlightActive: Bool) -> FirstScreen {
        // A passenger's device never runs a flight; were one there, it is a pilot's and gets a pilot's screens.
        if use == .passenger, !isFlightActive {
            guard hasSeenPassengerNotice else { return .passengerNotice }
            return showsCompanion ? .companion : .joinFlight
        }
        if needsSafetyNotice { return use == nil && isNew ? .whoFlies : .safetyNotice }
        if !hasSeenOnboarding { return .onboarding }
        return showsCompanion ? .companion : .app
    }
}
