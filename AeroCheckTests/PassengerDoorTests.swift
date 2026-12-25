import CoreImage
import XCTest
@testable import AeroCheck

/// The first screens: a pilot never past the safety notice, a passenger never through a pilot's setup. (6.12.0, the
/// author's answers of 25 Dec 2026)
@MainActor
final class PassengerDoorTests: XCTestCase {

    // MARK: - What the app opens on

    func testANewInstallAsksWhoFliesAndEachGoesTheirWay() {
        let defaults = makeTestDefaults(), datastore = makeTestDatastore()
        func launch() -> AppState { makeTestAppState(datastore: datastore, defaults: defaults) }
        func screen(_ state: AppState, companion: Bool = false) -> FirstScreen { state.firstScreen(showsCompanion: companion) }

        let state = launch()
        XCTAssertEqual(screen(state), .whoFlies)
        state.setDeviceUse(.passenger)
        XCTAssertEqual(screen(state), .passengerNotice)
        XCTAssertEqual(screen(state, companion: true), .passengerNotice, "not before the notice")
        state.acceptPassengerNotice()
        XCTAssertEqual(screen(state), .joinFlight)
        XCTAssertEqual(screen(state, companion: true), .companion)
        XCTAssertTrue(state.needsDisclaimerAcceptance, "the pilot's notice was not accepted by this")

        // The next flight, months later: straight there. (p4 A)
        let later = launch()
        XCTAssertEqual(screen(later), .joinFlight)

        // They take up flying: the whole of what a new pilot gets, nothing skipped. (p3 A)
        later.setDeviceUse(.pilot)
        XCTAssertEqual(screen(later), .safetyNotice)
        XCTAssertEqual(screen(later, companion: true), .safetyNotice)
        later.acceptDisclaimer()
        XCTAssertEqual(screen(later), .onboarding)
        later.completeOnboarding()
        XCTAssertEqual(screen(later), .app)
        XCTAssertEqual(screen(launch()), .app)
    }

    /// Every device set up before 6.12.0 is a pilot's and is never asked, a new version of the notice included.
    func testAPilotsDeviceIsNeverAsked() {
        func screen(accepted: Bool, isNew: Bool, onboarded: Bool, use: DeviceUse? = nil, flying: Bool = false) -> FirstScreen {
            FirstScreen.make(use: use, needsSafetyNotice: !accepted, isNew: isNew, hasSeenOnboarding: onboarded,
                             hasSeenPassengerNotice: true, showsCompanion: false, isFlightActive: flying)
        }
        XCTAssertEqual(screen(accepted: true, isNew: false, onboarded: true), .app)
        XCTAssertEqual(screen(accepted: false, isNew: false, onboarded: true), .safetyNotice, "a newer notice, or an old install without one")
        XCTAssertEqual(screen(accepted: true, isNew: false, onboarded: false), .onboarding, "replayed from Settings")
        // A flight on a device that says passenger: a pilot's screens, and the pilot's notice before them.
        XCTAssertEqual(screen(accepted: false, isNew: true, onboarded: false, use: .passenger, flying: true), .safetyNotice)
        XCTAssertEqual(screen(accepted: true, isNew: false, onboarded: true, use: .passenger, flying: true), .app)
    }

    // MARK: - Following

    /// A passenger's device follows from the first moment, an iPad too; as a pilot's it is as any new pilot finds it.
    func testAPassengersDeviceFollowsAndAPilotsStartsAfresh() {
        let manager = CompanionConnectivityManager(defaults: makeTestDefaults(), usesWiFiAware: false)
        let state = makeTestAppState(), location = LocationManager(), plans = makeTestPlanManager()
        manager.configure(appState: state, locationManager: location, flightPlanManager: plans)
        addTeardownBlock { @MainActor in manager.disconnect() }
        manager.followAsPassenger()
        XCTAssertEqual(manager.deviceRole, .viewer)
        XCTAssertTrue(state.settings.enableCompanionMode)
        manager.stopFollowingAsPassenger()
        XCTAssertFalse(state.settings.enableCompanionMode)
        XCTAssertNil(state.settings.followsAnotherDevice)
        withExtendedLifetime((location, plans)) {}
    }

    /// Let to work along, or made the pilot's own: not before the pilot's notice is accepted there. (p3 A)
    func testWorkingAlongWaitsForThePilotsNotice() {
        func shown(_ access: CompanionLinkStatus.Access, accepted: Bool) -> CompanionLinkStatus.Access {
            CompanionFlightView.shownAccess(access, needsSafetyNotice: !accepted)
        }
        for access: CompanionLinkStatus.Access in [.look, .work, .own] {
            XCTAssertEqual(shown(access, accepted: false), .look)
            XCTAssertEqual(shown(access, accepted: true), access)
        }
        for access: CompanionLinkStatus.Access in [.waiting, .refused, .full, .update] {
            XCTAssertEqual(shown(access, accepted: false), access, "nothing of the flight for it either way")
        }
    }

    // MARK: - The map before the route is known

    func testTheCountrysMapIsOfferedOnlyWhereThereIsOne() throws {
        func region(_ id: String, _ country: String) throws -> PilotMapRegion {
            try JSONDecoder().decode(PilotMapRegion.self, from: Data("""
                {"id":"\(id)","name":"\(id)","bounds":[5.9,45.8,10.5,47.9],"built":"2026-12-01","map_bytes":10,"relief_bytes":10,"country":"\(country)"}
                """.utf8))
        }
        let regions = [try region("ch", "CH"), try region("fr-ges", "FR"), try region("fr-bfc", "FR")]
        XCTAssertEqual(PassengerMapOffer.ofCountry("CH", in: regions).map(\.id), ["ch"])
        XCTAssertEqual(PassengerMapOffer.ofCountry("FR", in: regions), [], "which of them isn't known yet")
        XCTAssertEqual(PassengerMapOffer.ofCountry(nil, in: regions), [])
    }

    // MARK: - The code

    /// What a camera reads off the pilot's screen is this flight's code, and it leads to the passenger's page.
    func testTheCodeOnScreenIsTheFlightsOwn() throws {
        let code = CompanionCode.fresh()
        let image = try XCTUnwrap(PassengerCodeView.image(of: code.url)?.cgImage)
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        // On white, as it is shown: a code needs its margin.
        let onScreen = CIImage(cgImage: image)
        let page = CIImage(color: .white).cropped(to: onScreen.extent.insetBy(dx: -40, dy: -40))
        let read = detector?.features(in: onScreen.composited(over: page)).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        let url = try XCTUnwrap(read?.first.flatMap(URL.init))
        XCTAssertTrue(url.absoluteString.hasPrefix("https://aerocheck.app/passenger#"))
        XCTAssertEqual(CompanionCode(url: url), code)
    }

    /// A pilot who scans a friend's code sees the search, and never in place of a flight, a notice or the setup.
    func testAPilotWhoScannedACodeSeesTheSearch() {
        func screen(accepted: Bool = true, onboarded: Bool = true, companion: Bool = false, flying: Bool = false) -> FirstScreen {
            FirstScreen.make(use: .pilot, needsSafetyNotice: !accepted, isNew: false, hasSeenOnboarding: onboarded, hasSeenPassengerNotice: false,
                             showsCompanion: companion, isFlightActive: flying, isJoining: true)
        }
        XCTAssertEqual(screen(), .joinFlight)
        XCTAssertEqual(screen(companion: true), .companion)
        XCTAssertEqual(screen(flying: true), .app)
        XCTAssertEqual(screen(accepted: false), .safetyNotice)
        XCTAssertEqual(screen(onboarded: false), .onboarding)
    }
}
