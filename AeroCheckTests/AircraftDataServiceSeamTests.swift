import XCTest
@testable import AeroCheck

/// Verifies the injected seams (ARCH-12): the premium-gating and auth/transport logic in
/// `AircraftDataService` can now be exercised with fakes — no live StoreKit or network.
@MainActor
final class AircraftDataServiceSeamTests: XCTestCase {

    // MARK: - Fakes

    final class FakeGating: SubscriptionGating {
        var userID: String?
        var allowPremium: Bool
        /// nil follows `allowPremium`, as the protocol's default does. `true` with `allowPremium`
        /// is a lapsed subscription still inside its grace window.
        var noEntitlement: Bool?
        private(set) var syncCount = 0
        /// Runs on every `syncWithServer`, e.g. to have the server accept the fresh token.
        var onSync: () -> Void = {}
        init(userID: String? = "test-user", allowPremium: Bool = true, noEntitlement: Bool? = nil) {
            self.userID = userID
            self.allowPremium = allowPremium
            self.noEntitlement = noEntitlement
        }
        func getUserID() async -> String? { userID }
        func shouldAllowPremiumAccess() -> Bool { allowPremium }
        func holdsNoEntitlement() -> Bool { noEntitlement ?? !allowPremium }
        func syncWithServer() async {
            syncCount += 1
            onSync()
        }
    }

    /// Answers each request by what it asks for, so the list, a checklist and its version can each
    /// get their own status.
    final class RoutedHTTPClient: HTTPClient {
        private(set) var capturedRequests: [URLRequest] = []
        var answer: (URLRequest) -> (status: Int, body: String)
        init(answer: @escaping (URLRequest) -> (status: Int, body: String)) { self.answer = answer }
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            capturedRequests.append(request)
            let (status, body) = answer(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (Data(body.utf8), response)
        }
        var checklistRequests: Int { capturedRequests.filter { $0.url?.path.hasSuffix("/checklist") == true }.count }
    }

    private static let refusal = (status: 403, body: #"{"success":false,"code":"ACCESS_DENIED"}"#)
    private static let archerChecklist = (status: 200, body: #"""
        {"success":true,"data":{"id":"pa28-181","aircraftType":"PA28","registration":"HB-PFA",
         "modelName":"Piper Archer","shortModelName":"PA-28","aeroclub":null,"version":"1.0",
         "lastUpdated":"2025","isFree":false,"stallSpeed":53,"pageCount":4,"hasParachute":false,
         "crosswindLimits":{"takeoff":"15 kt","landing":"15 kt"},"speeds":[],
         "targetSpeeds":{},"learningModeVisibleCount":{},"phases":{}}}
        """#)
    private static func list(hasAccess: Bool) -> (status: Int, body: String) {
        (200, #"""
        {"success":true,"data":{"aircraft":[
         {"id":"pa28-181","aircraftType":"PA28","registration":"HB-PFA","modelName":"Piper Archer",
          "shortModelName":"PA-28","version":"1.0","lastUpdated":"x","isFree":false,"stallSpeed":53,
          "pageCount":4,"hasAccess":\#(hasAccess)},
         {"id":"ps28-cruiser","aircraftType":"PS28","registration":"F-HPSA","modelName":"Sportcruiser",
          "shortModelName":"PS-28","version":"1.0","lastUpdated":"x","isFree":false,"stallSpeed":39,
          "pageCount":4,"hasAccess":\#(hasAccess)}]}}
        """#)
    }

    final class FakeHTTPClient: HTTPClient {
        private(set) var capturedRequests: [URLRequest] = []
        var responseData: Data
        var statusCode: Int
        init(responseData: Data = Data(#"{"data":{"aircraft":[]}}"#.utf8), statusCode: Int = 200) {
            self.responseData = responseData
            self.statusCode = statusCode
        }
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            capturedRequests.append(request)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: nil
            )!
            return (responseData, response)
        }
    }

    private func premiumMetadata(id: String = "pa28-181", isFree: Bool = false) throws -> RemoteAircraftMetadata {
        try JSONDecoder().decode(RemoteAircraftMetadata.self, from: Data(#"""
        {"id":"\#(id)","aircraftType":"PA28","registration":"HB-PFA","modelName":"Piper Archer",
         "shortModelName":"PA-28","version":"1.0","lastUpdated":"x","isFree":\#(isFree),"stallSpeed":53,
         "pageCount":4,"hasAccess":\#(isFree)}
        """#.utf8))
    }

    /// An id no real aircraft uses, so the listing tests can assert on a cache entry that provably
    /// does not exist. Each service now caches into its own empty temporary directory; it used to be
    /// the simulator app's real one, where whether `pa28-181` was cached depended on earlier runs
    /// (and these tests cleared the real caches they touched).
    private static let unusedAircraftId = "zz-listing-test-aircraft"

    // MARK: - Tests

    /// The user id from the gating seam flows into the Bearer auth header and out through the
    /// injected transport — proven with fakes, no live StoreKit / network.
    func testUserIDFromGatingBecomesBearerHeader() async {
        let http = FakeHTTPClient()
        let service = makeTestAircraftDataService(
            subscriptionManager: FakeGating(userID: "abc-123"), httpClient: http
        )

        await service.fetchAvailableAircraft()

        XCTAssertEqual(http.capturedRequests.count, 1)
        XCTAssertEqual(
            http.capturedRequests.first?.value(forHTTPHeaderField: "Authorization"),
            "Bearer abc-123"
        )
    }

    /// A premium aircraft is withheld — and no network request is made — when the gating seam
    /// denies access. (ARCH-12 / SEC-05)
    func testPremiumChecklistWithheldWhenGatingDenies() async throws {
        let http = FakeHTTPClient()
        let service = makeTestAircraftDataService(
            subscriptionManager: FakeGating(allowPremium: false), httpClient: http
        )
        service.availableAircraft = [try premiumMetadata()]

        let result = await service.fetchChecklist(for: "pa28-181")

        XCTAssertNil(result, "Premium content must be withheld when access is denied")
        XCTAssertTrue(http.capturedRequests.isEmpty, "No request should be made when access is denied")
    }

    /// `validatePremiumCaches` returns false (and clears caches) when the gating seam denies access.
    func testValidatePremiumCachesReflectsGating() {
        let service = makeTestAircraftDataService(
            subscriptionManager: FakeGating(allowPremium: true), httpClient: FakeHTTPClient()
        )
        XCTAssertTrue(service.validatePremiumCaches(subscriptionManager: FakeGating(allowPremium: true)))
        XCTAssertFalse(service.validatePremiumCaches(subscriptionManager: FakeGating(allowPremium: false)))
    }

    /// Production wiring is preserved: the transport defaults to `URLSession.shared` when omitted.
    func testDefaultTransportConstructs() {
        let service = makeTestAircraftDataService(subscriptionManager: FakeGating())
        XCTAssertNotNil(service)
    }

    /// The widget hears about the owned list when the service starts (from the cache) and again after
    /// every fetch. (UX-07) The publisher is injected so a test's service stays out of the App Group
    /// the real widget reads.
    func testTheWidgetIsSeededAtStartAndRefreshedAfterAFetch() async {
        var published = 0
        let service = AircraftDataService(subscriptionManager: FakeGating(), httpClient: FakeHTTPClient(),
                                          cacheDirectory: makeTestDirectory(),
                                          publishToWidget: { _ in published += 1 })
        XCTAssertEqual(published, 1, "seeded from the cache before any fetch")

        await service.fetchAvailableAircraft()
        XCTAssertEqual(published, 2, "refreshed once the fetch resolved")
    }

    // MARK: - Can it be flown? (on-device review #4, point 1)

    /// Pro must be active on both sides: the server's `hasAccess` AND this device's StoreKit status.
    /// A lapsed subscription used to leave the server's stale `true` in the lists.
    func testCanFlyNeedsProOnTheServerAndOnThisDevice() throws {
        var open = try premiumMetadata()
        open.hasAccess = true
        let locked = try premiumMetadata()
        let free = try premiumMetadata(id: "wt9-dynamic", isFree: true)

        let active = makeTestAircraftDataService(subscriptionManager: FakeGating(allowPremium: true))
        XCTAssertTrue(active.canFly(open))
        XCTAssertFalse(active.canFly(locked), "the server says no")
        XCTAssertTrue(active.canFly(free))

        let lapsed = makeTestAircraftDataService(subscriptionManager: FakeGating(allowPremium: false))
        XCTAssertFalse(lapsed.canFly(open), "this device says no, whatever the last list said")
        XCTAssertTrue(lapsed.canFly(free), "the free aircraft never depends on Pro")
    }

    /// When Pro ends for good, every cached file of every premium aircraft goes, in every language. The
    /// wipe cleared only the bare id's file, and the languages shown ("<id>_en.json") stayed on disk.
    /// The free aircraft's are kept. (review SEC11-14)
    func testTheWipeWhenProEndsRemovesEveryLanguageOfEveryPremiumAircraft() throws {
        let directory = makeTestDirectory()
        let service = AircraftDataService(subscriptionManager: FakeGating(allowPremium: false), httpClient: FakeHTTPClient(),
                                          cacheDirectory: directory, publishToWidget: { _ in })
        service.availableAircraft = [try premiumMetadata(), try premiumMetadata(id: "wt9-dynamic", isFree: true)]
        let premium = ["pa28-181_en.json", "pa28-181_fr.json", "pa28-181_de.json", "pa28-181_en.metadata.json",
                       "pa28-181_fr.metadata.json", "pa28-181.json"]
        let free = ["wt9-dynamic_en.json", "wt9-dynamic_en.metadata.json"]
        for name in premium + free { try Data("{}".utf8).write(to: directory.appendingPathComponent(name)) }

        service.clearPremiumCaches()

        let left = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        XCTAssertTrue(left.isDisjoint(with: premium), "left on disk: \(left.intersection(premium).sorted())")
        XCTAssertTrue(left.isSuperset(of: free), "the free aircraft's files stay")
    }

    /// A 200 the app can't read as a list (a sign-in page on an airfield's Wi-Fi, another shape, an
    /// empty list, nothing that decodes) is a failure: the list on screen and the copy on disk stay. It
    /// used to empty both, so the picker, the widget and the mass and balance lookup lost every
    /// aircraft, offline too, until a good answer came. (review ST11-33)
    func testAnAnswerThatIsNoListKeepsTheLastGoodList() async throws {
        let directory = makeTestDirectory()
        var answer = Self.list(hasAccess: true)
        let http = RoutedHTTPClient { request in
            request.url?.path.hasSuffix("/available") == true ? answer : (404, "")
        }
        let service = AircraftDataService(subscriptionManager: FakeGating(), httpClient: http,
                                          cacheDirectory: directory, publishToWidget: { _ in })
        await service.fetchAvailableAircraft()
        let good = service.availableAircraft.map(\.id)
        XCTAssertEqual(good.count, 2)

        for body in ["<html><body>Sign in to the Wi-Fi</body></html>",
                     #"{"success":true,"data":{"planes":[]}}"#,
                     #"{"success":true,"data":{"aircraft":[]}}"#,
                     #"{"success":true,"data":{"aircraft":[{"id":5},{"name":"x"}]}}"#] {
            answer = (200, body)
            await service.fetchAvailableAircraft()
            XCTAssertEqual(service.availableAircraft.map(\.id), good, body)
            XCTAssertNotNil(service.errorMessage, "said as a failure: \(body)")
            let offline = AircraftDataService(subscriptionManager: FakeGating(), httpClient: RoutedHTTPClient { _ in (503, "") },
                                              cacheDirectory: directory, publishToWidget: { _ in })
            XCTAssertEqual(offline.availableAircraft.map(\.id), good, "the copy on disk too: \(body)")
        }
    }

    /// A 403 while this device holds no entitlement either (a lapsed subscription in its grace
    /// window): the failure says Pro isn't active, and every premium aircraft locks at once, on
    /// disk too, rather than at the next list fetch.
    func testARefusalThisDeviceAgreesWithLocksPremiumAndSaysProIsNotActive() async throws {
        let directory = makeTestDirectory()
        let gating = FakeGating(allowPremium: true, noEntitlement: true)
        let http = RoutedHTTPClient { request in
            request.url?.path.hasSuffix("/available") == true ? Self.list(hasAccess: true) : Self.refusal
        }
        let service = AircraftDataService(subscriptionManager: gating, httpClient: http,
                                          cacheDirectory: directory, publishToWidget: { _ in })
        await service.fetchAvailableAircraft()
        XCTAssertTrue(service.availableAircraft.allSatisfy { $0.hasAccess })

        let result = await service.fetchChecklist(for: "pa28-181", language: "en")

        XCTAssertNil(result)
        XCTAssertEqual(service.checklistUnavailableReason, .proNotActive)
        XCTAssertEqual(gating.syncCount, 0, "nothing to verify: this device holds no entitlement")
        XCTAssertFalse(service.availableAircraft.contains { $0.hasAccess }, "every premium aircraft locks")
        XCTAssertFalse(service.availableAircraft.contains { service.canFly($0) })
        let relaunched = AircraftDataService(subscriptionManager: gating, httpClient: RoutedHTTPClient { _ in (503, "") },
                                             cacheDirectory: directory, publishToWidget: { _ in })
        XCTAssertFalse(relaunched.availableAircraft.contains { $0.hasAccess }, "an offline relaunch stays locked")
    }

    /// A 403 for an entitlement this device holds is disputed, not obeyed: the server is asked to
    /// verify it again (a fresh session token), and the second answer is the one that counts.
    /// One refusal used to lock every premium aircraft, on disk. (v6.0 review, security pass)
    func testARefusalThisDeviceDisputesIsVerifiedAgainAndRetried() async throws {
        let directory = makeTestDirectory()
        var serverAccepts = false
        let gating = FakeGating(allowPremium: true, noEntitlement: false)
        gating.onSync = { serverAccepts = true }
        let http = RoutedHTTPClient { request in
            guard let path = request.url?.path else { return (500, "") }
            if path.hasSuffix("/available") { return Self.list(hasAccess: true) }
            if path.hasSuffix("/checklist") { return serverAccepts ? Self.archerChecklist : Self.refusal }
            return (503, "")
        }
        let service = AircraftDataService(subscriptionManager: gating, httpClient: http,
                                          cacheDirectory: directory, publishToWidget: { _ in })
        await service.fetchAvailableAircraft()

        let result = await service.fetchChecklist(for: "pa28-181", language: "en")

        XCTAssertEqual(result?.id, "pa28-181", "loaded once the entitlement was verified again")
        XCTAssertEqual(gating.syncCount, 1)
        XCTAssertEqual(http.checklistRequests, 2)
        XCTAssertNil(service.checklistUnavailableReason)
        XCTAssertTrue(service.availableAircraft.allSatisfy { $0.hasAccess })
    }

    /// Still refused after verifying again: this aircraft can't load and says why, but nothing else
    /// locks, and nothing is written over the server's list on disk. A subscribed pilot offline
    /// keeps every aircraft already downloaded.
    func testARefusalThatStandsLocksNothingElseAndNothingOnDisk() async throws {
        let directory = makeTestDirectory()
        let gating = FakeGating(allowPremium: true, noEntitlement: false)
        let http = RoutedHTTPClient { request in
            request.url?.path.hasSuffix("/available") == true ? Self.list(hasAccess: true) : Self.refusal
        }
        let service = AircraftDataService(subscriptionManager: gating, httpClient: http,
                                          cacheDirectory: directory, publishToWidget: { _ in })
        await service.fetchAvailableAircraft()

        let result = await service.fetchChecklist(for: "pa28-181", language: "en")

        XCTAssertNil(result)
        XCTAssertEqual(service.checklistUnavailableReason, .proNotActive)
        XCTAssertEqual(gating.syncCount, 1)
        XCTAssertTrue(service.availableAircraft.allSatisfy { $0.hasAccess }, "one refusal doesn't lock the others")
        let relaunched = AircraftDataService(subscriptionManager: gating, httpClient: RoutedHTTPClient { _ in (503, "") },
                                             cacheDirectory: directory, publishToWidget: { _ in })
        XCTAssertTrue(relaunched.availableAircraft.allSatisfy { relaunched.canFly($0) },
                      "an offline relaunch still offers them")
    }

    /// Refusals in a row ask the server once: `/verify` is rate-limited and fails closed.
    func testRepeatedRefusalsVerifyOnlyOnce() async throws {
        let gating = FakeGating(allowPremium: true, noEntitlement: false)
        let service = makeTestAircraftDataService(subscriptionManager: gating,
                                                  httpClient: RoutedHTTPClient { _ in Self.refusal })
        var archer = try premiumMetadata()
        archer.hasAccess = true
        service.availableAircraft = [archer]

        _ = await service.fetchChecklist(for: "pa28-181", language: "en")
        _ = await service.fetchChecklist(for: "pa28-181", language: "en")

        XCTAssertEqual(gating.syncCount, 1)
    }

    /// After a purchase the list can come back locked because the server no longer accepts the
    /// session token, which waiting never fixes: the entitlement is verified again after the first
    /// locked answer.
    func testALockedListAfterAPurchaseVerifiesTheEntitlementAgain() async {
        var serverAccepts = false
        let gating = FakeGating(allowPremium: true, noEntitlement: false)
        gating.onSync = { serverAccepts = true }
        let http = RoutedHTTPClient { _ in Self.list(hasAccess: serverAccepts) }
        let service = makeTestAircraftDataService(subscriptionManager: gating, httpClient: http)

        await service.refetchUntilPremiumUnlocked(maxAttempts: 2)

        XCTAssertEqual(gating.syncCount, 1)
        XCTAssertTrue(service.availableAircraft.allSatisfy { $0.hasAccess })
    }

    /// Any list fetch, not only after a purchase: every premium aircraft locked while StoreKit holds
    /// an entitlement is a session token the server no longer takes (it keeps a few per purchase
    /// and pushes the oldest out). A locked aircraft can't be picked, so no checklist refusal would
    /// ever dispute it: the entitlement is verified again and the list asked for once more.
    func testALockedListThisDeviceIsEntitledToIsVerifiedAgainAndFetchedOnceMore() async {
        var serverAccepts = false
        let gating = FakeGating(allowPremium: true, noEntitlement: false)
        gating.onSync = { serverAccepts = true }
        let http = RoutedHTTPClient { _ in Self.list(hasAccess: serverAccepts) }
        let service = makeTestAircraftDataService(subscriptionManager: gating, httpClient: http)

        await service.fetchAvailableAircraft()

        XCTAssertEqual(gating.syncCount, 1)
        XCTAssertEqual(http.capturedRequests.count, 2)
        XCTAssertTrue(service.availableAircraft.allSatisfy { $0.hasAccess })
    }

    /// `/verify` is rate-limited and fails closed: a list that stays locked is disputed once per
    /// interval, shared with the checklist refusals.
    func testALockedListThatStaysLockedIsVerifiedOnlyOnce() async {
        let gating = FakeGating(allowPremium: true, noEntitlement: false)
        let http = RoutedHTTPClient { _ in Self.list(hasAccess: false) }
        let service = makeTestAircraftDataService(subscriptionManager: gating, httpClient: http)

        await service.fetchAvailableAircraft()
        await service.fetchAvailableAircraft()

        XCTAssertEqual(gating.syncCount, 1)
        XCTAssertEqual(http.capturedRequests.count, 3, "asked again once, after the one verification")
        XCTAssertFalse(service.availableAircraft.contains { $0.hasAccess })
    }

    /// A free user's list is locked, and that is the right answer: nothing to verify, no second fetch.
    func testALockedListWithoutAnEntitlementIsNotDisputed() async {
        let gating = FakeGating(allowPremium: false)
        let http = RoutedHTTPClient { _ in Self.list(hasAccess: false) }
        let service = makeTestAircraftDataService(subscriptionManager: gating, httpClient: http)

        await service.fetchAvailableAircraft()

        XCTAssertEqual(gating.syncCount, 0)
        XCTAssertEqual(http.capturedRequests.count, 1)
    }

    func testAnUnlockedListIsNotDisputed() async {
        let gating = FakeGating(allowPremium: true, noEntitlement: false)
        let http = RoutedHTTPClient { _ in Self.list(hasAccess: true) }
        let service = makeTestAircraftDataService(subscriptionManager: gating, httpClient: http)

        await service.fetchAvailableAircraft()

        XCTAssertEqual(gating.syncCount, 0)
        XCTAssertEqual(http.capturedRequests.count, 1)
    }

    func testAnyOtherFailureIsUnreachable() async throws {
        let http = FakeHTTPClient(responseData: Data("oops".utf8), statusCode: 503)
        let service = makeTestAircraftDataService(subscriptionManager: FakeGating(allowPremium: true), httpClient: http)
        var archer = try premiumMetadata()
        archer.hasAccess = true
        service.availableAircraft = [archer]

        _ = await service.fetchChecklist(for: "pa28-181", language: "en")

        XCTAssertEqual(service.checklistUnavailableReason, .unreachable)
        XCTAssertTrue(service.availableAircraft[0].hasAccess, "a server error says nothing about the subscription")
    }

    func testThisDeviceSayingNoIsProNotActive() async throws {
        let service = makeTestAircraftDataService(subscriptionManager: FakeGating(allowPremium: false),
                                                  httpClient: FakeHTTPClient())
        service.availableAircraft = [try premiumMetadata()]
        _ = await service.fetchChecklist(for: "pa28-181", language: "en")
        XCTAssertEqual(service.checklistUnavailableReason, .proNotActive)
    }

    // MARK: - PR-41: additive language-fallback fields

    func testChecklistDecodesAdditiveLanguageFallbackFields() throws {
        let json = """
        {"id":"cap10-c","aircraftType":"CAP10","registration":"HB-SAX","modelName":"CAP 10C",
         "shortModelName":"CAP10","aeroclub":null,"version":"1.0","lastUpdated":"2025","isFree":false,
         "stallSpeed":50,"pageCount":4,"hasParachute":false,
         "language":"fr","requestedLanguage":"en","languageFallback":true,
         "crosswindLimits":{"takeoff":"15 kt","landing":"15 kt"},"speeds":[],
         "targetSpeeds":{},"learningModeVisibleCount":{},"phases":{}}
        """
        let c = try JSONDecoder().decode(RemoteAircraftChecklist.self, from: Data(json.utf8))
        XCTAssertEqual(c.language, "fr")
        XCTAssertEqual(c.requestedLanguage, "en")
        XCTAssertEqual(c.languageFallback, true)
    }

    func testChecklistOmittingLanguageFieldsStaysBackwardCompatible() throws {
        // An older server response / bundled JSON without the additive fields decodes to nil.
        let json = """
        {"id":"wt9-dynamic","aircraftType":"WT9","registration":"F-HVXA","modelName":"WT9",
         "shortModelName":"WT9","aeroclub":null,"version":"2.1e","lastUpdated":"2025","isFree":true,
         "stallSpeed":42,"pageCount":4,"hasParachute":true,
         "crosswindLimits":{"takeoff":"14 kt","landing":"16 kt"},"speeds":[],
         "targetSpeeds":{},"learningModeVisibleCount":{},"phases":{}}
        """
        let c = try JSONDecoder().decode(RemoteAircraftChecklist.self, from: Data(json.utf8))
        XCTAssertNil(c.language)
        XCTAssertNil(c.languageFallback)
    }

    func testLanguageDisplayName() {
        XCTAssertEqual(AppState.languageDisplayName("fr"), "Français")
        XCTAssertEqual(AppState.languageDisplayName("en"), "English")
        XCTAssertEqual(AppState.languageDisplayName("xx"), "XX")
    }

    // MARK: - PR-17: additive per-registration listing

    func testMetadataDecodesRegistrationsArray() throws {
        let json = """
        {"id":"dr400-140b","aircraftType":"DR400","registration":"HB-KFD","modelName":"Robin DR400",
         "shortModelName":"DR400","aeroclub":"Lausanne Aéroclub","version":"1.0","lastUpdated":"2025",
         "isFree":false,"stallSpeed":50,"pageCount":4,"hasAccess":true,
         "registrations":[
           {"registration":"HB-KFD","modelName":"Robin DR400","shortModelName":"DR400","aeroclub":null,"version":"1.0","lastUpdated":"2025","availableLanguages":["en","fr"]},
           {"registration":"HB-KFI","modelName":"Robin DR400","shortModelName":"DR400","aeroclub":null,"version":"1.0","lastUpdated":"2025","availableLanguages":["en","fr"]}
         ]}
        """
        let m = try JSONDecoder().decode(RemoteAircraftMetadata.self, from: Data(json.utf8))
        XCTAssertEqual(m.registration, "HB-KFD", "Top-level stays the first registration")
        XCTAssertEqual(m.registrations?.map { $0.registration }, ["HB-KFD", "HB-KFI"])
    }

    func testMetadataOmittingRegistrationsStaysBackwardCompatible() throws {
        let json = """
        {"id":"pa28-181","aircraftType":"PA28","registration":"HB-PFA","modelName":"Piper Archer II",
         "shortModelName":"PA-28-181","aeroclub":null,"version":"1.0","lastUpdated":"2025",
         "isFree":false,"stallSpeed":53,"pageCount":4,"hasAccess":false}
        """
        let m = try JSONDecoder().decode(RemoteAircraftMetadata.self, from: Data(json.utf8))
        XCTAssertNil(m.registrations)
    }

    // MARK: - Per-registration expansion (each tail is its own selectable aircraft)

    private func multiRegMetadata() throws -> RemoteAircraftMetadata {
        try JSONDecoder().decode(RemoteAircraftMetadata.self, from: Data(#"""
        {"id":"dr400-140b-gvmn","aircraftType":"DR400","registration":"HB-KFO",
         "modelName":"Robin DR400/140B","shortModelName":"DR400-140B",
         "aeroclub":"Groupe de Vol à Moteur Neuchâtel","version":"9","lastUpdated":"January 2023",
         "isFree":false,"stallSpeed":54,"pageCount":4,"hasAccess":true,
         "registrations":[
           {"registration":"HB-KFO","modelName":"Robin DR400/140B","shortModelName":"DR400-140B","aeroclub":"Groupe de Vol à Moteur Neuchâtel","version":"9","lastUpdated":"January 2023","availableLanguages":["en"]},
           {"registration":"HB-KFP","modelName":"Robin DR400/140B","shortModelName":"DR400-140B","aeroclub":"Groupe de Vol à Moteur Neuchâtel","version":"9","lastUpdated":"January 2023","availableLanguages":["en"]}
         ]}
        """#.utf8))
    }

    func testTokenSplitRoundTrip() {
        let token = AircraftRegistrationToken.make(aircraftId: "dr400-140b-gvmn", registration: "HB-KFP")
        XCTAssertEqual(token, "dr400-140b-gvmn~HB-KFP")
        let (id, reg) = AircraftRegistrationToken.split(token)
        XCTAssertEqual(id, "dr400-140b-gvmn")
        XCTAssertEqual(reg, "HB-KFP")
    }

    func testTokenSplitPassesPlainIdThrough() {
        let (id, reg) = AircraftRegistrationToken.split("pa28-181")
        XCTAssertEqual(id, "pa28-181")
        XCTAssertNil(reg)
    }

    /// '~' survives a widget deep-link URL unencoded — '#' (the previous candidate) would have
    /// been parsed as a fragment and silently truncated the aircraft query parameter.
    func testTokenSurvivesDeepLinkURL() {
        let token = AircraftRegistrationToken.make(aircraftId: "dr400-140b-gvmn", registration: "HB-KFP")
        let url = URL(string: "aerocheck://start-flight?aircraft=\(token)")
        let value = URLComponents(url: url!, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "aircraft" })?.value
        XCTAssertEqual(value, token)
    }

    func testExpansionYieldsOneEntryPerTail() throws {
        let expanded = try multiRegMetadata().expandedPerRegistration()

        XCTAssertEqual(expanded.count, 2)
        // First tail keeps the plain server id so existing selections/caches stay valid.
        XCTAssertEqual(expanded[0].id, "dr400-140b-gvmn")
        XCTAssertEqual(expanded[0].registration, "HB-KFO")
        // Additional tails get the composite token and their own metadata.
        XCTAssertEqual(expanded[1].id, "dr400-140b-gvmn~HB-KFP")
        XCTAssertEqual(expanded[1].registration, "HB-KFP")
        XCTAssertEqual(expanded[1].hasAccess, true)
        XCTAssertEqual(expanded[1].isFree, false)
        XCTAssertEqual(expanded[1].availableLanguages, ["en"])
    }

    func testExpansionIsIdempotentAndPassesSingletonsThrough() throws {
        // Single/absent registrations array → unchanged.
        let single = try premiumMetadata()
        XCTAssertEqual(single.expandedPerRegistration(), [single])
        // Expanded entries carry registrations == nil, so re-expanding is a no-op (cached
        // metadata written after expansion must not multiply).
        let expanded = try multiRegMetadata().expandedPerRegistration()
        XCTAssertEqual(expanded.flatMap { $0.expandedPerRegistration() }, expanded)
    }

    /// A tail token flows out of the service as path id + `reg` query, so the server serves that
    /// tail's own file (checklist and version endpoints).
    func testTailTokenBecomesRegQueryParameter() async throws {
        let checklistJSON = #"""
        {"success":true,"data":{"id":"dr400-140b-gvmn","aircraftType":"DR400",
         "registration":"HB-KFP","modelName":"Robin DR400/140B","shortModelName":"DR400-140B",
         "aeroclub":null,"version":"9","lastUpdated":"January 2023","isFree":false,"stallSpeed":54,
         "pageCount":4,"hasParachute":false,"language":"en","requestedLanguage":"en",
         "languageFallback":false,"crosswindLimits":{"takeoff":"22 kt","landing":"22 kt"},
         "speeds":[],"targetSpeeds":{},"learningModeVisibleCount":{},"phases":{}}}
        """#
        let http = FakeHTTPClient(responseData: Data(checklistJSON.utf8))
        let service = makeTestAircraftDataService(
            subscriptionManager: FakeGating(), httpClient: http
        )
        service.availableAircraft = try multiRegMetadata().expandedPerRegistration()
        // Unique cache key per test run isn't needed: assert on the outbound URLs, not the cache.
        let token = "dr400-140b-gvmn~HB-KFP"
        service.clearCache(for: token)
        defer { service.clearCache(for: token) }

        let checklist = await service.fetchChecklist(for: token)

        XCTAssertEqual(checklist?.registration, "HB-KFP")
        let urls = http.capturedRequests.compactMap { $0.url?.absoluteString }
        XCTAssertFalse(urls.isEmpty)
        for url in urls {
            XCTAssertTrue(url.contains("/aircraft/dr400-140b-gvmn/"),
                          "Path must use the base id, got \(url)")
            XCTAssertTrue(url.contains("reg=HB-KFP"), "Tail must be requested via reg=, got \(url)")
            XCTAssertFalse(url.contains("~"), "The token separator must never reach the URL: \(url)")
        }
    }

    /// A plain (first-tail or single-reg) id keeps today's URL shape — no reg parameter.
    func testPlainIdOmitsRegQueryParameter() async throws {
        let checklistJSON = #"""
        {"success":true,"data":{"id":"dr400-140b-gvmn","aircraftType":"DR400",
         "registration":"HB-KFO","modelName":"Robin DR400/140B","shortModelName":"DR400-140B",
         "aeroclub":null,"version":"9","lastUpdated":"January 2023","isFree":false,"stallSpeed":54,
         "pageCount":4,"hasParachute":false,"language":"en","requestedLanguage":"en",
         "languageFallback":false,"crosswindLimits":{"takeoff":"22 kt","landing":"22 kt"},
         "speeds":[],"targetSpeeds":{},"learningModeVisibleCount":{},"phases":{}}}
        """#
        let http = FakeHTTPClient(responseData: Data(checklistJSON.utf8))
        let service = makeTestAircraftDataService(
            subscriptionManager: FakeGating(), httpClient: http
        )
        service.availableAircraft = try multiRegMetadata().expandedPerRegistration()
        service.clearCache(for: "dr400-140b-gvmn")
        defer { service.clearCache(for: "dr400-140b-gvmn") }

        let checklist = await service.fetchChecklist(for: "dr400-140b-gvmn")

        XCTAssertEqual(checklist?.registration, "HB-KFO")
        let urls = http.capturedRequests.compactMap { $0.url?.absoluteString }
        XCTAssertFalse(urls.isEmpty)
        for url in urls {
            XCTAssertFalse(url.contains("reg="), "Plain id must not send a reg parameter: \(url)")
        }
    }

    // MARK: - Aircraft id validation (SA-23)
    //
    // The id reaches two sinks that both trusted it: a filesystem path component
    // (cacheDirectory.appendingPathComponent("\(id).json")) and a URL path segment. It arrives from
    // the API *and* from a synced CloudKit Settings record, whose clampedForIngest() validated no
    // string at all — so `../../../Documents/leak` resolved outside the cache and inside the
    // UIFileSharingEnabled-exposed Documents folder. `.urlPathAllowed` preserves `/` and `..`, so
    // percent-encoding did not stop it either.

    func testWellFormedIdsAreAccepted() {
        for id in ["wt9-dynamic", "pa28-181", "dr400-140b-gvmn", "dr400-140b-gvmn~HB-KFP",
                   "a", "PS28_Cruiser", "id.with.dots"] {
            XCTAssertTrue(AircraftRegistrationToken.isWellFormed(id), "should accept \(id)")
        }
    }

    func testPathTraversalIsRejected() {
        for id in ["../../../Documents/leak", "..", "../x", "a/b", "a\\b",
                   "wt9/../../etc/passwd", "foo/bar~REG"] {
            XCTAssertFalse(AircraftRegistrationToken.isWellFormed(id), "should reject \(id)")
        }
    }

    func testHiddenFilesAndEmptyPartsAreRejected() {
        for id in ["", ".hidden", "~", "~REG", "wt9~", ".", "a~b~c"] {
            XCTAssertFalse(AircraftRegistrationToken.isWellFormed(id), "should reject \(id)")
        }
    }

    func testCharactersNeedingEncodingAreRejected() {
        for id in ["a b", "a?b", "a#b", "a%2e%2e", "a&b=1", "a\u{0000}b", "é"] {
            XCTAssertFalse(AircraftRegistrationToken.isWellFormed(id), "should reject \(id)")
        }
    }

    func testOverlongIdsAreRejected() {
        XCTAssertTrue(AircraftRegistrationToken.isWellFormed(String(repeating: "a", count: 64)))
        XCTAssertFalse(AircraftRegistrationToken.isWellFormed(String(repeating: "a", count: 65)))
    }

    // MARK: - Data & Storage checklist listing (v4.4.0 device-test feedback)

    /// An owned aircraft with no cached checklist is LISTED, flagged undownloaded — it is not dropped.
    ///
    /// Dropping it is what made Data & Storage under-report: nothing fetches a premium checklist until
    /// its aircraft is selected, so a device that had opened seven of fifteen owned aircraft listed
    /// seven, with nothing on screen to distinguish "you don't own the rest" from "the rest aren't on
    /// this device". Those are opposite answers to the question a pilot asks that screen before losing
    /// signal.
    func testOwnedButUndownloadedChecklistIsListedAsMissing() async throws {
        let service = makeTestAircraftDataService(subscriptionManager: FakeGating(), httpClient: FakeHTTPClient())
        var owned = try premiumMetadata(id: Self.unusedAircraftId)
        owned.hasAccess = true
        service.availableAircraft = [owned]
        service.clearCache(for: Self.unusedAircraftId)

        let listed = service.getAllCachedAircraft()

        let entry = try XCTUnwrap(listed.first { $0.aircraftId == Self.unusedAircraftId },
                                  "an owned aircraft must appear even with nothing cached")
        XCTAssertFalse(entry.isDownloaded)
        XCTAssertTrue(entry.isPremium)
        XCTAssertEqual(entry.registration, "HB-PFA")
    }

    /// The mirror image: an aircraft the user does NOT own and has nothing cached for stays off the
    /// list entirely. This screen inventories the user's own offline data — padding it with the rest
    /// of the catalogue would turn a storage inventory into an advert.
    func testUnownedAircraftWithNoCacheIsNotListed() async throws {
        let service = makeTestAircraftDataService(subscriptionManager: FakeGating(), httpClient: FakeHTTPClient())
        service.availableAircraft = [try premiumMetadata(id: Self.unusedAircraftId)]   // hasAccess: false
        service.clearCache(for: Self.unusedAircraftId)

        XCTAssertFalse(service.getAllCachedAircraft().contains { $0.aircraftId == Self.unusedAircraftId })
    }

    func testIngestClampNullsOutAnUnsafeAircraftId() {
        var settings = AppSettings()
        settings.selectedRemoteAircraftId = "../../../Documents/leak"
        XCTAssertNil(settings.clampedForIngest().selectedRemoteAircraftId,
                     "a traversal id from a synced record must not be applied")

        settings.selectedRemoteAircraftId = "pa28-181"
        XCTAssertEqual(settings.clampedForIngest().selectedRemoteAircraftId, "pa28-181",
                       "a legitimate id must survive ingest")
    }

    /// A link that connects and never answers: each request ends in a timeout after `hang` seconds, once `hangs`.
    final class HangingHTTPClient: HTTPClient {
        var hangs = false
        let hang: TimeInterval
        let answer: (URLRequest) -> (status: Int, body: String)
        init(hang: TimeInterval, answer: @escaping (URLRequest) -> (status: Int, body: String)) {
            self.hang = hang
            self.answer = answer
        }
        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            if hangs {
                try? await Task.sleep(nanoseconds: UInt64(hang * 1_000_000_000))
                throw URLError(.timedOut)
            }
            let (status, body) = answer(request)
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    /// START's checklist load with a cache more than a day old, on a link that connects and never answers: the copy
    /// on the device within a few seconds. The update check, retried with 10 s timeouts, held START for about 40 s
    /// for a checklist already there. (review PF11-05)
    func testAnExpiredCacheIsUsedWithinSecondsWhenTheLinkHangs() async throws {
        let directory = makeTestDirectory().appendingPathComponent("Checklists", isDirectory: true)
        let http = HangingHTTPClient(hang: 12) { request in
            request.url?.path.hasSuffix("/checklist") == true ? Self.archerChecklist : (404, "{}")
        }
        let service = AircraftDataService(subscriptionManager: FakeGating(), httpClient: http,
                                          cacheDirectory: directory, publishToWidget: { _ in })
        let first = await service.fetchChecklist(for: "pa28-181", language: "en")
        XCTAssertNotNil(first, "fetched and cached")
        let cached = directory.appendingPathComponent("pa28-181_en.json")
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-2 * 86_400)],
                                              ofItemAtPath: cached.path)
        XCTAssertFalse(service.isCacheValid(aircraftId: "pa28-181_en"), "a day old: expired")

        http.hangs = true
        let started = Date()
        let served = await service.fetchChecklist(for: "pa28-181", language: "en")
        let waited = Date().timeIntervalSince(started)
        XCTAssertEqual(served?.id, "pa28-181", "the copy on the device")
        XCTAssertLessThan(waited, AircraftDataService.expiredCacheCheckWait + 2, "within a few seconds, not \(Int(waited)) s")
    }
}
