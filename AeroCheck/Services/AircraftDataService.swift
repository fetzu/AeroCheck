import Foundation
import CryptoKit

/// Narrow seam over the subscription state `AircraftDataService` needs, so its premium-gating logic
/// can be exercised with a fake instead of a live `SubscriptionManager` + StoreKit. (ARCH-12)
@MainActor
protocol SubscriptionGating {
    func getUserID() async -> String?
    /// Credential for `Authorization: Bearer …`: the minted session token, or nil (no header).
    /// (SEC-C3, S9-39)
    func getAuthCredential() async -> String?
    func shouldAllowPremiumAccess() -> Bool
    /// True only when premium access is DEFINITIVELY denied (status resolved, not subscribed, no
    /// valid grace window). Used for the cache-DESTROYING decision so a transient cold-launch state
    /// can't wipe the offline checklist. (PR-05)
    func isPremiumAccessDefinitivelyDenied() -> Bool
    /// True when this device has looked and holds no entitlement: StoreKit has resolved and found
    /// none, whether or not a grace window is still running. A status still resolving is not this.
    /// Decides whether a server refusal is agreed with (lock the aircraft) or disputed (ask again).
    func holdsNoEntitlement() -> Bool
    /// Has the server verify this device's entitlement again: a fresh session token, or the current
    /// one handed back while the server still accepts it.
    func syncWithServer() async
    /// Whether StoreKit holds a verified Pro entitlement right now, however far the subscription
    /// status has resolved. Decides whether a locked aircraft list is disputed.
    func holdsVerifiedEntitlement() async -> Bool
}

extension SubscriptionGating {
    /// Default for test fakes, whose user id stands in for a minted token.
    func getAuthCredential() async -> String? { await getUserID() }

    /// Conservative default for conformers without richer state (e.g. test fakes): defer to the
    /// access check. `SubscriptionManager` overrides this to avoid clearing caches mid-load. (PR-05)
    func isPremiumAccessDefinitivelyDenied() -> Bool { !shouldAllowPremiumAccess() }

    /// Default for conformers without a StoreKit status (e.g. test fakes): defer to the access check.
    func holdsNoEntitlement() -> Bool { !shouldAllowPremiumAccess() }

    /// Default for conformers with nothing to verify (e.g. test fakes).
    func syncWithServer() async {}

    /// Default for conformers without StoreKit (e.g. test fakes): the opposite of holding none.
    func holdsVerifiedEntitlement() async -> Bool { !holdsNoEntitlement() }
}

extension SubscriptionManager: SubscriptionGating {}

/// Narrow seam over the network transport, so cache/version-comparison logic can be tested with
/// canned responses instead of `URLSession.shared`. `@MainActor` to match the (already main-actor)
/// call/decode sites in `AircraftDataService` and avoid `Sendable` ceremony on the fakes. (ARCH-12)
@MainActor
protocol HTTPClient {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: HTTPClient {
    // Explicit witness: URLSession's `data(for:delegate:)` (delegate defaulted) does not satisfy the
    // protocol's `data(for:)` requirement on its own.
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try await data(for: request, delegate: nil)
    }
}

/// Default `HTTPClient` for this service: the shared `ExternalRequest` path. (SEC-C35)
///
/// The three fetch sites here called the injected client directly, and the default was
/// `URLSession.shared` — so the aircraft-list and checklist downloads were the only external
/// fetches in the app with NO response-size ceiling, while every other service went through
/// `ExternalRequest`. A checklist fetch can happen mid-flight (widget/deep-link start), so the
/// unbounded buffer was reachable at the worst possible moment. Fixing the DEFAULT rather than the
/// call sites keeps the `HTTPClient` seam intact for tests.
nonisolated struct SizeLimitedHTTPClient: HTTPClient {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let (data, response) = try await ExternalRequest.data(for: request)
        return (data, response)
    }
}

/// Service for fetching and caching aircraft checklist data from the API
@MainActor
class AircraftDataService: ObservableObject {

    // MARK: - Published Properties

    /// Available aircraft from the server
    @Published var availableAircraft: [RemoteAircraftMetadata] = []

    /// Whether data is loading
    @Published var isLoading = false

    /// Error message
    @Published var errorMessage: String?

    /// Last sync timestamp
    @Published var lastSyncDate: Date?

    /// Incremented when a checklist is updated in the background, so views can reload
    @Published var checklistUpdateCount: Int = 0

    /// Goes up when a registration's mass and balance file changes on this device, so a sheet showing it
    /// reads it again. (6.11.0)
    @Published private(set) var massBalanceChangeCount: Int = 0

    /// Why the last premium checklist couldn't be loaded, so a refused flight start can say why
    /// instead of "check your connection and subscription". nil after a load that worked.
    /// (on-device review #4, point 1)
    @Published private(set) var checklistUnavailableReason: ChecklistUnavailableReason?

    /// When this device last had the server verify its entitlement again after a refusal it
    /// disputes. At most once per `entitlementResyncInterval`, so a run of refusals can't hammer
    /// `/verify`, which is rate-limited and fails closed.
    private var lastEntitlementResync: Date?
    static let entitlementResyncInterval: TimeInterval = 5 * 60

    // MARK: - Private Properties

    private let apiBaseURL: String
    private let gating: SubscriptionGating
    private let httpClient: HTTPClient
    private let cacheDirectory: URL
    /// Hands the owned-aircraft list to the home-screen widget (the App Group).
    private let publishToWidget: ([RemoteAircraftMetadata]) -> Void
    /// F-HVXA's mass and balance file as this build ships it (6.11.1), injectable so a test decides
    /// whether a build has one.
    private let bundledMassBalance: AircraftMassBalance?
    private let fileManager = FileManager.default

    // MARK: - Initialization

    /// `subscriptionManager` and `httpClient` are injected as protocols (defaulting to the real
    /// implementations) so production wiring is unchanged but tests can supply fakes. (ARCH-12)
    ///
    /// `cacheDirectory` and `publishToWidget` are injectable for the same reason, and because the
    /// test host IS the app: on the defaults, a test cached an empty aircraft list over the real one,
    /// cleared the real premium checklists, and republished the real widget with only the WT9.
    init(
        apiBaseURL: String = APIConfig.baseURL,
        subscriptionManager: SubscriptionGating,
        httpClient: HTTPClient = SizeLimitedHTTPClient(),
        cacheDirectory: URL? = nil,
        publishToWidget: @escaping ([RemoteAircraftMetadata]) -> Void = WidgetBridge.publish(available:),
        bundledMassBalance: AircraftMassBalance? = AircraftDataService.loadBundledMassBalance()
    ) {
        self.apiBaseURL = apiBaseURL
        self.gating = subscriptionManager
        self.httpClient = httpClient
        self.publishToWidget = publishToWidget
        self.bundledMassBalance = bundledMassBalance

        // Set up cache directory
        if let cacheDirectory {
            self.cacheDirectory = cacheDirectory
        } else {
            let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.cacheDirectory = appSupport.appendingPathComponent("AeroCheck/Checklists", isDirectory: true)
        }

        // Create cache directory if needed
        try? fileManager.createDirectory(at: self.cacheDirectory, withIntermediateDirectories: true)

        // SA-22: keep the paywalled checklist cache OUT of device backups. Application Support is
        // included in backups (only Library/Caches and tmp are excluded), so without this an
        // ordinary unencrypted Finder/iTunes backup of a subscriber's iPad contains every premium
        // checklist as plaintext JSON — no jailbreak, just a backup extractor. Nothing is lost by
        // excluding it: the cache is fully re-downloadable.
        var excludeFromBackup = URLResourceValues()
        excludeFromBackup.isExcludedFromBackup = true
        var cacheDirectoryURL = self.cacheDirectory
        try? cacheDirectoryURL.setResourceValues(excludeFromBackup)

        // Load cached data first
        loadCachedMetadata()

        // Seed the home-screen widget with the owned-aircraft list from cache so it's correct
        // even before the first network fetch completes.
        publishToWidget(availableAircraft)
    }

    // MARK: - Public Methods

    /// Fetches the list of available aircraft from the server
    func fetchAvailableAircraft() async {
        isLoading = true
        errorMessage = nil

        defer { isLoading = false }

        do {
            var aircraft = try await fetchAircraftList()
            if await disputeLockedList(aircraft), let again = try? await fetchAircraftList() {
                aircraft = again
            }
            self.availableAircraft = aircraft
            self.lastSyncDate = Date()

            // Cache the metadata
            cacheMetadata(aircraft)

            // The list says which mass and balance files exist and at which revision. (6.11.0)
            await refreshMassBalanceFiles()

        } catch {
            errorMessage = "Failed to fetch aircraft: \(error.localizedDescription)"
            AppLog.aircraftData.debugLine("Failed to fetch aircraft list: \(error)")

            // Fall back to cached data
            loadCachedMetadata()
        }

        // Refresh the widget's owned-aircraft list to reflect the latest access state. (UX-07)
        publishToWidget(availableAircraft)
    }

    /// After a purchase, the server's entitlement write can lag the client's StoreKit confirmation, so
    /// a single refetch can still return the locked list ("bought it but still locked"). Retry a few
    /// times with backoff until at least one premium aircraft reports access — then stop. If it never
    /// unlocks within the attempts, the periodic check / next launch reconciles. (premium reliability)
    ///
    /// When the list still comes back locked while this device holds an entitlement, the server is
    /// asked to verify it again before the next attempt: a session token it no longer accepts looks
    /// exactly like a lagging write, and waiting never fixes that one.
    func refetchUntilPremiumUnlocked(maxAttempts: Int = 4) async {
        let attempts = max(1, maxAttempts)
        for attempt in 1...attempts {
            await fetchAvailableAircraft()
            if availableAircraft.contains(where: { !$0.isFree && $0.hasAccess }) {
                AppLog.aircraftData.debugLine("Premium unlocked after \(attempt) fetch attempt(s)")
                return
            }
            if attempt == 1 { await resyncEntitlementIfDisputed() }
            if attempt < attempts {
                // 1.5s, 3s, 4.5s — enough for the edge KV write to propagate without a long hang.
                try? await Task.sleep(for: .seconds(Double(attempt) * 1.5))
            }
        }
        AppLog.aircraftData.debugLine("Premium still locked after \(attempts) attempt(s); periodic check will reconcile")
    }

    /// Whether the pilot can fly this aircraft now: free, or premium with Pro active on BOTH sides —
    /// the server's `hasAccess` from the last list fetch, and this device's StoreKit status.
    ///
    /// Either alone was trusted before, in different places: the aircraft lists and the start check
    /// read `hasAccess`, the checklist load read StoreKit. When a subscription lapsed between two list
    /// fetches, the lists kept offering the aircraft, the start check passed, and the load then
    /// refused it with "check your connection and subscription". (on-device review #4, point 1)
    func canFly(_ aircraft: RemoteAircraftMetadata) -> Bool {
        aircraft.isFree || (aircraft.hasAccess && !gating.isPremiumAccessDefinitivelyDenied())
    }

    /// The server refused a premium checklist (403) and this device agrees: it holds no entitlement
    /// either (a grace window may still be running). Lock every premium aircraft now rather than
    /// waiting for the next list fetch; a purchase or restore refetches the list and unlocks them.
    ///
    /// Only then. A refusal used to lock every aircraft, on disk, whatever this device held. Right
    /// after a purchase the server's entitlement write can trail StoreKit, and a session token can be
    /// lost with a device restore; one refusal then locked a subscribed pilot out of every aircraft
    /// already downloaded, and an offline relaunch kept them locked. (v6.0 review, security pass)
    private func lockPremiumAircraft() {
        for index in availableAircraft.indices where !availableAircraft[index].isFree {
            availableAircraft[index].hasAccess = false
        }
        // Kept on disk too: an offline relaunch reads the cached list, which would unlock them again.
        cacheMetadata(availableAircraft)
        publishToWidget(availableAircraft)
    }

    /// Has the server verify this device's entitlement again when it refuses premium content that
    /// this device holds an entitlement for (or is still resolving). Returns whether it asked:
    /// never when the device agrees there is none, and at most once per `entitlementResyncInterval`.
    @discardableResult
    private func resyncEntitlementIfDisputed() async -> Bool {
        guard !gating.holdsNoEntitlement() else { return false }
        if let last = lastEntitlementResync,
           Date().timeIntervalSince(last) < Self.entitlementResyncInterval { return false }
        lastEntitlementResync = Date()
        AppLog.aircraftData.debugLine("Server refused premium access this device holds; verifying the entitlement again")
        await gating.syncWithServer()
        return true
    }

    /// The list came back with every premium aircraft locked while StoreKit holds an entitlement.
    ///
    /// That is the server no longer taking this device's session token (it keeps a few per
    /// purchase and pushes the oldest out), or a purchase it never recorded. Waiting fixes neither,
    /// and a locked aircraft can't be picked, so the checklist refusal that would dispute it never
    /// comes. So the entitlement is verified again here, as for a disputed checklist, and under the
    /// same throttle. Returns whether it was, i.e. whether the list is worth asking for again.
    private func disputeLockedList(_ list: [RemoteAircraftMetadata]) async -> Bool {
        let premium = list.filter { !$0.isFree }
        guard !premium.isEmpty, !premium.contains(where: { $0.hasAccess }) else { return false }
        guard await gating.holdsVerifiedEntitlement() else { return false }
        return await resyncEntitlementIfDisputed()
    }

    /// A checklist from the server, asked for a second time once the entitlement has been verified
    /// again if the first answer was a refusal this device disputes.
    private func fetchChecklistFromServerResyncing(aircraftId: String, language: String?) async throws
        -> RemoteAircraftChecklist {
        do {
            return try await fetchChecklistFromServer(aircraftId: aircraftId, language: language)
        } catch AircraftDataError.accessDenied {
            guard await resyncEntitlementIfDisputed() else { throw AircraftDataError.accessDenied }
            return try await fetchChecklistFromServer(aircraftId: aircraftId, language: language)
        }
    }

    /// Fetches a specific aircraft checklist
    /// For bundled aircraft (like WT9), prefers API version if newer, falls back to bundled version
    /// - Parameters:
    ///   - aircraftId: The aircraft identifier
    ///   - language: The language for checklist content (default: nil, uses server default)
    func fetchChecklist(for aircraftId: String, language: String? = nil) async -> RemoteAircraftChecklist? {
        // Create cache key that includes language
        let cacheKey = language != nil ? "\(aircraftId)_\(language!)" : aircraftId

        // SEC-05 (defense-in-depth — the server gate is authoritative): for a known premium
        // aircraft, drop the cached content ONLY once the entitlement is DEFINITIVELY lapsed.
        // PR-05: this previously used !shouldAllowPremiumAccess(), which is also false during the
        // transient cold-launch window (status still .unknown, grace not yet loaded) and for a
        // subscribed user whose last server verification is merely stale — so a widget/deep-link
        // flight start could destroy the only offline copy of the checklist and lock the pilot out
        // mid-flight. isPremiumAccessDefinitivelyDenied() never fires on those transient states, so
        // an uncertain status now serves the cached checklist instead of clearing it.
        if let meta = availableAircraft.first(where: { $0.id == aircraftId }), !meta.isFree,
           gating.isPremiumAccessDefinitivelyDenied() {
            AppLog.aircraftData.debugLine("Premium access definitively denied for \(aircraftId); withholding checklist and clearing cache")
            clearCache(for: cacheKey)
            checklistUnavailableReason = .proNotActive
            return nil
        }
        checklistUnavailableReason = nil

        // Check cache first
        if let cached = loadCachedChecklist(aircraftId: cacheKey) {
            if !isCacheValid(aircraftId: cacheKey) {
                // Expired: the update check gets a few seconds, then the copy on the device is used and the check
                // goes on behind. Its retries (four 10 s timeouts and their back-off) held START for about 40 s on
                // a ramp link that connects and never answers, for a checklist already here. (review PF11-05)
                AppLog.aircraftData.debugLine("Cache expired for \(cacheKey), checking for updates")
                let check = Task { [weak self] () -> Void in await self?.checkForUpdate(aircraftId: aircraftId, language: language) }
                if !(await Self.finishes(check, within: Self.expiredCacheCheckWait)) {
                    AppLog.aircraftData.debugLine("Update check for \(cacheKey) still running: the cached copy is used")
                    return cached
                }
                // Done in time: the (possibly updated) copy; one the check removed is fetched below, as before.
                if let updated = loadCachedChecklist(aircraftId: cacheKey) {
                    return updated
                }
            } else {
                AppLog.aircraftData.debugLine("Using cached checklist for \(cacheKey)")

                // Check for updates in background - will increment checklistUpdateCount if found
                Task { [weak self] in
                    await self?.checkForUpdate(aircraftId: aircraftId, language: language)
                }
                return cached
            }
        }

        // Fetch from server
        do {
            // First get version info for checksum
            let versionInfo = try? await fetchVersion(aircraftId: aircraftId, language: language)
            let checklist = try await fetchChecklistFromServerResyncing(aircraftId: aircraftId, language: language)

            // RES-13: these are two SEPARATE requests, and their results were paired and cached
            // without ever checking they describe the same revision. A deploy landing between them —
            // or a stale edge cache on one of the two — stores this content under that checksum, and
            // because the update check compares checksums first, the mismatched pair then compares
            // equal forever: the stale checklist is never refreshed.
            //
            // Dropping the checksum on a mismatch costs nothing (the next check falls back to
            // version comparison, which is correct) and cannot poison the cache.
            //
            // Note this is a consistency check, not an integrity one: the client cannot recompute
            // the server's digest, which is taken over the server's own checklist object rather than
            // the response body the client receives. On-disk integrity is covered separately by
            // `CacheMetadata.contentHash` (SEC-C30).
            let trustedChecksum: String? = {
                guard let info = versionInfo else { return nil }
                guard info.version == checklist.version else {
                    AppLog.aircraftData.debugLine(
                        "Version/checklist disagree for \(cacheKey) (\(info.version) vs \(checklist.version)); caching without a checksum")
                    return nil
                }
                return info.checksum
            }()

            // For bundled aircraft, compare against bundled version for the same language
            if BundledChecklistService.isBundled(aircraftId: aircraftId) {
                // Get bundled checklist for the requested language (or default)
                if let bundled = BundledChecklistService.loadBundledChecklist(for: aircraftId, language: language) {
                    if BundledChecklistService.isNewer(checklist.version, than: bundled.version) ||
                       checklist.version == bundled.version {
                        cacheChecklist(checklist, aircraftId: cacheKey, checksum: trustedChecksum)
                        AppLog.aircraftData.debugLine("API version (\(checklist.version)) cached for bundled aircraft \(cacheKey)")
                        return checklist
                    } else {
                        // API version is older than bundled - use bundled
                        AppLog.aircraftData.debugLine("API version (\(checklist.version)) older than bundled (\(bundled.version)), using bundled")
                        return bundled
                    }
                } else {
                    // Language not bundled but aircraft is bundled - this is a new language from API
                    // Cache it as it's new content not available in the bundle
                    cacheChecklist(checklist, aircraftId: cacheKey, checksum: trustedChecksum)
                    AppLog.aircraftData.debugLine("New language variant (\(language ?? "default")) from API for bundled aircraft \(aircraftId)")
                    return checklist
                }
            }

            cacheChecklist(checklist, aircraftId: cacheKey, checksum: trustedChecksum)
            AppLog.aircraftData.debugLine("Cached fresh checklist for \(cacheKey)")
            return checklist
        } catch {
            // If offline and we have cached data (even if expired), use it
            if let cached = loadCachedChecklist(aircraftId: cacheKey) {
                AppLog.aircraftData.debugLine("Using expired cache for \(cacheKey) (offline)")
                errorMessage = "Using cached data (offline)"
                return cached
            }

            // For bundled aircraft, fall back to bundled version when offline
            // Use language-aware fallback
            if BundledChecklistService.isBundled(aircraftId: aircraftId) {
                if let bundled = BundledChecklistService.loadBundledChecklist(for: aircraftId, language: language) {
                    AppLog.aircraftData.debugLine("Using bundled checklist for \(aircraftId) (\(language ?? "default")) (offline/error)")
                    return bundled
                }
            }

            errorMessage = "Failed to fetch checklist: \(error.localizedDescription)"
            AppLog.aircraftData.debugLine("Failed to fetch checklist for \(cacheKey): \(error)")
            if case AircraftDataError.accessDenied = error {
                checklistUnavailableReason = .proNotActive
                // Still refused after asking again: this aircraft can't load, but the others keep
                // what the server's list said unless this device agrees there is no entitlement.
                if gating.holdsNoEntitlement() { lockPremiumAircraft() }
            } else {
                checklistUnavailableReason = .unreachable
            }
            return nil
        }
    }

    /// Checks if an update is available for a checklist using checksum comparison
    /// For bundled aircraft, also compares against bundled version to ensure we don't downgrade
    /// - Parameters:
    ///   - aircraftId: The aircraft identifier
    ///   - language: The language for checklist content (default: nil)
    func checkForUpdate(aircraftId: String, language: String? = nil) async {
        let cacheKey = language != nil ? "\(aircraftId)_\(language!)" : aircraftId

        // For bundled aircraft, we can check for updates even without cache
        let isBundled = BundledChecklistService.isBundled(aircraftId: aircraftId)
        let cachedChecklist = loadCachedChecklist(aircraftId: cacheKey)
        // Get bundled checklist for the specific language (if available)
        let bundledChecklist = isBundled ? BundledChecklistService.loadBundledChecklist(for: aircraftId, language: language) : nil

        // Need either cached or bundled version to compare against
        // Exception: if language is not bundled but aircraft is bundled, we should still check for API updates
        let hasLocalVersion = cachedChecklist != nil || bundledChecklist != nil
        let isNewLanguageForBundledAircraft = isBundled && language != nil && !BundledChecklistService.isLanguageBundled(aircraftId: aircraftId, language: language!)

        guard hasLocalVersion || isNewLanguageForBundledAircraft else { return }

        let cachedMetadata = loadCacheMetadata(aircraftId: cacheKey)

        do {
            let serverVersion = try await fetchVersion(aircraftId: aircraftId, language: language)

            // Determine the current version we have (cached or bundled)
            let currentVersion = cachedChecklist?.version ?? bundledChecklist?.version ?? ""

            let needsUpdate = ChecklistUpdateDecision.needsUpdate(
                serverChecksum: serverVersion.checksum,
                cachedChecksum: cachedMetadata?.checksum,
                serverVersion: serverVersion.version,
                currentVersion: currentVersion
            )

            if needsUpdate {
                // For bundled aircraft with bundled language, only update if server version is newer than bundled
                if isBundled, let bundled = bundledChecklist {
                    if !BundledChecklistService.isNewer(serverVersion.version, than: bundled.version) &&
                       serverVersion.version != bundled.version {
                        AppLog.aircraftData.debugLine("Server version (\(serverVersion.version)) not newer than bundled (\(bundled.version)), skipping update")
                        return
                    }
                }

                AppLog.aircraftData.debugLine("Update available for \(cacheKey), downloading...")
                do {
                    let updated = try await fetchChecklistFromServer(aircraftId: aircraftId, language: language)
                    cacheChecklist(updated, aircraftId: cacheKey, checksum: serverVersion.checksum)

                    // Update the metadata to reflect new version and signal UI to reload
                    if let index = availableAircraft.firstIndex(where: { $0.id == aircraftId }) {
                        availableAircraft[index].version = updated.version
                        availableAircraft[index].lastUpdated = updated.lastUpdated
                    }
                    checklistUpdateCount += 1
                    AppLog.aircraftData.debugLine("Successfully updated checklist for \(cacheKey) to v\(updated.version)")
                } catch {
                    AppLog.aircraftData.debugLine("Failed to download update for \(cacheKey): \(error.localizedDescription)")
                }
            } else {
                AppLog.aircraftData.debugLine("Checklist for \(cacheKey) is up to date")
            }
        } catch {
            AppLog.aircraftData.debugLine("Failed to check for update for \(cacheKey): \(error.localizedDescription)")
        }
    }

    /// Syncs all cached checklists with the server.
    ///
    /// `language` MUST be the language the app is actually displaying. Checklists are cached per
    /// language under `"<id>_<language>"`, and this used to omit it — so it refreshed the
    /// language-less key while every reader went through `loadRemoteChecklistIfNeeded`, which
    /// requests `fetchChecklist(for:language:)` and therefore reads `"<id>_en"`. Pressing "get
    /// latest aircraft data" updated an entry nothing displays, and reported success. That is how
    /// the 2026-07 corrected stall speeds stayed invisible on device even after the fix was
    /// deployed and the version bumped.
    ///
    /// Both keys are refreshed: the language-suffixed one because it is what gets displayed, and
    /// the language-less one because earlier call sites created it and a stale entry there would
    /// resurface if the user switched language. `syncBundledAircraft` already did this.
    func syncAllChecklists(language: String? = nil) async {
        for aircraft in availableAircraft where aircraft.hasAccess {
            await checkForUpdate(aircraftId: aircraft.id)
            if let language {
                await checkForUpdate(aircraftId: aircraft.id, language: language)
            }
        }
        lastSyncDate = Date()
    }

    /// Downloads the checklists the user owns but this device has never fetched.
    ///
    /// `checkForUpdate` deliberately returns early when there is no local copy — it compares versions,
    /// and there is nothing to compare against. That makes it the wrong tool for a first fetch, which
    /// is why "check for updates" could report success while leaving eight of fifteen owned aircraft
    /// absent: nothing anywhere fetched a premium checklist until its aircraft was selected. This is
    /// the explicit, user-initiated first fetch, so a pilot can fill the device before losing signal.
    ///
    /// Returns the number of checklists actually stored. Failures are logged and skipped — a partial
    /// result is better than none, and the next run retries whatever is still missing.
    @discardableResult
    func downloadMissingChecklists(language: String? = nil) async -> Int {
        var stored = 0
        for aircraft in availableAircraft where aircraft.hasAccess {
            guard !hasAnyCachedChecklist(aircraftId: aircraft.id) else { continue }
            let cacheKey = language.map { "\(aircraft.id)_\($0)" } ?? aircraft.id
            do {
                let checklist = try await fetchChecklistFromServer(aircraftId: aircraft.id, language: language)
                let checksum = try? await fetchVersion(aircraftId: aircraft.id, language: language).checksum
                cacheChecklist(checklist, aircraftId: cacheKey, checksum: checksum)
                stored += 1
                AppLog.aircraftData.debugLine("Downloaded missing checklist for \(cacheKey)")
            } catch {
                AppLog.aircraftData.debugLine("Failed to download missing checklist for \(cacheKey): \(error.localizedDescription)")
            }
        }
        return stored
    }

    /// Whether ANY language variant of a checklist is on disk, WITHOUT decoding it.
    ///
    /// `loadAnyCachedChecklist` answers the same question but decodes a ~20 KB JSON to do it, which is
    /// far too heavy for a per-row "is this downloaded?" test.
    func hasAnyCachedChecklist(aircraftId: String) -> Bool {
        if isChecklistCached(aircraftId: aircraftId) { return true }
        guard let files = try? fileManager.contentsOfDirectory(atPath: cacheDirectory.path) else { return false }
        let prefix = "\(aircraftId)_"
        return files.contains { $0.hasPrefix(prefix) && $0.hasSuffix(".json") && !$0.hasSuffix(".metadata.json") }
    }

    /// Syncs bundled aircraft checklists with the server
    /// Call this on app launch to check for updates to bundled aircraft
    /// Also checks for new language variants available from the API
    func syncBundledAircraft() async {
        for aircraftId in BundledChecklistService.bundledAircraftIds {
            // Check default language
            await checkForUpdate(aircraftId: aircraftId)

            // Check all bundled languages
            for language in BundledChecklistService.availableLanguages(for: aircraftId) {
                await checkForUpdate(aircraftId: aircraftId, language: language)
            }

            // Also check if API has new languages not in the bundle
            // by checking the aircraft metadata for available languages
            if let aircraft = availableAircraft.first(where: { $0.id == aircraftId }) {
                let bundledLanguages = Set(BundledChecklistService.availableLanguages(for: aircraftId))
                let apiLanguages = Set(aircraft.checklistLanguages)
                let newLanguages = apiLanguages.subtracting(bundledLanguages)

                for language in newLanguages {
                    AppLog.aircraftData.debugLine("Checking new API language '\(language)' for bundled aircraft \(aircraftId)")
                    await checkForUpdate(aircraftId: aircraftId, language: language)
                }
            }
        }
    }

    /// Checks if a checklist is cached locally
    func isChecklistCached(aircraftId: String) -> Bool {
        guard let path = cacheFileURL(aircraftId: aircraftId, suffix: ".json") else { return false }
        return fileManager.fileExists(atPath: path.path)
    }

    /// Every checklist the user owns (bundled + accessible remote), sorted by aeroclub.
    ///
    /// Entries the device has NOT downloaded are included with `isDownloaded == false` rather than
    /// omitted. Omitting them is what made Data & Storage under-report: nothing in the app ever
    /// fetches a premium checklist until you select that aircraft (`checkForUpdate` returns early with
    /// no local copy to compare against), so a device that had opened seven of fifteen owned aircraft
    /// listed seven — and the screen whose job is to say what is available offline gave no hint the
    /// rest were missing. (device-test feedback, v4.4.0)
    func getAllCachedAircraft() -> [CachedAircraftInfo] {
        var cached: [CachedAircraftInfo] = []
        var processedIds: Set<String> = []

        // Add bundled aircraft first
        for aircraftId in BundledChecklistService.bundledAircraftIds {
            // Get available languages from bundled config
            let bundledLanguages = BundledChecklistService.availableLanguages(for: aircraftId)

            // Check if we have a cached (possibly newer) version from API
            if let cachedChecklist = loadCachedChecklist(aircraftId: aircraftId) {
                // Determine all available languages (bundled + any cached from API)
                var allLanguages = Set(bundledLanguages)
                if let aircraft = availableAircraft.first(where: { $0.id == aircraftId }) {
                    allLanguages.formUnion(aircraft.checklistLanguages)
                }

                cached.append(CachedAircraftInfo(
                    registration: cachedChecklist.registration,
                    modelName: cachedChecklist.shortModelName,
                    aeroclub: cachedChecklist.aeroclub,
                    version: cachedChecklist.version,
                    lastUpdated: cachedChecklist.lastUpdated,
                    isPremium: false, // Bundled aircraft are always free
                    checklistLanguages: Array(allLanguages).sorted(),
                    aircraftId: aircraftId
                ))
            } else if let bundled = BundledChecklistService.loadBundledChecklist(for: aircraftId) {
                // Use bundled version
                cached.append(CachedAircraftInfo(
                    registration: bundled.registration,
                    modelName: bundled.shortModelName,
                    aeroclub: bundled.aeroclub,
                    version: bundled.version,
                    lastUpdated: bundled.lastUpdated,
                    isPremium: false,
                    checklistLanguages: bundledLanguages,
                    aircraftId: aircraftId
                ))
            }
            processedIds.insert(aircraftId)
        }

        // Add non-bundled remote aircraft that are cached.
        //
        // Looked up WITHOUT assuming a cache key. Checklists are cached per language as
        // "<id>_<language>", but this used `aircraft.id` alone, so it never found a premium entry
        // and Data & Storage listed only the WT9 — which appears only because the bundled branch
        // above falls back to the in-app resource when its own lookup misses. The list therefore
        // claimed no premium checklist was stored while several were. (device-test feedback)
        for aircraft in availableAircraft where !processedIds.contains(aircraft.id) {
            let cachedChecklist = loadAnyCachedChecklist(aircraftId: aircraft.id)
            // An aircraft the user cannot open is not theirs to store, so it stays off the list. One
            // they own but haven't downloaded IS listed, marked undownloaded — that gap is the thing
            // this screen exists to reveal.
            guard cachedChecklist != nil || aircraft.hasAccess else { continue }
            cached.append(CachedAircraftInfo(
                registration: aircraft.registration,
                modelName: aircraft.shortModelName,
                aeroclub: aircraft.aeroclub,
                version: cachedChecklist?.version ?? aircraft.version,
                lastUpdated: cachedChecklist?.lastUpdated ?? aircraft.lastUpdated,
                isPremium: !aircraft.isFree,
                checklistLanguages: aircraft.checklistLanguages,
                isDownloaded: cachedChecklist != nil,
                aircraftId: aircraft.id
            ))
        }

        // Sort by aeroclub (nil values first, then alphabetically)
        return cached.sorted { lhs, rhs in
            switch (lhs.aeroclub, rhs.aeroclub) {
            case (nil, nil): return lhs.registration < rhs.registration
            case (nil, _): return true
            case (_, nil): return false
            case (let a?, let b?): return a == b ? lhs.registration < rhs.registration : a < b
            }
        }
    }

    /// The cached checklist for an aircraft under ANY language key, newest first.
    ///
    /// Callers that only know an aircraft id cannot construct the real cache key, because
    /// checklists are stored per language as `"<id>_<language>"`. Guessing the bare id silently
    /// finds nothing — that is how Data & Storage came to report only the bundled WT9 while several
    /// premium checklists were cached. This matches on the filename instead, so it works whichever
    /// key the writer used.
    ///
    /// Prefers the most recently written entry, so the figure shown matches the copy most likely
    /// being displayed.
    func loadAnyCachedChecklist(aircraftId: String) -> RemoteAircraftChecklist? {
        if let exact = loadCachedChecklist(aircraftId: aircraftId) {
            return exact
        }
        guard let files = try? fileManager.contentsOfDirectory(
            at: cacheDirectory, includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return nil }

        let prefix = "\(aircraftId)_"
        let candidates = files
            .filter { $0.pathExtension == "json"
                && !$0.lastPathComponent.hasSuffix(".metadata.json")
                && $0.lastPathComponent.hasPrefix(prefix) }
            .sorted { lhs, rhs in
                let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
                return l > r
            }

        for url in candidates {
            let key = String(url.lastPathComponent.dropLast(".json".count))
            if let checklist = loadCachedChecklist(aircraftId: key) {
                return checklist
            }
        }
        return nil
    }

    /// Gets the cache date for a checklist
    func getCacheDate(aircraftId: String) -> Date? {
        guard let path = cacheFileURL(aircraftId: aircraftId, suffix: ".json"),
              let attributes = try? fileManager.attributesOfItem(atPath: path.path) else {
            return nil
        }
        return attributes[.modificationDate] as? Date
    }

    /// Checks if cached checklist is still valid (within 24 hours)
    func isCacheValid(aircraftId: String) -> Bool {
        guard let cacheDate = getCacheDate(aircraftId: aircraftId) else {
            return false
        }

        let expirationInterval: TimeInterval = 24 * 60 * 60 // 24 hours
        let expirationDate = cacheDate.addingTimeInterval(expirationInterval)

        return Date() < expirationDate
    }

    /// Clears the cache for a specific aircraft
    func clearCache(for aircraftId: String) {
        guard let checklistPath = cacheFileURL(aircraftId: aircraftId, suffix: ".json"),
              let metadataPath = cacheFileURL(aircraftId: aircraftId, suffix: ".metadata.json") else { return }

        do {
            if fileManager.fileExists(atPath: checklistPath.path) {
                try fileManager.removeItem(at: checklistPath)
            }
            if fileManager.fileExists(atPath: metadataPath.path) {
                try fileManager.removeItem(at: metadataPath)
            }
            // Its mass and balance file is behind the same access as its checklist. (6.11.0)
            if let massBalancePath = cacheFileURL(aircraftId: aircraftId, suffix: Self.massBalanceSuffix),
               fileManager.fileExists(atPath: massBalancePath.path) {
                try fileManager.removeItem(at: massBalancePath)
                massBalanceChangeCount += 1
            }
            AppLog.aircraftData.debugLine("Cleared cache for \(aircraftId)")
        } catch {
            AppLog.aircraftData.debugLine("Failed to clear cache for \(aircraftId): \(error)")
        }
    }

    /// Drops EVERY cached checklist, for every aircraft and every language variant.
    ///
    /// `clearCache(for:)` takes one exact cache key, and checklists are keyed `"<id>_<language>"`,
    /// so clearing "the cache for an aircraft" by id silently missed the language variants — which
    /// are the entries actually displayed. This walks the cache directory instead of guessing keys,
    /// so nothing survives on a name the caller did not think of.
    ///
    /// Developer escape hatch: before this existed, a stale checklist could only be cleared by
    /// deleting the app.
    func clearAllChecklistCaches() {
        let fileManager = FileManager.default
        do {
            let contents = try fileManager.contentsOfDirectory(
                at: cacheDirectory, includingPropertiesForKeys: nil
            )
            var removed = 0
            for url in contents where url.pathExtension == "json"
                && url.lastPathComponent != "metadata.json" {
                try? fileManager.removeItem(at: url)
                removed += 1
            }
            AppLog.aircraftData.debugLine("Cleared \(removed) cached checklist file(s)")
        } catch {
            AppLog.aircraftData.debugLine("Failed to clear checklist caches: \(error)")
        }
    }

    /// Clears all premium (non-free) cached checklists
    /// Called when subscription expires and grace period ends
    ///
    /// Every file of every premium aircraft, all languages: checklists are cached as
    /// `"<id>_<language>.json"`, and the bare id cleared only `"<id>.json"` (rarely there) and the
    /// mass and balance file, so every language shown stayed on disk after Pro ended. (review SEC11-14)
    func clearPremiumCaches() {
        AppLog.aircraftData.debugLine("Clearing premium cached checklists")
        let files = (try? fileManager.contentsOfDirectory(atPath: cacheDirectory.path)) ?? []
        var removed = 0
        for aircraft in availableAircraft where !aircraft.isFree {
            clearCache(for: aircraft.id)
            guard AircraftRegistrationToken.isWellFormed(aircraft.id) else { continue }
            let prefix = "\(aircraft.id)_"
            for name in files where name.hasPrefix(prefix) && name.hasSuffix(".json") {
                if (try? fileManager.removeItem(at: cacheDirectory.appendingPathComponent(name))) != nil { removed += 1 }
            }
        }
        AppLog.aircraftData.debugLine("Cleared \(removed) premium language file(s)")
    }

    /// Checks and clears premium caches if subscription is no longer valid
    /// Returns true if premium caches are still valid, false if they were cleared
    func validatePremiumCaches(subscriptionManager: SubscriptionGating) -> Bool {
        // Gate on the DEFINITIVELY-denied predicate, not shouldAllowPremiumAccess(): the latter returns
        // false on transient/unknown/offline-too-long states, which would wrongly wipe a subscribed
        // pilot's offline cache. Mirrors the cache-destroying gate in fetchChecklist. (v4.1.0 pre-tag fix)
        guard subscriptionManager.isPremiumAccessDefinitivelyDenied() else {
            return true
        }
        AppLog.aircraftData.debugLine("Subscription access definitively denied, clearing premium caches")
        clearPremiumCaches()
        return false
    }

    // MARK: - Mass and balance (6.11.0)
    //
    // One file per registration, from `GET /api/v3/aircraft/:id/mass-balance?reg=`, behind the checklist's
    // access. Per registration and never per type: a lookup never falls back to another registration's
    // file, and a file that names another registration is not used. A registration without a file works
    // with the pilot's own figures.

    private static let massBalanceSuffix = ".massbalance.json"

    /// The list's entry for a registration, each registration being an entry of its own.
    func aircraft(forRegistration registration: String) -> RemoteAircraftMetadata? {
        let wanted = registration.trimmingCharacters(in: .whitespaces).uppercased()
        guard !wanted.isEmpty else { return nil }
        return availableAircraft.first { $0.registration.uppercased() == wanted }
    }

    /// The mass and balance data this device holds for a registration: the copy last fetched, or for the
    /// WT9 the one this build ships when it is as new. Nil when it has none, when the pilot can't fly the
    /// aircraft, or when this build can't compute with the copy.
    func massBalance(forRegistration registration: String) -> AircraftMassBalance? {
        let listed = aircraft(forRegistration: registration)
        let held: AircraftMassBalance? = listed.flatMap { aircraft in
            guard canFly(aircraft),
                  let url = cacheFileURL(aircraftId: aircraft.id, suffix: Self.massBalanceSuffix),
                  let file = massBalanceFile(at: url) else { return nil }
            return Self.accepted(file, for: aircraft)
        }
        return Self.preferred(held: held,
                              bundled: Self.bundled(bundledMassBalance, forRegistration: registration, listed: listed))
    }

    // MARK: The WT9's file in the app (6.11.1)
    //
    // F-HVXA's file ships in the bundle, as its checklist does, so the free aircraft has its figures on a
    // device that has never reached the API, and in flight with no signal. `scripts/sync-bundled-wt9.sh`
    // copies it from the checklists repository before each release. The API's copy replaces it as soon as
    // the device holds one at the same or a higher revision; the list's word that the file is withdrawn
    // (the registration listed with no revision) withdraws the bundled copy too.

    private nonisolated static let bundledMassBalanceResource = "wt9-dynamic-massbalance"

    nonisolated static func loadBundledMassBalance(bundle: Bundle = .main) -> AircraftMassBalance? {
        guard let url = bundle.url(forResource: bundledMassBalanceResource, withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let file = try? JSONDecoder().decode(AircraftMassBalance.self, from: data), file.isUsable else {
            return nil
        }
        return file
    }

    /// The bundled file, if it is this registration's and the list hasn't withdrawn it. Without a list
    /// (a first launch offline) it is used: the bundle is this build's own data.
    nonisolated static func bundled(_ file: AircraftMassBalance?, forRegistration registration: String,
                                    listed: RemoteAircraftMetadata?) -> AircraftMassBalance? {
        guard let file, file.isUsable,
              file.registration.uppercased() == registration.trimmingCharacters(in: .whitespaces).uppercased() else {
            return nil
        }
        guard let listed else { return file }
        guard listed.massBalanceRevision != nil else { return nil }
        return accepted(file, for: listed)
    }

    /// The copy fetched when it is at least as new as the bundled one, else the bundled one.
    nonisolated static func preferred(held: AircraftMassBalance?, bundled: AircraftMassBalance?) -> AircraftMassBalance? {
        guard let bundled else { return held }
        guard let held else { return bundled }
        return held.revision >= bundled.revision ? held : bundled
    }

    /// The file as read from the cache, kept in memory until a file changes: Today and the flight's
    /// page ask for it on every pass over their views, and must not read the disk each time.
    private var massBalanceFilesRead: [URL: AircraftMassBalance?] = [:]
    private var massBalanceFilesReadAt = -1

    private func massBalanceFile(at url: URL) -> AircraftMassBalance? {
        if massBalanceFilesReadAt != massBalanceChangeCount {
            massBalanceFilesRead = [:]
            massBalanceFilesReadAt = massBalanceChangeCount
        }
        if let read = massBalanceFilesRead[url] { return read }
        let file = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(AircraftMassBalance.self, from: $0) }
        massBalanceFilesRead[url] = .some(file)
        return file
    }

    /// The file as given, or nil when it is not this registration's or not usable. A file for another
    /// registration is a server or cache mistake, and the one mistake this data must never survive.
    nonisolated static func accepted(_ file: AircraftMassBalance, for aircraft: RemoteAircraftMetadata) -> AircraftMassBalance? {
        let (baseId, _) = AircraftRegistrationToken.split(aircraft.id)
        guard file.isUsable, file.aircraftId == baseId,
              file.registration.uppercased() == aircraft.registration.uppercased() else { return nil }
        return file
    }

    /// Fetches the files the list names at a revision this device doesn't hold, for the aircraft the pilot
    /// can fly. A registration the list gives no revision for loses its cached copy: the file was withdrawn.
    func refreshMassBalanceFiles() async {
        for aircraft in availableAircraft where canFly(aircraft) {
            guard let url = cacheFileURL(aircraftId: aircraft.id, suffix: Self.massBalanceSuffix) else { continue }
            let held = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(AircraftMassBalance.self, from: $0) }
            guard let revision = aircraft.massBalanceRevision.flatMap({ $0.rounded() == $0 ? Int(exactly: $0) : nil }) else {
                if held != nil {
                    try? fileManager.removeItem(at: url)
                    massBalanceChangeCount += 1
                }
                continue
            }
            if let held, held.revision == revision, Self.accepted(held, for: aircraft) != nil { continue }
            await fetchMassBalance(for: aircraft, into: url)
        }
    }

    /// One registration's file, asked for when its sheet opens and nothing is held yet.
    func refreshMassBalance(forRegistration registration: String) async {
        guard let aircraft = aircraft(forRegistration: registration), canFly(aircraft),
              aircraft.massBalanceRevision != nil,
              let url = cacheFileURL(aircraftId: aircraft.id, suffix: Self.massBalanceSuffix),
              !fileManager.fileExists(atPath: url.path) else { return }
        await fetchMassBalance(for: aircraft, into: url)
    }

    private func fetchMassBalance(for aircraft: RemoteAircraftMetadata, into url: URL) async {
        guard AircraftRegistrationToken.isWellFormed(aircraft.id) else { return }
        let (baseId, _) = AircraftRegistrationToken.split(aircraft.id)
        let encodedId = baseId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? baseId
        // The registration is always named: the data is this registration's or nothing.
        guard let encodedReg = aircraft.registration.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let requestURL = URL(string: "\(apiBaseURL)/api/v3/aircraft/\(encodedId)/mass-balance?reg=\(encodedReg)") else { return }
        var request = URLRequest(url: requestURL)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30
        if let credential = await gating.getAuthCredential() {
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        }
        do {
            let (data, response) = try await httpClient.data(for: request)
            guard let http = response as? HTTPURLResponse else { return }
            switch http.statusCode {
            case 200:
                let file = try JSONDecoder().decode(MassBalanceResponse.self, from: data).data
                guard let accepted = Self.accepted(file, for: aircraft) else {
                    AppLog.aircraftData.debugLine("Mass and balance file refused for \(aircraft.id): not this registration's, or not usable")
                    return
                }
                try JSONEncoder().encode(accepted).write(to: url, options: .atomic)
                massBalanceChangeCount += 1
            case 404:
                // No file for this registration (any more).
                if fileManager.fileExists(atPath: url.path) {
                    try? fileManager.removeItem(at: url)
                    massBalanceChangeCount += 1
                }
            case 403 where gating.isPremiumAccessDefinitivelyDenied():
                if fileManager.fileExists(atPath: url.path) {
                    try? fileManager.removeItem(at: url)
                    massBalanceChangeCount += 1
                }
            default:
                // A lagging entitlement or a server hiccup: what is held stays.
                break
            }
        } catch {
            AppLog.aircraftData.debugLine("Mass and balance file not fetched for \(aircraft.id): \(error)")
        }
    }

    // MARK: - Private Methods

    private func fetchAircraftList() async throws -> [RemoteAircraftMetadata] {
        guard let url = URL(string: "\(apiBaseURL)/api/v3/aircraft/available") else {
            throw AircraftDataError.invalidURL
        }

        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15 // Set timeout for poor network conditions

        // Add auth header if available: the minted session token, nothing without one (S9-39)
        if let credential = await gating.getAuthCredential() {
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await httpClient.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            throw AircraftDataError.serverError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }

        // Parse aircraft list with resilient decoding - skip malformed entries, then expand
        // multi-registration aircraft into one selectable entry per tail (PR-17 selector).
        return try Self.parseAircraftListResilient(from: data).flatMap { $0.expandedPerRegistration() }
    }

    /// Parses aircraft list data, skipping any malformed aircraft entries
    /// This ensures the app can display valid aircraft even if some entries are malformed.
    ///
    /// An answer with no list in it, or a list of which nothing reads, is a failure, not an empty
    /// list: the server always lists at least the free aircraft. Taken as a list, it emptied the
    /// picker, the widget and the mass and balance lookup, and the cached copy with them, offline
    /// included. (review ST11-33)
    static func parseAircraftListResilient(from data: Data) throws -> [RemoteAircraftMetadata] {
        // First try to parse the wrapper to get the aircraft array
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataDict = json["data"] as? [String: Any],
              let aircraftArray = dataDict["aircraft"] as? [[String: Any]] else {
            AppLog.aircraftData.debugLine("Failed to parse aircraft list wrapper")
            throw AircraftDataError.invalidResponse
        }

        var validAircraft: [RemoteAircraftMetadata] = []
        let decoder = JSONDecoder()

        for (index, aircraftDict) in aircraftArray.enumerated() {
            do {
                let aircraftData = try JSONSerialization.data(withJSONObject: aircraftDict)
                let aircraft = try decoder.decode(RemoteAircraftMetadata.self, from: aircraftData)
                validAircraft.append(aircraft)
            } catch {
                // Log the error but continue processing other aircraft
                let aircraftId = aircraftDict["id"] as? String ?? "unknown"
                AppLog.aircraftData.debugLine("Skipping malformed aircraft at index \(index) (id: \(aircraftId)): \(error.localizedDescription)")
            }
        }

        AppLog.aircraftData.debugLine("Parsed \(validAircraft.count)/\(aircraftArray.count) aircraft successfully")
        guard !validAircraft.isEmpty else { throw AircraftDataError.invalidResponse }
        return validAircraft
    }

    private func fetchChecklistFromServer(aircraftId: String, language: String? = nil) async throws -> RemoteAircraftChecklist {
        // Build URL with optional language/registration parameters. The aircraftId is
        // server-supplied, so percent-encode it (and the query values) and fail safely on an
        // unbuildable URL rather than force-unwrapping (PERF-14). An "id~REG" tail token is
        // split into the path id plus a `reg` query (the server serves that tail's file).
        // SA-23: reject an id that is not safe as a URL path segment before building the request.
        // `.urlPathAllowed` preserves `/` and `..`, so percent-encoding alone does NOT stop a
        // traversal reaching the server (or the response landing at a traversed cache path).
        guard AircraftRegistrationToken.isWellFormed(aircraftId) else {
            throw AircraftDataError.invalidURL
        }
        let (baseId, registration) = AircraftRegistrationToken.split(aircraftId)
        let encodedId = baseId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? baseId
        var urlString = "\(apiBaseURL)/api/v3/aircraft/\(encodedId)/checklist"
        var query: [String] = []
        if let lang = language,
           let encodedLang = lang.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            query.append("lang=\(encodedLang)")
        }
        if let reg = registration,
           let encodedReg = reg.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            query.append("reg=\(encodedReg)")
        }
        if !query.isEmpty { urlString += "?" + query.joined(separator: "&") }
        guard let url = URL(string: urlString) else { throw AircraftDataError.invalidURL }

        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30 // Checklists can be larger, allow more time

        // Add auth header if available: the minted session token, nothing without one (S9-39)
        if let credential = await gating.getAuthCredential() {
            request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await httpClient.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw AircraftDataError.invalidResponse
        }

        if httpResponse.statusCode == 403 {
            throw AircraftDataError.accessDenied
        }

        if httpResponse.statusCode == 404 {
            throw AircraftDataError.notFound
        }

        guard httpResponse.statusCode == 200 else {
            throw AircraftDataError.serverError(httpResponse.statusCode)
        }

        let decoder = JSONDecoder()
        let result = try decoder.decode(ChecklistResponse.self, from: data)

        return result.data
    }

    private func fetchVersion(aircraftId: String, language: String? = nil) async throws -> VersionInfo {
        // SEC-C29: the SA-23 traversal guard applied to fetchChecklistFromServer (:618) and
        // cacheFileURL (:748) but NOT here, even though this builds a URL path segment from the
        // same id — and fetchChecklist calls fetchVersion FIRST, so the unguarded request fired
        // regardless of what the guarded sibling later did. `.urlPathAllowed` preserves `/` and
        // `..`, so percent-encoding alone does not stop a traversal.
        guard AircraftRegistrationToken.isWellFormed(aircraftId) else {
            throw AircraftDataError.invalidURL
        }
        // Build URL with optional language/registration parameters (server-supplied id;
        // encode + fail safe). "id~REG" tail tokens split into path id + `reg` query.
        let (baseId, registration) = AircraftRegistrationToken.split(aircraftId)
        let encodedId = baseId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? baseId
        var urlString = "\(apiBaseURL)/api/v3/aircraft/\(encodedId)/version"
        var query: [String] = []
        if let lang = language,
           let encodedLang = lang.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            query.append("lang=\(encodedLang)")
        }
        if let reg = registration,
           let encodedReg = reg.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            query.append("reg=\(encodedReg)")
        }
        if !query.isEmpty { urlString += "?" + query.joined(separator: "&") }
        guard let url = URL(string: urlString) else { throw AircraftDataError.invalidURL }

        var request = URLRequest(url: url)
        request.timeoutInterval = 10 // Version check should be quick

        let (data, response) = try await httpClient.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200 else {
            throw AircraftDataError.serverError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }

        let decoder = JSONDecoder()
        let result = try decoder.decode(VersionResponse.self, from: data)

        return result.data
    }

    // MARK: - Caching

    private func cacheMetadata(_ aircraft: [RemoteAircraftMetadata]) {
        let path = cacheDirectory.appendingPathComponent("metadata.json")

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .prettyPrinted
            let data = try encoder.encode(aircraft)
            try data.write(to: path, options: DataPersistenceManager.protectedWriteOptions)
        } catch {
            AppLog.aircraftData.debugLine("Failed to cache metadata: \(error)")
        }
    }

    private func loadCachedMetadata() {
        let path = cacheDirectory.appendingPathComponent("metadata.json")

        guard fileManager.fileExists(atPath: path.path) else { return }

        do {
            let data = try Data(contentsOf: path)
            let decoder = JSONDecoder()
            // Expand per tail here too so a metadata cache written before the per-registration
            // selector shipped still lists every registration (idempotent on new caches).
            availableAircraft = try decoder.decode([RemoteAircraftMetadata].self, from: data)
                .flatMap { $0.expandedPerRegistration() }

            // Get cache date
            if let attributes = try? fileManager.attributesOfItem(atPath: path.path) {
                lastSyncDate = attributes[.modificationDate] as? Date
            }
        } catch {
            AppLog.aircraftData.debugLine("Failed to load cached metadata: \(error)")
        }
    }

    /// Cache-file URL for an aircraft id, or nil when the id is not safe as a path component.
    ///
    /// SA-23: `cacheDirectory.appendingPathComponent("\(id).json")` trusted the id, and the id can
    /// arrive from a synced CloudKit Settings record or a compromised/misbehaving API server.
    /// `../../../Documents/leak` resolves outside the cache and inside the
    /// `UIFileSharingEnabled`-exposed Documents folder. Validating here as well as on ingest means
    /// the sink is safe even if a future caller forgets — defence at the boundary AND at the sink.
    private func cacheFileURL(aircraftId: String, suffix: String) -> URL? {
        guard AircraftRegistrationToken.isWellFormed(aircraftId) else {
            AppLog.aircraftData.debugLine("Refused unsafe aircraft id for a cache path")
            return nil
        }
        return cacheDirectory.appendingPathComponent("\(aircraftId)\(suffix)")
    }

    private func cacheChecklist(_ checklist: RemoteAircraftChecklist, aircraftId: String, checksum: String? = nil) {
        guard let path = cacheFileURL(aircraftId: aircraftId, suffix: ".json"),
              let metadataPath = cacheFileURL(aircraftId: aircraftId, suffix: ".metadata.json") else { return }

        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .prettyPrinted
            let data = try encoder.encode(checklist)
            // At-rest protection, matching every other local write (DataPersistenceManager applies
            // the same options with an in-code SEC-12 comment about exactly this). The checklist
            // cache never adopted it. (SA-22)
            try data.write(to: path, options: DataPersistenceManager.protectedWriteOptions)

            // Also store metadata for cache validation
            let metadata = CacheMetadata(
                aircraftId: aircraftId,
                checksum: checksum,
                cachedAt: Date(),
                subscriptionVerifiedAt: Date(),
                contentHash: data.sha256Hex // SEC-C30
            )
            let metadataData = try encoder.encode(metadata)
            try metadataData.write(to: metadataPath, options: DataPersistenceManager.protectedWriteOptions)
        } catch {
            AppLog.aircraftData.debugLine("Failed to cache checklist: \(error)")
        }
    }

    private func loadCacheMetadata(aircraftId: String) -> CacheMetadata? {
        guard let path = cacheFileURL(aircraftId: aircraftId, suffix: ".metadata.json") else { return nil }

        guard fileManager.fileExists(atPath: path.path) else { return nil }

        do {
            let data = try Data(contentsOf: path)
            let decoder = JSONDecoder()
            return try decoder.decode(CacheMetadata.self, from: data)
        } catch {
            AppLog.aircraftData.debugLine("Failed to load cache metadata: \(error)")
            return nil
        }
    }

    /// How long a fetch waits for the update check of an expired cache before it uses the copy on the device.
    /// (review PF11-05)
    static let expiredCacheCheckWait: TimeInterval = 4

    /// Whether `task` finishes within `seconds`; it runs on either way. Not a task group: a group waits for all its
    /// children, and the one awaiting `task` would hold it to the end.
    static func finishes(_ task: Task<Void, Never>, within seconds: TimeInterval) async -> Bool {
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
        }
        let once = Once()
        return await withCheckedContinuation { continuation in
            Task { await task.value; if once.claim() { continuation.resume(returning: true) } }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if once.claim() { continuation.resume(returning: false) }
            }
        }
    }

    /// The cached checklist for an aircraft and language, from the disk only (checked as every cached read is).
    /// A flight restored after a kill reads it before any network call. (review ST11-15)
    func cachedChecklist(for aircraftId: String, language: String) -> RemoteAircraftChecklist? {
        loadCachedChecklist(aircraftId: "\(aircraftId)_\(language)")
    }

    private func loadCachedChecklist(aircraftId: String) -> RemoteAircraftChecklist? {
        guard let path = cacheFileURL(aircraftId: aircraftId, suffix: ".json"),
              fileManager.fileExists(atPath: path.path) else { return nil }

        do {
            let data = try Data(contentsOf: path)

            // SEC-C30: verify the bytes are the ones we wrote. The cache was previously
            // decode-and-trust: any file that happened to parse was served to the pilot as a
            // genuine checklist. A mismatch means the file was replaced or corrupted, so treat it
            // as absent — the caller re-downloads rather than displaying unverified procedures.
            if let expected = loadCacheMetadata(aircraftId: aircraftId)?.contentHash,
               expected != data.sha256Hex {
                AppLog.aircraftData.debugLine("Cached checklist failed integrity check; discarding")
                return nil
            }

            let decoder = JSONDecoder()
            return try decoder.decode(RemoteAircraftChecklist.self, from: data)
        } catch {
            AppLog.aircraftData.debugLine("Failed to load cached checklist: \(error)")
            return nil
        }
    }
}

// MARK: - Checklist Update Decision

/// Whether a cached checklist should be re-downloaded.
///
/// Extracted as a pure rule because it is the single point where a correct, deployed checklist
/// either reaches the pilot or silently does not — and it had no test until it failed in the field.
///
/// In the 2026-07 cycle, ten aircraft were corrected, merged and deployed, and every install kept
/// serving the old figures — including a stall speed that read LOW, so an aircraft in that band was
/// stalled and shown green. The old rule required BOTH checksums to be present and otherwise fell
/// back to comparing version strings. `version` mirrors the club document revision, so correcting
/// our transcription of an unchanged document does not move it; any install whose cache carried no
/// checksum was therefore permanently blind to content-only changes, while reporting itself
/// up to date.
enum ChecklistUpdateDecision {

    /// - Parameters:
    ///   - serverChecksum: content hash from `/version`; nil when the caller is not entitled to it.
    ///   - cachedChecksum: hash stored alongside the local copy; nil if it was cached without one.
    ///   - serverVersion: the server's version string (the club document revision).
    ///   - currentVersion: the local version string; empty when nothing is cached.
    static func needsUpdate(
        serverChecksum: String?,
        cachedChecksum: String?,
        serverVersion: String,
        currentVersion: String
    ) -> Bool {
        // The checksum is the only signal that reflects CONTENT, so it wins whenever the server
        // gives us one. A missing *cached* checksum means "unknown", NOT "up to date" — treating
        // nil as "differs" costs at most one redundant download per aircraft and is self-healing,
        // because that download stores a checksum.
        if let serverChecksum {
            return serverChecksum != cachedChecksum
        }
        // Nothing cached at all (e.g. a language newly offered by the API).
        if currentVersion.isEmpty {
            return true
        }
        // No checksum available (premium content without entitlement): the version string is all
        // there is, and content-only edits are invisible to it. That is why AeroCheck-checklists
        // enforces a version bump in CI (`scripts/check-version-bump.py`).
        return serverVersion != currentVersion
    }
}

// MARK: - Cached Aircraft Info

/// Information about an aircraft checklist the user owns — downloaded or not.
///
/// `isDownloaded == false` entries exist so Data & Storage can show the whole owned fleet. Listing
/// only what happened to be cached made a device that had opened seven aircraft report seven
/// checklists while the account owned fifteen, with nothing on screen to say the other eight were
/// simply absent — indistinguishable from them not existing. (device-test feedback, v4.4.0)
struct CachedAircraftInfo: Identifiable {
    let id = UUID()
    let registration: String
    let modelName: String
    let aeroclub: String?
    let version: String
    let lastUpdated: String
    let isPremium: Bool
    let checklistLanguages: [String]
    var isDownloaded: Bool = true
    /// The aircraft id, so the caller can ask for a missing checklist to be fetched.
    var aircraftId: String = ""
}

// MARK: - Error Types

/// Why a premium checklist couldn't be loaded. (on-device review #4, point 1)
enum ChecklistUnavailableReason: Equatable {
    /// The server or this device says AéroCheck Pro isn't active.
    case proNotActive
    /// Anything else: no connection, a server error. No copy on the device either.
    case unreachable
}

enum AircraftDataError: LocalizedError {
    case serverError(Int)
    case accessDenied
    case notFound
    case invalidResponse
    case invalidURL
    case networkError(Error)

    var errorDescription: String? {
        switch self {
        case .serverError(let code):
            return "Server error: \(code)"
        case .accessDenied:
            return "Subscription required to access this aircraft"
        case .notFound:
            return "Aircraft not found"
        case .invalidResponse:
            return "Invalid response from server"
        case .invalidURL:
            return "Could not build a valid request URL"
        case .networkError(let error):
            return "Network error: \(error.localizedDescription)"
        }
    }
}

// MARK: - API Response Types

private struct MassBalanceResponse: Decodable {
    let data: AircraftMassBalance
}

private struct ChecklistResponse: Codable {
    let success: Bool
    let data: RemoteAircraftChecklist
}

private struct VersionResponse: Codable {
    let success: Bool
    let data: VersionInfo
}

private struct VersionInfo: Codable {
    let id: String
    let version: String
    let lastUpdated: String
    let checksum: String?
}

/// Cache metadata stored alongside the checklist
private struct CacheMetadata: Codable {
    let aircraftId: String
    let checksum: String?
    let cachedAt: Date
    let subscriptionVerifiedAt: Date?
    /// SHA-256 of the checklist bytes as written by THIS app. (SEC-C30)
    ///
    /// Distinct from `checksum`, which is the server's value and is only ever compared against
    /// another server value to decide whether an update exists — it was never checked against the
    /// bytes actually on disk, so a cached checklist was decode-and-trust. Optional so caches
    /// written before this change still load (they simply skip verification once, then get a hash
    /// on the next refresh).
    var contentHash: String?
}

extension Data {
    /// Lowercase hex SHA-256, used for at-rest cache integrity. (SEC-C30)
    var sha256Hex: String {
        SHA256.hash(data: self).map { String(format: "%02x", $0) }.joined()
    }
}
