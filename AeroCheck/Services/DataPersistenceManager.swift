import Foundation

/// Manages file-based data persistence
/// - Flights, NavigationPlans, FlightThreads, trips and settings: in iCloud Drive (visible in Files
///   under iCloud/AéroCheck/) while "Sync to iCloud" is on and iCloud is available, otherwise in
///   local Application Support
/// - Map Cache: Stored locally in Documents (not synced)
@MainActor
class DataPersistenceManager: ObservableObject {
    // MARK: - Singleton

    static let shared = DataPersistenceManager()

    // MARK: - Directory Structure

    /// Folder name for the app in local storage
    private let appFolderName = "AéroCheck"

    /// Subfolder for flight logs
    private let flightsFolderName = "Flights"

    /// Subfolder for navigation plans
    private let navigationPlansFolderName = "NavigationPlans"

    /// Subfolder for flight threads (the admin bracket around a flight). (v5.0.0)
    private let flightThreadsFolderName = "FlightThreads"

    /// Subfolder for the pilot's aerodrome notes, one file per aerodrome. (6.7.0)
    nonisolated static let aerodromeNotesFolderName = "AerodromeNotes"

    /// Subfolder for map tiles (local only)
    private let mapDataFolderName = "MapData"

    /// Settings file name (in iCloud Documents root)
    private let settingsFileName = "settings.json"

    /// The index files that live beside flights and plans. Matched by name: the filter used to skip
    /// any file with "index" in its name, and plan files are named after their route, so a route
    /// called, say, "Index test" vanished at the next launch. (v6.0 review)
    nonisolated static let indexFileNames: Set<String> = ["plans_index.json", "flights_index.json"]

    // MARK: - Cached Properties

    /// At-rest protection for the local datastore: encrypts files but still permits the
    /// background GPS app to write while the device is locked (after the first unlock since boot).
    /// (SEC-12)
    nonisolated static let protectedWriteOptions: Data.WritingOptions = [
        .atomic, .completeFileProtectionUntilFirstUserAuthentication,
    ]

    /// Marks a regenerable cache directory as excluded from device backups. (SEC-C28)
    ///
    /// The premium checklist cache has opted out since SA-22, but the four large public caches
    /// (map tiles, OpenAIP tiles, per-country GeoJSON layers, the ~40 K-airport dataset) did not —
    /// so every iCloud/iTunes backup carried up to ~250 MB of re-downloadable public aeronautical
    /// data. Idempotent; safe to call on every launch.
    nonisolated static func excludeFromBackup(_ directory: URL) {
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    /// Documents directory URL — retained only as the **migration source** and for exports.
    /// `UIFileSharingEnabled` exposes this folder, so the working datastore no longer lives here.
    private let documentsDirectory: URL

    /// Non-browsable local datastore root in Application Support. Sensitive working data (flights,
    /// plans, settings, map tiles, the crash-recovery checkpoint) lives here instead of the
    /// file-sharing-exposed Documents directory. (SEC-12)
    private let applicationSupportDirectory: URL

    /// iCloud Drive container URL (nil if iCloud not available) - cached at init
    /// IMPORTANT: FileManager.url(forUbiquityContainerIdentifier:) can block the main thread
    /// for seconds when iCloud is initializing. We call it once at init and cache the result.
    /// Mutable so an iCloud account change can re-resolve it mid-session. (RES-03)
    private var iCloudContainerURL: URL?

    /// iCloud Documents directory (visible in Files app as iCloud/AéroCheck)
    private var iCloudDocumentsURL: URL?

    /// Where this device keeps its "Sync to iCloud" choice. `.standard` for the app's datastore; nil
    /// for a confined (test) datastore without injected preferences, which then keeps it in memory.
    private let preferences: UserDefaults?

    /// The device's "Sync to iCloud" switch, which now covers iCloud Drive as well as CloudKit.
    ///
    /// The switch only ever gated CloudKit: flights, plans, threads, trips and settings kept going
    /// to the app's iCloud Drive folder whenever it was available, switch on or off. Off now means
    /// the datastore is local. It is decided per device and read before anything else loads,
    /// because settings.json itself lives in whichever store is active. (author decision 2026-09-28)
    private(set) var usesICloudDrive: Bool

    /// The iCloud Documents directory while it is the active store: available AND switched on.
    private var activeICloudDocumentsURL: URL? {
        usesICloudDrive ? iCloudDocumentsURL : nil
    }

    /// Local app data directory (non-browsable Application Support, not the exposed Documents root).
    var localAppDirectory: URL {
        applicationSupportDirectory
    }

    /// Flights directory - directly in iCloud Documents (visible as iCloud/AéroCheck/Flights)
    var flightsDirectory: URL {
        if let iCloudDocs = activeICloudDocumentsURL {
            return iCloudDocs.appendingPathComponent(flightsFolderName, isDirectory: true)
        }
        return localAppDirectory.appendingPathComponent(flightsFolderName, isDirectory: true)
    }

    /// Navigation plans directory - directly in iCloud Documents (visible as iCloud/AéroCheck/NavigationPlans)
    var navigationPlansDirectory: URL {
        if let iCloudDocs = activeICloudDocumentsURL {
            return iCloudDocs.appendingPathComponent(navigationPlansFolderName, isDirectory: true)
        }
        return localAppDirectory.appendingPathComponent(navigationPlansFolderName, isDirectory: true)
    }

    /// Flight threads directory — beside the plans, so a thread syncs with the plan it follows. (v5.0.0)
    var flightThreadsDirectory: URL {
        if let iCloudDocs = activeICloudDocumentsURL {
            return iCloudDocs.appendingPathComponent(flightThreadsFolderName, isDirectory: true)
        }
        return localAppDirectory.appendingPathComponent(flightThreadsFolderName, isDirectory: true)
    }

    /// Aerodrome notes directory, beside the plans and threads: it follows "Sync to iCloud" as they do. (6.7.0)
    var aerodromeNotesDirectory: URL {
        if let iCloudDocs = activeICloudDocumentsURL {
            return iCloudDocs.appendingPathComponent(Self.aerodromeNotesFolderName, isDirectory: true)
        }
        return localAppDirectory.appendingPathComponent(Self.aerodromeNotesFolderName, isDirectory: true)
    }

    /// Map tiles directory — kept in local Documents (On this iPhone/AéroCheck/MapData).
    /// Map tiles are non-sensitive **public** chart cache (not personal data), so they stay put:
    /// relocating them is unnecessary for SEC-12 and would orphan an existing tile cache (and the
    /// hardcoded Documents/MapData path in OfflineMapManager). Only sensitive flight/plan/settings
    /// data moves to Application Support.
    var mapTilesDirectory: URL {
        documentsDirectory.appendingPathComponent(mapDataFolderName, isDirectory: true)
    }

    /// Settings file URL - in iCloud Documents if available, otherwise local
    private var settingsFileURL: URL {
        if let iCloudDocs = activeICloudDocumentsURL {
            return iCloudDocs.appendingPathComponent(settingsFileName)
        }
        return localAppDirectory.appendingPathComponent(settingsFileName)
    }

    /// This device's own copy of the settings it last saved, in the local datastore and never in iCloud
    /// Drive (nor in `mergedRootFiles`). settings.json in iCloud Drive is one file for every device on
    /// the Apple ID, and an older build rewrites it without the fields it doesn't know: a 6.10 device
    /// drops the whole mass and balance side. What that file's writer could not express is taken from
    /// here at launch (`AppSettings.takingFile(_:lastSavedHere:)`). (review ST11-13)
    nonisolated static let deviceSettingsFileName = "settings-this-device.json"

    private var deviceSettingsFileURL: URL {
        localAppDirectory.appendingPathComponent(Self.deviceSettingsFileName)
    }

    /// Where settings.json is now: iCloud Drive while it is the active store, else the local datastore.
    var settingsFileLocation: URL { settingsFileURL }

    /// Whether iCloud is available
    var isICloudAvailable: Bool {
        iCloudContainerURL != nil
    }

    /// Whether the datastore is in iCloud Drive right now: iCloud available and the switch on.
    var isUsingICloudDrive: Bool {
        activeICloudDocumentsURL != nil
    }

    /// False only for a datastore confined to a directory (`init(rootDirectory:)`), which must never
    /// be re-pointed at the real iCloud container by an account change. `AppState` reads it too: an
    /// AppState on a confined datastore stays off CloudKit and off the Live Activity.
    let followsICloud: Bool

    // MARK: - Initialization

    /// A datastore confined to `rootDirectory`, for tests.
    ///
    /// The test host IS the app, so `shared` is the simulator app's real datastore. A
    /// `FlightThreadManager` built in a test wrote its threads there, and its `saveTrips` writes the
    /// whole `trips` array — which, before the async load lands, holds only the test's trip. A run
    /// replaced the app's `trips.json` that way and a real two-leg trip disappeared.
    ///
    /// Everything this instance hands out stays under `rootDirectory`: it never resolves the iCloud
    /// container, never runs the Documents → Application Support migration (whose flag lives in
    /// `UserDefaults.standard`), and ignores iCloud account changes.
    ///
    /// `iCloudDocumentsDirectory` stands in for the iCloud Drive container, a plain directory, so the
    /// "Sync to iCloud" gate can be tested; `preferences` keeps the switch (nil: in memory only).
    init(rootDirectory: URL, iCloudDocumentsDirectory: URL? = nil, preferences: UserDefaults? = nil) {
        self.documentsDirectory = rootDirectory.appendingPathComponent("Documents", isDirectory: true)
        self.applicationSupportDirectory = rootDirectory
        self.followsICloud = false
        self.preferences = preferences
        self.usesICloudDrive = preferences?.object(forKey: Self.syncPreferenceKey) as? Bool ?? true
        self.iCloudContainerURL = iCloudDocumentsDirectory?.deletingLastPathComponent()
        self.iCloudDocumentsURL = iCloudDocumentsDirectory
        adoptSyncSwitchIfNeeded()
        runPendingDatastoreMerge()
        createDirectoryStructure()
    }

    private init() {
        self.followsICloud = true
        self.preferences = .standard
        self.usesICloudDrive = UserDefaults.standard.object(forKey: Self.syncPreferenceKey) as? Bool ?? true
        // Cache directory URLs once to avoid repeated calls to
        // url(forUbiquityContainerIdentifier:) which blocks the main thread
        self.documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents")
        let appSupportRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        self.applicationSupportDirectory = appSupportRoot.appendingPathComponent(appFolderName, isDirectory: true)
        // `url(forUbiquityContainerIdentifier:)` can block the calling thread for MANY seconds while
        // iCloud initializes on a fresh install — long enough for the launch watchdog to kill the app
        // (a 0x8badf00d crash) and to make a cold start crawl. Resolve it off-thread with a short cap;
        // a timeout falls back to local storage for this session (the CloudKit sync path still delivers
        // data) and the container resolves on a later, warmer launch. (launch perf / fresh-install fix)
        let container = Self.resolveUbiquityContainer(identifier: "iCloud.com.fetzu.aerocheck", timeout: 2.0)
        self.iCloudContainerURL = container
        self.iCloudDocumentsURL = container?.appendingPathComponent("Documents", isDirectory: true)

        // One-time relocation of any existing local-fallback data out of the exposed Documents
        // root into Application Support, BEFORE creating the (possibly-overlapping) new dirs. (SEC-12)
        migrateLocalDatastoreIfNeeded()

        // Before anything loads: a device that had the switch off kept its data in iCloud Drive
        // until now, and reads it locally from this build on.
        adoptSyncSwitchIfNeeded()
        runPendingDatastoreMerge()

        createDirectoryStructure()

        observeUbiquityIdentityChanges()

        // After the owed merge, which reads the records.
        Task { [weak self] in await self?.pruneDeletionRecordsOffMain() }
    }

    /// Re-resolves the ubiquity container when the iCloud account changes. (RES-03)
    ///
    /// The container used to be resolved exactly once per process, in `init`. If the pilot signed
    /// out, switched Apple ID, or disabled iCloud Drive mid-session, every subsequent read and write
    /// kept using the previous account's container path for the life of the process — writing the
    /// new account's flights into the old account's container, or continuing to read the old
    /// account's data. The same staleness applied in reverse: a container that timed out at launch
    /// (the 2 s cap below) stayed nil until the app was killed, silently keeping the session
    /// local-only even after iCloud became available.
    ///
    /// `NSUbiquityIdentityDidChangeNotification` is the documented signal for exactly this.
    private func observeUbiquityIdentityChanges() {
        NotificationCenter.default.addObserver(
            forName: .NSUbiquityIdentityDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reresolveUbiquityContainer()
            }
        }
    }

    /// Re-resolves the container and re-points the cached directory URLs. (RES-03)
    ///
    /// The directory properties are computed from `iCloudDocumentsURL`, so re-pointing that one
    /// value is enough for every path to follow. Uses the same short timeout as launch: this runs on
    /// the main thread from a notification, and blocking it for the multi-second worst case of
    /// `url(forUbiquityContainerIdentifier:)` is exactly what the launch path already avoids.
    func reresolveUbiquityContainer() {
        guard followsICloud else { return }
        let container = Self.resolveUbiquityContainer(identifier: "iCloud.com.fetzu.aerocheck", timeout: 2.0)
        guard container != iCloudContainerURL else { return }

        iCloudContainerURL = container
        iCloudDocumentsURL = container?.appendingPathComponent("Documents", isDirectory: true)
        AppLog.general.debugLine(
            "iCloud identity changed; container is now \(container == nil ? "unavailable (local-only)" : "available")")
        // A copy the switch owes that had to wait for the container.
        runPendingDatastoreMerge()
        createDirectoryStructure()
    }

    /// Resolves the iCloud ubiquity container off the main thread, waiting at most `timeout` seconds.
    /// Caps the documented multi-second block of `url(forUbiquityContainerIdentifier:)` so a cold/fresh
    /// install can't stall (and watchdog-crash) the launch. On a timeout, returns nil → local fallback
    /// for this session; the container resolves on a later launch. (launch perf / fresh-install fix)
    nonisolated static func resolveUbiquityContainer(identifier: String, timeout: TimeInterval) -> URL? {
        final class Box: @unchecked Sendable { var value: URL? }
        let box = Box()
        let semaphore = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            box.value = FileManager.default.url(forUbiquityContainerIdentifier: identifier)
            semaphore.signal()
        }
        // Read box.value only on a confirmed signal (the write happens-before it); a timeout returns nil.
        return semaphore.wait(timeout: .now() + timeout) == .success ? box.value : nil
    }

    /// Migration flag key. Bump the suffix if the datastore layout changes again.
    private static let migrationFlagKey = "datastoreMigratedToApplicationSupport_v1"

    /// Moves any pre-existing local datastore items from the Documents root (the old location) into
    /// Application Support exactly once. Safe and idempotent: an item is moved only if it exists at
    /// the source and is absent at the destination, so a partial/interrupted run never loses data.
    private func migrateLocalDatastoreIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.migrationFlagKey) else { return }
        Self.migrateLocalDatastore(
            from: documentsDirectory,
            to: applicationSupportDirectory,
            fileManager: FileManager.default
        )
        defaults.set(true, forKey: Self.migrationFlagKey)
    }

    /// Pure, testable migration: moves each known datastore item from `oldBase` to `newBase` when
    /// it exists at the source and is absent at the destination. Returns the count moved.
    @discardableResult
    nonisolated static func migrateLocalDatastore(
        from oldBase: URL,
        to newBase: URL,
        fileManager: FileManager
    ) -> Int {
        // Only sensitive personal data is relocated. Map tiles (MapData) are non-sensitive public
        // cache and deliberately stay in Documents.
        let items = [
            "Flights", "NavigationPlans",
            "settings.json", "flights_index.json", "plans_index.json", "active_flight.json",
        ]
        try? fileManager.createDirectory(at: newBase, withIntermediateDirectories: true)
        var moved = 0
        for item in items {
            let src = oldBase.appendingPathComponent(item)
            let dst = newBase.appendingPathComponent(item)
            guard fileManager.fileExists(atPath: src.path),
                  !fileManager.fileExists(atPath: dst.path) else { continue }
            do {
                try fileManager.moveItem(at: src, to: dst)
                moved += 1
            } catch {
                AppLog.general.debugLine("Datastore migration: failed to move \(item): \(error.localizedDescription)")
            }
        }
        if moved > 0 {
            AppLog.general.debugLine("Datastore migration: moved \(moved) item(s) to Application Support")
        }
        return moved
    }

    // MARK: - "Sync to iCloud" and the iCloud Drive store

    /// The device's switch, in `preferences`. The same key `SyncManager` keeps its CloudKit switch
    /// under, so one device-local value decides both.
    nonisolated static let syncPreferenceKey = "iCloudSyncEnabled"

    /// The copy between the two stores the switch still owes, if any (`MergeDirection` raw value).
    nonisolated static let pendingMergeKey = "iCloudDrivePendingMerge_v1"

    /// Set once this install has adopted the switch for iCloud Drive (see `adoptSyncSwitchIfNeeded`).
    nonisolated static let switchAdoptedKey = "iCloudDriveSwitchAdopted_v1"

    enum MergeDirection: String {
        /// iCloud Drive → local: the switch went off.
        case toLocal
        /// Local → iCloud Drive: the switch went back on.
        case toICloud
    }

    /// In-memory stand-ins for a datastore without `preferences`.
    private var memoryPendingMerge: MergeDirection?
    private var memorySwitchAdopted = false

    private var pendingMerge: MergeDirection? {
        get {
            guard let preferences else { return memoryPendingMerge }
            return preferences.string(forKey: Self.pendingMergeKey).flatMap(MergeDirection.init(rawValue:))
        }
        set {
            guard let preferences else { memoryPendingMerge = newValue; return }
            preferences.set(newValue?.rawValue, forKey: Self.pendingMergeKey)
        }
    }

    /// Whether this device has a stored choice. Without one (a fresh install), `AppState` adopts
    /// the value in the settings it loads.
    var hasStoredSyncPreference: Bool {
        preferences?.object(forKey: Self.syncPreferenceKey) != nil
    }

    /// Turns the iCloud Drive store on or off with the switch. Returns whether the store moved.
    ///
    /// The store being left is not touched: what is in iCloud Drive stays there when the switch goes
    /// off, and the local files stay when it goes back on. It is copied into the one taken up (files
    /// missing there, or newer), so nothing the pilot saw disappears, except what the pilot deleted:
    /// the deletion records keep it out, and a stale copy of it in the store taken up is retired
    /// (6.1). Observers of `.datastoreLocationDidChange` then load what the new store adds.
    @discardableResult
    func setUsesICloudDrive(_ enabled: Bool) -> Bool {
        preferences?.set(enabled, forKey: Self.syncPreferenceKey)
        guard enabled != usesICloudDrive else { return false }
        usesICloudDrive = enabled
        pendingMerge = enabled ? .toICloud : .toLocal
        runPendingDatastoreMerge()
        createDirectoryStructure()
        NotificationCenter.default.post(name: .datastoreLocationDidChange, object: self)
        return true
    }

    /// Up to this build, a device with the switch off still kept everything in iCloud Drive. The
    /// first launch with the switch covering iCloud Drive therefore owes such a device a copy of it
    /// in the local store, or its logbook would come up empty. Once per install.
    private func adoptSyncSwitchIfNeeded() {
        let adopted = preferences?.bool(forKey: Self.switchAdoptedKey) ?? memorySwitchAdopted
        guard !adopted else { return }
        setAsidePreSwitchTrips()
        if !usesICloudDrive { pendingMerge = .toLocal }
        if let preferences { preferences.set(true, forKey: Self.switchAdoptedKey) } else { memorySwitchAdopted = true }
    }

    /// Where a local trips.json that predates the switch is kept (`setAsidePreSwitchTrips`).
    nonisolated static let preSwitchTripsFileName = "trips.pre-switch.json"

    /// Up to this build, a local trips.json was never the datastore's file while iCloud Drive was
    /// available: it is the pre-5.0.1 one (trips lived there before they moved to iCloud Drive), or
    /// one written in a session where iCloud could not be reached. The iCloud copy superseded both,
    /// and nothing read them again. Left where it is, the switch would now merge it trip by trip into
    /// the local store the first time it goes off, bringing back trips dissolved since.
    ///
    /// So, once per install and when iCloud Drive holds a readable trips.json, the local one is set
    /// aside under another name: kept, not deleted, and read by nothing. When iCloud Drive holds none,
    /// the local file stays: it is then the only copy of the trips, and `loadTripsOffMain` reads it.
    private func setAsidePreSwitchTrips() {
        guard let iCloudDocs = iCloudDocumentsURL else { return }
        let fileManager = FileManager.default
        let local = localAppDirectory.appendingPathComponent(Self.tripsFileName)
        let cloud = iCloudDocs.appendingPathComponent(Self.tripsFileName)
        let aside = localAppDirectory.appendingPathComponent(Self.preSwitchTripsFileName)
        guard fileManager.fileExists(atPath: local.path), fileManager.fileExists(atPath: cloud.path),
              Self.isLocallyMaterialized(cloud),
              (try? Data(contentsOf: cloud)).flatMap(Self.decodeTrips) != nil,
              !fileManager.fileExists(atPath: aside.path) else { return }
        do {
            try fileManager.moveItem(at: local, to: aside)
            AppLog.general.debugLine("Set the pre-switch local trips.json aside")
        } catch {
            AppLog.general.debugLine("Could not set the pre-switch trips.json aside: \(error.localizedDescription)")
        }
    }

    /// Runs the copy the switch owes, once iCloud Drive can be reached.
    ///
    /// A file iCloud has not downloaded yet cannot be copied without waiting on the network: its
    /// download is requested and the copy stays owed until a later launch finds it. A copy owed in
    /// the direction the switch no longer points is dropped: the other direction has replaced it.
    func runPendingDatastoreMerge() {
        guard let direction = pendingMerge else { return }
        guard (direction == .toICloud) == usesICloudDrive else {
            pendingMerge = nil
            return
        }
        guard let iCloudDocs = iCloudDocumentsURL else { return }
        let result: DatastoreMergeResult
        switch direction {
        case .toLocal:
            result = Self.mergeDatastore(from: iCloudDocs, into: localAppDirectory,
                                         retiringInto: retiredDirectory, fileManager: .default)
        case .toICloud:
            result = Self.mergeDatastore(from: localAppDirectory, into: iCloudDocs,
                                         retiringInto: retiredDirectory, fileManager: .default)
        }
        AppLog.general.publicLine(
            "Datastore merge \(direction.rawValue): copied \(result.copied), retired \(result.retired), "
                + "\(result.records) deletion record(s), waiting on \(result.notDownloaded) download(s)")
        if result.notDownloaded == 0 { pendingMerge = nil }
    }

    /// What a merge copied, retired and owes.
    struct DatastoreMergeResult: Equatable {
        var copied = 0
        /// Files (and trips) left behind because they are not downloaded yet, or because only a
        /// deletion record not downloaded yet could decide them: the merge stays owed.
        var notDownloaded = 0
        /// Dead copies in the destination moved to `Retired/` (trips: dropped from `trips.json`).
        var retired = 0
        /// Deletion records copied across.
        var records = 0
    }

    /// The folders and root files the switch moves between the stores. The plans index is left out:
    /// it records the filename each plan was last written under IN THAT STORE, and the next plan
    /// save rewrites it for the store it lands in.
    nonisolated static let mergedFolders = ["Flights", "NavigationPlans", "FlightThreads", aerodromeNotesFolderName]
    nonisolated static let mergedRootFiles = ["settings.json", tripsFileName]

    /// The kind of item each merged folder holds, for its deletion records.
    nonisolated static func deletionKind(ofFolder folder: String) -> DeletionRecord.Kind {
        switch folder {
        case "Flights": return .flight
        case "NavigationPlans": return .plan
        case aerodromeNotesFolderName: return .aerodromeNote
        default: return .thread
        }
    }

    /// Copies every datastore file of `source` that `destination` lacks, or holds an older copy of.
    /// Pure file work, so it is tested on plain directories.
    ///
    /// `trips.json` is the exception to "file by file": it holds every trip, so it is merged trip by
    /// trip (`mergeTrips`).
    ///
    /// Deletion records (6.1): the records of both stores together say which copies are dead (not
    /// edited since their item's deletion). A dead copy in the source is not copied, a dead copy in
    /// the destination is retired (copied to `retired`, local and never synced, then removed), and
    /// the records follow the store. Without a record of a kind, that kind takes #203's path
    /// unchanged. The store being left is not touched, as in #203.
    nonisolated static func mergeDatastore(from source: URL, into destination: URL, retiringInto retired: URL,
                                           now: Date = Date(), fileManager: FileManager) -> DatastoreMergeResult {
        var result = DatastoreMergeResult()
        let ledger = DeletionRecords.read(storeRoot: source, now: now, fileManager: fileManager)
            .merging(DeletionRecords.read(storeRoot: destination, now: now, fileManager: fileManager))
        for folder in mergedFolders {
            let from = source.appendingPathComponent(folder, isDirectory: true)
            let to = destination.appendingPathComponent(folder, isDirectory: true)
            let kind = deletionKind(ofFolder: folder)
            let recorded = ledger.idPrefixes(of: kind)
            // The destination's dead copies first, so a live copy from the source can take their place
            // whatever the two files' dates.
            if !recorded.isEmpty {
                retireDeadCopies(in: to, kind: kind, ledger: ledger, recorded: recorded, retiringInto: retired,
                                 now: now, fileManager: fileManager, result: &result)
            }
            guard let entries = try? fileManager.contentsOfDirectory(
                at: from, includingPropertiesForKeys: [.contentModificationDateKey, .ubiquitousItemDownloadingStatusKey])
            else { continue }
            try? fileManager.createDirectory(at: to, withIntermediateDirectories: true)
            for entry in entries {
                let name = entry.lastPathComponent
                // An evicted iCloud file shows as ".<name>.icloud".
                if name.hasPrefix("."), name.hasSuffix(".icloud") {
                    let real = String(name.dropFirst().dropLast(".icloud".count))
                    try? fileManager.startDownloadingUbiquitousItem(at: from.appendingPathComponent(real))
                    result.notDownloaded += 1
                    continue
                }
                guard entry.pathExtension == "json", !indexFileNames.contains(name) else { continue }
                if !recorded.isEmpty, DeletionRecords.needsProbe(name, prefixes: recorded), isLocallyMaterialized(entry),
                   let copy = DeletionRecords.probe(entry, kind: kind) {
                    switch ledger.verdict(kind, id: copy.id, stamp: copy.stamp) {
                    case .dead:
                        continue
                    case .unknown:
                        result.notDownloaded += 1
                        continue
                    case .alive:
                        break
                    }
                }
                copyIfNewer(entry, to: to.appendingPathComponent(name), fileManager: fileManager, result: &result)
            }
        }
        for file in mergedRootFiles {
            let from = source.appendingPathComponent(file)
            if file == tripsFileName {
                mergeTrips(from: from, into: destination.appendingPathComponent(file), ledger: ledger,
                           retiringInto: retired, now: now, fileManager: fileManager, result: &result)
            } else if fileManager.fileExists(atPath: from.path) {
                copyIfNewer(from, to: destination.appendingPathComponent(file), fileManager: fileManager, result: &result)
            } else {
                let placeholder = source.appendingPathComponent(".\(file).icloud")
                if fileManager.fileExists(atPath: placeholder.path) {
                    try? fileManager.startDownloadingUbiquitousItem(at: from)
                    result.notDownloaded += 1
                }
            }
        }
        copyDeletionRecords(from: source, into: destination, now: now, fileManager: fileManager, result: &result)
        return result
    }

    /// Retires every copy in `folder` that the records say is dead. Never a file iCloud has not
    /// downloaded (the loaders judge it once it is here), never one only an undated record covers.
    private nonisolated static func retireDeadCopies(in folder: URL, kind: DeletionRecord.Kind, ledger: DeletionLedger,
                                                     recorded: Set<String>, retiringInto retired: URL, now: Date,
                                                     fileManager: FileManager, result: inout DatastoreMergeResult) {
        guard let entries = try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
        for entry in entries where entry.pathExtension == "json" && !indexFileNames.contains(entry.lastPathComponent) {
            guard DeletionRecords.needsProbe(entry.lastPathComponent, prefixes: recorded),
                  isLocallyMaterialized(entry),
                  let copy = DeletionRecords.probe(entry, kind: kind),
                  ledger.isDead(kind, id: copy.id, stamp: copy.stamp) else { continue }
            if DeletionRecords.retire(entry, kind: kind, retiredRoot: retired, now: now, fileManager: fileManager) {
                result.retired += 1
            }
        }
    }

    /// The records follow the store: each one the destination lacks, or holds an older date of, is
    /// copied there. One not downloaded on either side keeps the merge owed (never written next to
    /// an evicted file, which would make an iCloud conflict of it). An unreadable one is not spread.
    private nonisolated static func copyDeletionRecords(from source: URL, into destination: URL, now: Date,
                                                        fileManager: FileManager, result: inout DatastoreMergeResult) {
        let from = DeletionRecords.folder(in: source)
        let to = DeletionRecords.folder(in: destination)
        guard let names = try? fileManager.contentsOfDirectory(atPath: from.path) else { return }
        for name in names {
            if name.hasPrefix("."), name.hasSuffix(".icloud") {
                let real = String(name.dropFirst().dropLast(".icloud".count))
                guard DeletionRecords.parseFileName(real) != nil else { continue }
                try? fileManager.startDownloadingUbiquitousItem(at: from.appendingPathComponent(real))
                result.notDownloaded += 1
                continue
            }
            guard DeletionRecords.parseFileName(name) != nil else { continue }
            let url = from.appendingPathComponent(name)
            guard isLocallyMaterialized(url) else {
                try? fileManager.startDownloadingUbiquitousItem(at: url)
                result.notDownloaded += 1
                continue
            }
            guard let record = DeletionRecords.readRecord(at: url, now: now) else { continue }
            let target = to.appendingPathComponent(name)
            if fileManager.fileExists(atPath: evictedPlaceholder(of: target).path)
                || (fileManager.fileExists(atPath: target.path) && !isLocallyMaterialized(target)) {
                try? fileManager.startDownloadingUbiquitousItem(at: target)
                result.notDownloaded += 1
                continue
            }
            if let present = DeletionRecords.readRecord(at: target, now: now), present.deletedAt >= record.deletedAt {
                continue
            }
            do {
                try fileManager.createDirectory(at: to, withIntermediateDirectories: true)
                if fileManager.fileExists(atPath: target.path) { try fileManager.removeItem(at: target) }
                try fileManager.copyItem(at: url, to: target)
                try? fileManager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                               ofItemAtPath: target.path)
                result.records += 1
            } catch {
                AppLog.general.debugLine("Datastore merge: could not copy a deletion record: \(error.localizedDescription)")
            }
        }
    }

    /// Copies `source` over `destination` when the destination is missing or older.
    private nonisolated static func copyIfNewer(_ source: URL, to destination: URL, fileManager: FileManager,
                                                result: inout DatastoreMergeResult) {
        guard isLocallyMaterialized(source) else {
            try? fileManager.startDownloadingUbiquitousItem(at: source)
            result.notDownloaded += 1
            return
        }
        let modified = { (url: URL) in
            (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
        if fileManager.fileExists(atPath: destination.path) {
            guard let sourceDate = modified(source), let destinationDate = modified(destination),
                  sourceDate > destinationDate else { return }
            try? fileManager.removeItem(at: destination)
        }
        do {
            try fileManager.copyItem(at: source, to: destination)
            try? fileManager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                           ofItemAtPath: destination.path)
            result.copied += 1
        } catch {
            AppLog.general.debugLine("Datastore merge: could not copy \(source.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// The name iCloud gives a file it has evicted: ".<name>.icloud", beside where the file was.
    private nonisolated static func evictedPlaceholder(of url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
    }

    /// Merges `trips.json` trip by trip: the union of both stores' trips, and for a trip in both,
    /// the copy with the later `updatedAt` (`Trip.merged`).
    ///
    /// The file holds EVERY trip, so copying it whole (newer file wins, as #203 did) replaced the
    /// other store's trips with this one's: a trip only the other store held (formed on another
    /// device) was gone from it, while its legs, one file each, kept pointing at it.
    ///
    /// Both files must be downloaded and decode. A source that does not decode (damaged, or written
    /// by a build this one cannot read) is left where it is and never replaces a readable file; a
    /// destination that does not decode is replaced by a newer source, the whole-file rule of #203.
    /// A side not downloaded yet keeps the merge owed, like any other file: writing a new trips.json
    /// over an evicted one would make an iCloud conflict of it.
    ///
    /// Deletion records: a dissolved trip (dead, `Trip.updatedAt` not later than its record) is not
    /// brought in, and leaves the destination's file, whose previous version is parked in
    /// `Retired/trip/` first. A trip only an undated record covers is not brought in either, and the
    /// merge stays owed.
    private nonisolated static func mergeTrips(from source: URL, into destination: URL, ledger: DeletionLedger,
                                               retiringInto retired: URL, now: Date, fileManager: FileManager,
                                               result: inout DatastoreMergeResult) {
        func owed(_ url: URL) {
            try? fileManager.startDownloadingUbiquitousItem(at: url)
            result.notDownloaded += 1
        }
        func write(_ trips: [Trip]) -> Bool {
            do {
                try encodeTrips(trips).write(to: destination, options: protectedWriteOptions)
                return true
            } catch {
                AppLog.general.debugLine("Datastore merge: could not write the merged trips: \(error.localizedDescription)")
                return false
            }
        }
        /// The trips that may come in: the dead ones never do, nor (owed) one only an undated record covers.
        func incomingLive(_ trips: [Trip]) -> [Trip] {
            trips.filter { trip in
                switch ledger.verdict(.trip, id: trip.id, stamp: trip.updatedAt) {
                case .alive: return true
                case .dead: return false
                case .unknown:
                    result.notDownloaded += 1
                    return false
                }
            }
        }
        let sourceExists = fileManager.fileExists(atPath: source.path)
        if !sourceExists, fileManager.fileExists(atPath: evictedPlaceholder(of: source).path) { return owed(source) }
        if sourceExists, !isLocallyMaterialized(source) { return owed(source) }
        // Nothing to bring in, and no record that could take a trip out of the destination.
        guard sourceExists || ledger.contains(.trip) else { return }

        guard fileManager.fileExists(atPath: destination.path) else {
            guard sourceExists else { return }
            if fileManager.fileExists(atPath: evictedPlaceholder(of: destination).path) { return owed(destination) }
            // Nothing to merge with: the plain copy, without the trips dissolved since.
            if ledger.contains(.trip), let incoming = (try? Data(contentsOf: source)).flatMap(decodeTrips) {
                let live = incomingLive(incoming)
                if live.count < incoming.count {
                    if write(live) { result.copied += 1 }
                    return
                }
            }
            return copyIfNewer(source, to: destination, fileManager: fileManager, result: &result)
        }
        guard isLocallyMaterialized(destination) else { return sourceExists ? owed(destination) : () }

        let incoming = sourceExists ? (try? Data(contentsOf: source)).flatMap(decodeTrips) : []
        if incoming == nil {
            AppLog.general.debugLine("Datastore merge: the trips.json being left does not decode, not copied")
        }
        guard let present = (try? Data(contentsOf: destination)).flatMap(decodeTrips) else {
            guard sourceExists, incoming != nil else { return }
            AppLog.general.debugLine("Datastore merge: trips.json does not decode here, keeping the newer file")
            return copyIfNewer(source, to: destination, fileManager: fileManager, result: &result)
        }
        // An unreadable source brings nothing, and replaces nothing.
        let arriving = incomingLive(incoming ?? [])
        let staying = present.filter { !ledger.isDead(.trip, id: $0.id, stamp: $0.updatedAt) }
        let merged = Trip.merged(staying, with: arriving)
        guard merged != present else { return }
        let dropped = present.count - staying.count
        if dropped > 0 {
            guard DeletionRecords.park(destination, kind: .trip, retiredRoot: retired, now: now,
                                       fileManager: fileManager) else { return }
        }
        guard write(merged) else { return }
        result.retired += dropped
        if merged != staying { result.copied += 1 }
    }

    // MARK: - Deletion records (6.1)

    /// The root of the store in use: iCloud Drive's Documents, or the local Application Support folder.
    var activeStoreRoot: URL {
        activeICloudDocumentsURL ?? localAppDirectory
    }

    /// Where dead copies are retired: in the local store, never synced, purged after 30 days.
    var retiredDirectory: URL {
        localAppDirectory.appendingPathComponent(DeletionRecords.retiredFolderName, isDirectory: true)
    }

    /// The pilot deleted `id`: recorded in the store in use, so the other store's copy, or one a
    /// plain copy puts back, stays deleted. Called where the deletion is the pilot's intent (the
    /// Logbook, Routes, "Cancel flight", joining legs, a dissolved trip), never by the file deletes
    /// that tidy up after a rename or by the CloudKit ingest: those remove files of items that live
    /// on, and a record there would later kill the real copy in the other store.
    ///
    /// `stamp` is the content stamp of the copy being deleted: a copy stamped ahead of this device's
    /// clock (another device's clock runs ahead) is still covered, within the clock skew a record
    /// may carry.
    func recordDeletion(_ kind: DeletionRecord.Kind, id: UUID, stamp: Date? = nil, at now: Date = Date()) {
        let ceiling = now.addingTimeInterval(FlightDataLimits.maxClockSkew)
        let deletedAt = min(max(now, stamp ?? now), ceiling)
        DeletionRecords.write(kind, id: id, deletedAt: deletedAt, storeRoot: activeStoreRoot)
    }

    /// CloudKit says another device deleted `id`: recorded in the store in use too, unless a record
    /// of it is there already (downloaded or not). The deleting device's own record, when it arrives
    /// through iCloud Drive, carries the real date; this one is for a device that deleted with
    /// CloudKit but without iCloud Drive. `deletedAt` is the receipt (`now`), raised to the stamp of
    /// the copy this device held, as `recordDeletion` does. Create-if-absent keeps the two channels
    /// idempotent: whichever arrives first, the file removal and the record converge.
    func recordDeletionIfAbsent(_ kind: DeletionRecord.Kind, id: UUID, stamp: Date? = nil, at now: Date = Date()) {
        guard DeletionRecords.mark(kind, id: id, storeRoot: activeStoreRoot, now: now) == nil else { return }
        recordDeletion(kind, id: id, stamp: stamp, at: now)
    }

    /// The active store's records of the given kinds, read off the main actor.
    func deletionLedgerOffMain(kinds: Set<DeletionRecord.Kind>) async -> DeletionLedger {
        let root = activeStoreRoot
        return await Task.detached(priority: .utility) {
            DeletionRecords.read(storeRoot: root, kinds: kinds)
        }.value
    }

    /// The record of one item in either store. The other store too: a flight deleted with the switch
    /// on and imported back with it off has its record in iCloud Drive only, and the next switch-on
    /// would take the imported copy for the deleted one.
    func deletionMark(_ kind: DeletionRecord.Kind, id: UUID) -> DeletionLedger.Mark? {
        let roots = [localAppDirectory, iCloudDocumentsURL].compactMap { $0 }
        var found: DeletionLedger.Mark?
        for root in roots {
            guard let mark = DeletionRecords.mark(kind, id: id, storeRoot: root) else { continue }
            var combined = found ?? DeletionLedger.Mark()
            if let deletedAt = mark.deletedAt { combined.deletedAt = max(combined.deletedAt ?? deletedAt, deletedAt) }
            combined.undated = combined.undated || mark.undated
            found = combined
        }
        return found
    }

    /// The active store's records past their lifetime, and the retired copies past theirs. At launch,
    /// after the owed merge, off the main thread; the store not in use is left alone.
    @discardableResult
    func pruneDeletionRecordsOffMain(now: Date = Date()) async -> (records: Int, retired: Int) {
        let root = activeStoreRoot
        let retired = retiredDirectory
        let pruned = await Task.detached(priority: .background) {
            DeletionRecords.prune(storeRoot: root, retiredRoot: retired, now: now)
        }.value
        if pruned.records + pruned.retired > 0 {
            AppLog.general.publicLine("Pruned \(pruned.records) deletion record(s) and \(pruned.retired) retired file(s)")
        }
        return pruned
    }

    // MARK: - Directory Management

    /// Creates the required directory structure
    private func createDirectoryStructure() {
        let fileManager = FileManager.default

        do {
            // Create map data folder (local only - On this iPhone/AéroCheck/MapData)
            try fileManager.createDirectory(at: mapTilesDirectory, withIntermediateDirectories: true)

            // Create iCloud Documents directory if it is the active store (nothing is created in
            // iCloud Drive while "Sync to iCloud" is off)
            if let iCloudDocs = activeICloudDocumentsURL {
                try fileManager.createDirectory(at: iCloudDocs, withIntermediateDirectories: true)
            }

            // Create flights and navigation plans folders (iCloud or local)
            try fileManager.createDirectory(at: flightsDirectory, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: navigationPlansDirectory, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: flightThreadsDirectory, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: aerodromeNotesDirectory, withIntermediateDirectories: true)

            if isUsingICloudDrive {
                AppLog.general.debugLine("Directory structure created with iCloud at: \(flightsDirectory.path)")
            } else {
                AppLog.general.debugLine("Directory structure created locally at: \(localAppDirectory.path)")
            }
        } catch {
            AppLog.general.debugLine("Failed to create directory structure: \(error.localizedDescription)")
        }
    }

    // MARK: - Settings Persistence

    /// Save settings to file
    func saveSettings(_ settings: AppSettings) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(settings)
            try data.write(to: settingsFileURL, options: Self.protectedWriteOptions)
            // Only while settings.json is the shared one: a local settings.json is this device's own already.
            if isUsingICloudDrive {
                try data.write(to: deviceSettingsFileURL, options: Self.protectedWriteOptions)
            }
            AppLog.general.debugLine("Settings saved to file")
        } catch {
            AppLog.general.debugLine("Failed to save settings: \(error.localizedDescription)")
        }
    }

    /// Load settings from file. Called synchronously from `AppState.init` — must never block on
    /// iCloud: an evicted (not-locally-materialized) file would make `Data(contentsOf:)` wait on an
    /// on-demand download, long enough on a slow network to trip the launch watchdog (0x8badf00d).
    /// In that case we kick the download and return nil; the async top-up in `AppState.init`
    /// adopts the file once it is local. (PERF-25)
    func loadSettings() -> AppSettings? {
        let url = settingsFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        guard Self.isLocallyMaterialized(url) else {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            return nil
        }
        return Self.decodeSettings(at: url)
    }

    /// The settings this device last saved itself (see `deviceSettingsFileName`). Local, so it never
    /// waits on iCloud. Nil before the first save of a 6.11 build, or while settings.json is local
    /// (then that file is this device's own already).
    func loadDeviceSettingsCopy() -> AppSettings? {
        guard isUsingICloudDrive, FileManager.default.fileExists(atPath: deviceSettingsFileURL.path) else { return nil }
        return Self.decodeSettings(at: deviceSettingsFileURL)
    }

    /// Loads + decodes settings OFF the main actor (blocking on an iCloud download is acceptable
    /// on a background executor). Returns nil if the file doesn't exist or fails to decode. (PERF-25)
    func loadSettingsOffMain() async -> AppSettings? {
        let url = settingsFileURL
        return await Task.detached(priority: .utility) {
            Self.decodeSettings(at: url)
        }.value
    }

    /// Pure settings decode, no main-actor state.
    nonisolated static func decodeSettings(at url: URL) -> AppSettings? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            // Evicted placeholder: request materialization so a later read finds it.
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            return nil
        }
        do {
            let data = try Data(contentsOf: url)
            let settings = try JSONDecoder().decode(AppSettings.self, from: data)
            AppLog.general.debugLine("Settings loaded from file")
            return settings
        } catch {
            AppLog.general.debugLine("Failed to load settings: \(error.localizedDescription)")
            keepUnreadableCopy(of: url)
            return nil
        }
    }

    /// A settings file that is there but can't be read is kept beside itself before anything can
    /// write over it (`settings.unreadable.json`), so it can still be looked at or put back by hand.
    /// (review ST11-16)
    nonisolated static func keepUnreadableCopy(of url: URL) {
        let copy = unreadableCopyURL(for: url)
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: copy)
        try? fileManager.copyItem(at: url, to: copy)
    }

    nonisolated static func unreadableCopyURL(for url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("unreadable.json")
    }

    /// Whether settings.json is there, read or not: downloaded, still in iCloud only, or a file that
    /// doesn't decode. While it is and this launch hasn't read it, nothing may write defaults over it.
    /// (review ST11-16)
    var settingsFileIsThere: Bool {
        let url = settingsFileURL
        let placeholder = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).icloud")
        return FileManager.default.fileExists(atPath: url.path)
            || FileManager.default.fileExists(atPath: placeholder.path)
    }

    /// Whether an iCloud-backed file is downloaded locally (reading it cannot block on the network).
    /// Non-iCloud files (or files whose metadata can't be read) are treated as materialized.
    nonisolated static func isLocallyMaterialized(_ url: URL) -> Bool {
        guard let status = (try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]))?
            .ubiquitousItemDownloadingStatus else { return true }
        return status != .notDownloaded
    }

    /// Requests download of every evicted/placeholder item in an iCloud-backed directory so the
    /// next load pass finds them materialized. Safe no-op for local directories. (PERF-25)
    nonisolated static func requestICloudDownloads(in directory: URL) {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.ubiquitousItemDownloadingStatusKey]
        ) else { return }
        for url in files where url.lastPathComponent.hasSuffix(".icloud") || !isLocallyMaterialized(url) {
            try? fileManager.startDownloadingUbiquitousItem(at: url)
        }
    }

    // MARK: - Active Flight Checkpoint (crash recovery)

    /// Local (non-synced) crash-recovery checkpoint for the in-progress flight.
    /// Kept local on purpose: it must be readable immediately at next launch on *this* device
    /// and must never wait on iCloud. It is cleared once the flight ends and the real flight
    /// file is written. (PERF-02 / PERF-13)
    var activeFlightStateURL: URL {
        localAppDirectory.appendingPathComponent("active_flight.json")
    }

    /// Atomically writes the active-flight checkpoint. Declared `nonisolated static` so the
    /// encode/write can run off the main actor during a long flight — only `Data` and `URL`
    /// (both Sendable) cross the actor boundary.
    nonisolated static func writeActiveFlightStateData(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: Self.protectedWriteOptions)
    }

    /// The flight's own checklist, beside the checkpoint, written at START (and when a restored flight gets it
    /// back): a relaunch shows the list the flight was flying from the first frame, never another version
    /// published since, nor the built-in English WT9. (review ST11-01)
    var activeFlightChecklistURL: URL {
        localAppDirectory.appendingPathComponent("active_flight_checklist.json")
    }

    /// Append-only NDJSON companion to the checkpoint: one JSON-encoded GPSPoint per line.
    /// The snapshot file carries the (small, constant-size) flight metadata; the track lives here
    /// and is only ever APPENDED to, so per-checkpoint work is O(new points) instead of re-encoding
    /// the entire multi-hour track every ~30 s (which grew quadratically). (PERF-29)
    var activeFlightTrackDeltaURL: URL {
        localAppDirectory.appendingPathComponent("active_flight_track.ndjson")
    }

    /// Appends the given points as NDJSON lines. The file is created atomically on first write;
    /// later writes append via FileHandle. A crash mid-append can at worst tear the LAST line,
    /// which `readActiveFlightTrackDelta` tolerates by skipping undecodable lines. (PERF-29)
    nonisolated static func appendActiveFlightTrackPoints(_ points: [GPSPoint], to url: URL) throws {
        guard !points.isEmpty else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var blob = Data()
        for point in points {
            blob.append(try encoder.encode(point))
            blob.append(0x0A)
        }
        if !FileManager.default.fileExists(atPath: url.path) {
            try blob.write(to: url, options: protectedWriteOptions)
        } else {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: blob)
        }
    }

    /// Reads the delta file, skipping any undecodable (torn/corrupt) lines rather than failing —
    /// a partially-written tail line after a crash must never block recovery. (PERF-29)
    nonisolated static func readActiveFlightTrackDelta(at url: URL) -> [GPSPoint] {
        // SEC-C24: bound the read. Every other ingest path caps point count and byte size
        // (maxGPSPoints on the CloudKit/import paths, maxIngestRecordBytes in SyncManager); this
        // one appended every decodable line from a file of any size.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = attributes[.size] as? Int,
              fileSize <= FlightDataLimits.maxImportEntryBytes
        else {
            AppLog.general.debugLine("Active-flight track delta missing or over size cap; skipping")
            return []
        }
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var points: [GPSPoint] = []
        for line in data.split(separator: 0x0A) where !line.isEmpty {
            if let point = try? decoder.decode(GPSPoint.self, from: line) {
                points.append(point)
                if points.count >= FlightDataLimits.maxGPSPoints {
                    AppLog.general.debugLine("Active-flight track delta hit the point cap; truncating restore")
                    break
                }
            }
        }
        return points
    }

    /// Reads the raw active-flight checkpoint, or nil if none exists.
    func loadActiveFlightStateData() -> Data? {
        guard FileManager.default.fileExists(atPath: activeFlightStateURL.path) else {
            return nil
        }
        // SEC-C24: byte cap before reading, mirroring the delta file above.
        if let attributes = try? FileManager.default.attributesOfItem(atPath: activeFlightStateURL.path),
           let fileSize = attributes[.size] as? Int,
           fileSize > FlightDataLimits.maxImportEntryBytes {
            AppLog.general.debugLine("Active-flight checkpoint over size cap; ignoring")
            return nil
        }
        return try? Data(contentsOf: activeFlightStateURL)
    }

    // MARK: - A checkpoint set aside (review ST11-03, the author's answer of 21 Dec 2026)

    /// Where the checkpoint of a flight END FLIGHT could not save goes when a new flight starts and its save fails
    /// again: one folder per flight, named `<end time>-<flight id>`. Local, as the checkpoint.
    var asideFlightsDirectory: URL {
        localAppDirectory.appendingPathComponent("unsaved_flights", isDirectory: true)
    }

    /// Moves the checkpoint's files (snapshot, track, checklist) into a folder of their own. A move on one volume
    /// takes no free space, so it works on the full disk that made the save fail. False when nothing could be moved.
    @discardableResult
    func setActiveCheckpointAside(flightId: UUID, endedAt: Date) -> Bool {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: activeFlightStateURL.path) else { return false }
        let folder = asideFlightsDirectory
            .appendingPathComponent("\(Int(endedAt.timeIntervalSince1970))-\(flightId.uuidString)", isDirectory: true)
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            try fileManager.moveItem(at: activeFlightStateURL, to: folder.appendingPathComponent(activeFlightStateURL.lastPathComponent))
            for url in [activeFlightTrackDeltaURL, activeFlightChecklistURL] where fileManager.fileExists(atPath: url.path) {
                try? fileManager.moveItem(at: url, to: folder.appendingPathComponent(url.lastPathComponent))
            }
            return true
        } catch {
            AppLog.general.debugLine("Could not set the checkpoint aside: \(error.localizedDescription)")
            return false
        }
    }

    /// Puts the oldest checkpoint set aside back in the checkpoint's place, when that place is free, and says when its
    /// flight ended. Nil when there is none, or a checkpoint is there already (a flight running).
    func takeBackAsideCheckpoint() -> Date? {
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: activeFlightStateURL.path),
              let folders = try? fileManager.contentsOfDirectory(at: asideFlightsDirectory, includingPropertiesForKeys: nil)
        else { return nil }
        for folder in folders.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let snapshot = folder.appendingPathComponent(activeFlightStateURL.lastPathComponent)
            guard fileManager.fileExists(atPath: snapshot.path),
                  let seconds = folder.lastPathComponent.split(separator: "-").first.flatMap({ Double($0) })
            else { try? fileManager.removeItem(at: folder); continue }
            do {
                try? fileManager.removeItem(at: activeFlightTrackDeltaURL)
                try? fileManager.removeItem(at: activeFlightChecklistURL)
                try fileManager.moveItem(at: snapshot, to: activeFlightStateURL)
                for url in [activeFlightTrackDeltaURL, activeFlightChecklistURL] {
                    let kept = folder.appendingPathComponent(url.lastPathComponent)
                    if fileManager.fileExists(atPath: kept.path) { try? fileManager.moveItem(at: kept, to: url) }
                }
                try? fileManager.removeItem(at: folder)
                return Date(timeIntervalSince1970: seconds)
            } catch {
                AppLog.general.debugLine("Could not take back a checkpoint set aside: \(error.localizedDescription)")
                return nil
            }
        }
        return nil
    }

    /// Removes the crash-recovery checkpoint (flight ended / cancelled / restored).
    func clearActiveFlightStateFile() {
        try? FileManager.default.removeItem(at: activeFlightStateURL)
        try? FileManager.default.removeItem(at: activeFlightTrackDeltaURL)
        try? FileManager.default.removeItem(at: activeFlightChecklistURL)
    }

    // MARK: - Flight Persistence (Individual Files)

    /// Generate filename for a flight: YYYYMMDD-HHMM_PLANE.json
    nonisolated static func flightFilename(for flight: Flight) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        let dateStr = formatter.string(from: flight.startTime ?? flight.stopTime ?? Date())
        let plane = flight.airplane.replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "/", with: "-")
        // PR-19: include a short flight-id suffix so two distinct flights of the same aircraft started
        // in the same clock minute (a false start ended and immediately restarted) don't resolve to
        // the same filename and silently overwrite each other. Stable per flight (same id → same name).
        let idSuffix = flight.id.uuidString.prefix(8)
        return "\(dateStr)_\(plane)_\(idSuffix).json"
    }

    /// Whether a saved flight file already exists for this flight. (RES-12)
    ///
    /// `flightFilename(for:)` is stable per flight (same id → same name), so this is an exact check
    /// rather than a heuristic. Used to detect a crash-recovery checkpoint that outlived the flight
    /// it describes: `endFlight()` writes the flight file and only then clears the checkpoint, so a
    /// kill between those two synchronous calls leaves a checkpoint for an already-completed flight.
    func flightFileExists(for flight: Flight) -> Bool {
        let url = flightsDirectory.appendingPathComponent(Self.flightFilename(for: flight))
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// Save a single flight to its own file.
    /// Returns `true` only if the write was confirmed — callers that hold the sole durable copy
    /// (e.g. the crash-recovery checkpoint) must not discard it on `false`. (PR-14)
    @discardableResult
    func saveFlight(_ flight: Flight) -> Bool {
        let fileURL = flightsDirectory.appendingPathComponent(Self.flightFilename(for: flight))

        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            // PR-09: no .prettyPrinted/.sortedKeys for flight files — they carry a large GPS track,
            // and pretty-printing/sorting just inflates encode time and file size. Still valid JSON;
            // existing pretty files decode unchanged.
            let data = try encoder.encode(flight)
            try data.write(to: fileURL, options: Self.protectedWriteOptions)

            AppLog.general.debugLine("Flight saved: \(Self.flightFilename(for: flight))")
            return true
        } catch {
            AppLog.general.debugLine("Failed to save flight: \(error.localizedDescription)")
            return false
        }
    }

    /// Save all flights (saves each to individual file and updates index).
    /// Returns `true` only if every flight file and the index were written. (PR-14)
    @discardableResult
    func saveFlights(_ flights: [Flight]) -> Bool {
        // Save each flight to its own file
        var allSucceeded = true
        for flight in flights {
            if !saveFlight(flight) { allSucceeded = false }
        }

        return allSucceeded
    }

    /// Encode + write the given flight files on the calling executor (no main-actor state). The flights
    /// index is intentionally not touched — it's write-only (`decodeFlights` enumerates the directory).
    /// (iCloud-sync optimization: write an inbound sync batch off-main instead of per-flight on main.)
    nonisolated static func writeFlightFiles(_ flights: [Flight], to directory: URL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        for flight in flights {
            let url = directory.appendingPathComponent(Self.flightFilename(for: flight))
            if let data = try? encoder.encode(flight) {
                try? data.write(to: url, options: Self.protectedWriteOptions)
            }
        }
    }

    /// Save the given flights OFF the main actor (encode + write on a background executor). (iCloud-sync opt)
    func saveFlightsOffMain(_ flights: [Flight]) async {
        guard !flights.isEmpty else { return }
        let directory = flightsDirectory
        await Task.detached(priority: .utility) {
            Self.writeFlightFiles(flights, to: directory)
        }.value
    }

    // The flights summary index (PERF-26: saveFlightsIndex / encodeFlightIndex /
    // rebuildFlightsIndexOffMain / loadFlightSummariesOffMain / FlightIndexEntry) was removed here.
    // It was written on every save, delete and sync ingest, and migrated between datastores, but
    // `loadFlightSummariesOffMain` had no caller anywhere in the app, Watch, Widget or test targets
    // — the index was pure write amplification and, worse, read as a shipped optimisation that was
    // never actually in effect.
    //
    // It also could not have served its stated purpose without further work: the entry carried
    // neither `name` nor `aircraftRegistration`, nor `distanceKilometers` / `blockTime` / `flightTime`,
    // all of which FlightLogView's list and dashboard read. Reviving it would have meant extending
    // the entry AND keeping a full-flight fallback for every optional field on pre-existing index
    // files — i.e. keeping the slow path and adding a fast one.
    //
    // Old `flights_index.json` files are still handled by the datastore migration's move list, so
    // they relocate and get cleaned up rather than being orphaned.

    /// Load all flights from individual files
    func loadFlights() -> [Flight] {
        Self.decodeFlights(in: flightsDirectory,
                           deletions: DeletionFilter.reading(storeRoot: activeStoreRoot, retiredRoot: retiredDirectory,
                                                             kinds: [.flight]))
    }

    /// Loads + decodes all flights OFF the main actor, then returns to the caller. The directory URL
    /// is resolved on the main actor (cheap), but the directory enumeration and per-flight JSON
    /// decode — which includes every GPS track and is the expensive part — run on a background
    /// executor so a large logbook never stalls the main thread at launch / reload. (PR-24)
    func loadFlightsOffMain() async -> [Flight] {
        let directory = flightsDirectory
        let (root, retired) = (activeStoreRoot, retiredDirectory)
        return await Task.detached(priority: .utility) {
            // Kick downloads for any evicted flights so a later reload/relaunch picks them up. (PERF-25)
            Self.requestICloudDownloads(in: directory)
            return Self.decodeFlights(
                in: directory, deletions: DeletionFilter.reading(storeRoot: root, retiredRoot: retired, kinds: [.flight]))
        }.value
    }

    /// Pure directory-enumerate + decode, with no main-actor state, so it can run on any executor.
    ///
    /// `deletions`: the active store's records. A flight deleted on purpose and not edited since is
    /// left out and its file retired: a plain copy (an older build switching, a restore) can put
    /// such a file back, and this is what makes every device converge.
    nonisolated static func decodeFlights(in directory: URL, deletions: DeletionFilter? = nil) -> [Flight] {
        var flights: [Flight] = []
        let fileManager = FileManager.default

        // Ensure directory exists
        guard fileManager.fileExists(atPath: directory.path) else {
            return []
        }

        do {
            let files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            let jsonFiles = files.filter { $0.pathExtension == "json" && !Self.indexFileNames.contains($0.lastPathComponent) }

            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601

            for fileURL in jsonFiles {
                do {
                    let data = try Data(contentsOf: fileURL)
                    let flight = try decoder.decode(Flight.self, from: data)
                    if let deletions, deletions.isDead(.flight, id: flight.id, stamp: flight.modifiedAt) {
                        deletions.retire(fileURL, kind: .flight)
                        continue
                    }
                    // SEC-C23: this directory resolves to the iCloud Documents container — the one
                    // the user sees as iCloud/AéroCheck/Flights — so its contents are editable
                    // outside the app's own import flow and must be checked, not trusted blindly.
                    //
                    // RES-02: but it is checked with `sanitizedForLocalLoad()`, not the all-or-nothing
                    // `validatedForIngest()` this used to share with the CloudKit path. These files are
                    // the ONLY copy of a recorded flight, so a single unusable GPS point anywhere in a
                    // multi-thousand-point track used to delete the entire flight from the logbook —
                    // silently, with no error and no count discrepancy. Salvaging drops the bad points
                    // and keeps the flight; a newer schema is still a hard reject.
                    guard let validated = flight.sanitizedForLocalLoad() else {
                        AppLog.general.debugLine("Skipped flight \(fileURL.lastPathComponent): unreadable (newer schema)")
                        continue
                    }
                    flights.append(validated)
                } catch {
                    AppLog.general.debugLine("Failed to load flight \(fileURL.lastPathComponent): \(error.localizedDescription)")
                }
            }

            // PR-19: keep one flight per id (the freshest by modifiedAt). The collision-safe filename
            // (above) means a flight re-saved after upgrading from the old name scheme can briefly
            // exist under both the old and new filename; loading both would otherwise duplicate it.
            var byId: [UUID: Flight] = [:]
            for flight in flights {
                if let existing = byId[flight.id], existing.modifiedAt >= flight.modifiedAt { continue }
                byId[flight.id] = flight
            }
            flights = Array(byId.values)

            // Sort by start time (newest first)
            flights.sort { ($0.startTime ?? .distantPast) > ($1.startTime ?? .distantPast) }
            AppLog.general.debugLine("Loaded \(flights.count) flights from iCloud")
        } catch {
            AppLog.general.debugLine("Failed to enumerate flights directory: \(error.localizedDescription)")
        }

        return flights
    }

    /// Delete a flight file
    func deleteFlight(_ flight: Flight) {
        let fileURL = flightsDirectory.appendingPathComponent(Self.flightFilename(for: flight))

        do {
            if FileManager.default.fileExists(atPath: fileURL.path) {
                try FileManager.default.removeItem(at: fileURL)
                AppLog.general.debugLine("Deleted flight: \(Self.flightFilename(for: flight))")
            }
        } catch {
            AppLog.general.debugLine("Failed to delete flight: \(error.localizedDescription)")
        }
    }

    // MARK: - Navigation Plan Persistence (Individual Files)

    /// Filename for a navigation plan: YYYYMMDD-HHMM_NAME_<id8>.json.
    ///
    /// The id suffix, as threads have had from the start (6.1): legs split off one route in one pass
    /// ("Land here", several stops at once) share the route's name and the minute they were made, so
    /// without it every leg was written to the same file and only the last one survived a relaunch.
    nonisolated static func navigationPlanFilename(for plan: FlightPlan) -> String {
        let base = legacyNavigationPlanFilename(for: plan).dropLast(".json".count)
        return "\(base)_\(plan.id.uuidString.prefix(8)).json"
    }

    /// The name a plan was written under before 6.1: YYYYMMDD-HHMM_NAME.json. Still read (every file
    /// in the folder is), and removed once the plan is written again or deleted, when it holds that
    /// plan: two plans could share it.
    nonisolated static func legacyNavigationPlanFilename(for plan: FlightPlan) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        let dateStr = formatter.string(from: plan.createdAt)
        let name = plan.name.isEmpty ? "Plan" : plan.name
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "/", with: "-")
            .prefix(20)
        return "\(dateStr)_\(name).json"
    }

    /// Whether the plan file at `url` is the plan `id`: only then may it be removed under a name
    /// another plan could share.
    nonisolated static func planFile(at url: URL, holds id: UUID) -> Bool {
        struct Identity: Decodable { let id: UUID }
        guard let data = try? Data(contentsOf: url),
              let identity = try? JSONDecoder().decode(Identity.self, from: data) else { return false }
        return identity.id == id
    }

    /// Instance convenience for existing call sites.
    func navigationPlanFilename(for plan: FlightPlan) -> String {
        Self.navigationPlanFilename(for: plan)
    }

    /// Loads + decodes all navigation plans OFF the main actor (mirrors `loadFlightsOffMain`, PR-24):
    /// the directory enumeration and per-file reads can stall on iCloud, which previously ran
    /// synchronously inside `FlightPlanManager.init()` during launch. (PERF-25)
    func loadNavigationPlansOffMain() async -> [FlightPlan] {
        let directory = navigationPlansDirectory
        let (root, retired) = (activeStoreRoot, retiredDirectory)
        return await Task.detached(priority: .utility) {
            Self.requestICloudDownloads(in: directory)
            return Self.decodeNavigationPlans(
                in: directory, deletions: DeletionFilter.reading(storeRoot: root, retiredRoot: retired, kinds: [.plan]))
        }.value
    }

    /// Pure directory-enumerate + decode, no main-actor state. `deletions` as for the flights.
    nonisolated static func decodeNavigationPlans(in directory: URL, deletions: DeletionFilter? = nil) -> [FlightPlan] {
        var plans: [FlightPlan] = []
        let fileManager = FileManager.default

        // Ensure directory exists
        guard fileManager.fileExists(atPath: directory.path) else {
            return []
        }

        do {
            let files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            let jsonFiles = files.filter { $0.pathExtension == "json" && !Self.indexFileNames.contains($0.lastPathComponent) }

            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601

            for fileURL in jsonFiles {
                do {
                    let data = try Data(contentsOf: fileURL)
                    let plan = try decoder.decode(FlightPlan.self, from: data)
                    if let deletions, deletions.isDead(.plan, id: plan.id, stamp: plan.updatedAt) {
                        deletions.retire(fileURL, kind: .plan)
                        continue
                    }
                    // SEC-C23: same reasoning as flights above, and it matters more here — an
                    // unvalidated plan can be ACTIVATED, drawn on the map, and used for the route
                    // profile and fuel figures.
                    guard let validated = plan.validatedForIngest() else {
                        AppLog.general.debugLine("Skipped plan \(fileURL.lastPathComponent): failed ingest validation")
                        continue
                    }
                    plans.append(validated)
                } catch {
                    AppLog.general.debugLine("Failed to load navigation plan \(fileURL.lastPathComponent): \(error.localizedDescription)")
                }
            }

            // Keep one plan per id (freshest by updatedAt): renaming a plan changes its filename,
            // so the old file can linger beside the new one and would otherwise duplicate the plan
            // on the next load (same class of issue as the flights' PR-19 dedupe).
            var byId: [UUID: FlightPlan] = [:]
            for plan in plans {
                if let existing = byId[plan.id], existing.updatedAt >= plan.updatedAt { continue }
                byId[plan.id] = plan
            }
            plans = Array(byId.values)

            // Sort by creation date (newest first)
            plans.sort { $0.createdAt > $1.createdAt }
            AppLog.general.debugLine("Loaded \(plans.count) navigation plans from iCloud")
        } catch {
            AppLog.general.debugLine("Failed to enumerate navigation plans directory: \(error.localizedDescription)")
        }

        return plans
    }

    /// Encode + write the given plan files and the index on the calling executor (no main-actor
    /// state), so per-waypoint/ATO saves during a flight stay off the main thread. (PERF-25)
    /// Returns the ids of the plans whose files were **confirmed written**. (RES-01)
    ///
    /// This used to return Void and swallow every encode/write error in a bare `try?`, logging
    /// nothing — the only save path in this file that reported neither success nor failure. Callers
    /// had no way to distinguish a completed write from a total failure, and `FlightPlanManager`
    /// marked plans persisted regardless, so a failed write became a permanent silent drop.
    @discardableResult
    nonisolated static func writeNavigationPlanFiles(_ changed: [FlightPlan], index allPlans: [FlightPlan], to directory: URL) -> [UUID] {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var written: [UUID] = []
        // The file each plan was last written under. A plan's filename carries its name, so a
        // renamed plan's old file would stay beside the new one; deleting the plan later removed
        // only the new file, and the old one brought the route back on the next launch.
        // (on-device review #4: routes can be renamed)
        let previousFilenames = navigationPlanIndex(in: directory)
        for plan in changed {
            let filename = navigationPlanFilename(for: plan)
            let url = directory.appendingPathComponent(filename)
            do {
                let data = try encoder.encode(plan)
                try data.write(to: url, options: protectedWriteOptions)
                written.append(plan.id)
                if let previous = previousFilenames[plan.id], previous != filename {
                    try? FileManager.default.removeItem(at: directory.appendingPathComponent(previous))
                }
                // Written before 6.1 under a name without its id, and not in the index (an indexed
                // one went just above): gone, once it is this plan's.
                if previousFilenames[plan.id] == nil {
                    let legacy = directory.appendingPathComponent(legacyNavigationPlanFilename(for: plan))
                    if planFile(at: legacy, holds: plan.id) { try? FileManager.default.removeItem(at: legacy) }
                }
            } catch {
                AppLog.general.debugLine(
                    "Failed to save navigation plan \(navigationPlanFilename(for: plan)): \(error.localizedDescription)")
            }
        }
        // Where each plan's file is: a plan not written now keeps the file it had (one from before
        // 6.1 has no id in its name), so deleting it later still finds it.
        let rewritten = Set(written)
        let index = allPlans.map { plan -> NavigationPlanIndexEntry in
            if rewritten.contains(plan.id) {
                return NavigationPlanIndexEntry(id: plan.id, filename: navigationPlanFilename(for: plan))
            }
            if let previous = previousFilenames[plan.id] {
                return NavigationPlanIndexEntry(id: plan.id, filename: previous)
            }
            let legacy = legacyNavigationPlanFilename(for: plan)
            let onDisk = planFile(at: directory.appendingPathComponent(legacy), holds: plan.id)
            return NavigationPlanIndexEntry(id: plan.id, filename: onDisk ? legacy : navigationPlanFilename(for: plan))
        }
        let indexEncoder = JSONEncoder()
        indexEncoder.outputFormatting = [.prettyPrinted]
        do {
            let data = try indexEncoder.encode(index)
            let url = directory.appendingPathComponent("plans_index.json")
            try data.write(to: url, options: protectedWriteOptions)
        } catch {
            AppLog.general.debugLine("Failed to save navigation plans index: \(error.localizedDescription)")
        }
        return written
    }

    /// Saves only the given changed plans (plus the index) OFF the main actor. (PERF-25)
    /// Returns the ids actually written, so the caller only marks those as persisted. (RES-01)
    @discardableResult
    func saveNavigationPlansOffMain(changed: [FlightPlan], all: [FlightPlan]) async -> [UUID] {
        guard !changed.isEmpty || !all.isEmpty else { return [] }
        let directory = navigationPlansDirectory
        return await Task.detached(priority: .utility) {
            Self.writeNavigationPlanFiles(changed, index: all, to: directory)
        }.value
    }

    /// Delete a navigation plan file
    func deleteNavigationPlan(_ plan: FlightPlan) {
        Self.deleteNavigationPlanFiles(for: plan, in: navigationPlansDirectory)
    }

    /// Removes the plan's file under its current name AND under the name the index last recorded
    /// for it, which differ once the plan has been renamed. (on-device review #4)
    nonisolated static func deleteNavigationPlanFiles(for plan: FlightPlan, in directory: URL) {
        var names: Set<String> = [navigationPlanFilename(for: plan)]
        if let indexed = navigationPlanIndex(in: directory)[plan.id] { names.insert(indexed) }
        // A name from before 6.1 that no index recorded: removed only if it holds this plan.
        let legacy = legacyNavigationPlanFilename(for: plan)
        if !names.contains(legacy), planFile(at: directory.appendingPathComponent(legacy), holds: plan.id) {
            names.insert(legacy)
        }
        for name in names {
            let fileURL = directory.appendingPathComponent(name)
            do {
                if FileManager.default.fileExists(atPath: fileURL.path) {
                    try FileManager.default.removeItem(at: fileURL)
                    AppLog.general.debugLine("Deleted navigation plan: \(name)")
                }
            } catch {
                AppLog.general.debugLine("Failed to delete navigation plan: \(error.localizedDescription)")
            }
        }
    }

    /// The index's filename per plan id; empty when there's no readable index.
    nonisolated static func navigationPlanIndex(in directory: URL) -> [UUID: String] {
        let url = directory.appendingPathComponent("plans_index.json")
        guard let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([NavigationPlanIndexEntry].self, from: data) else { return [:] }
        return Dictionary(entries.map { ($0.id, $0.filename) }, uniquingKeysWith: { first, _ in first })
    }


    // MARK: - Flight Thread Persistence (Individual Files) — v5.0.0

    /// Filename for a thread: YYYYMMDD-HHMM_ROUTE_<id8>.json.
    ///
    /// The 8-character id suffix is the PR-19 fix applied from the start: a thread's route label can
    /// change (the plan gets another waypoint), which changes the filename, and without the suffix the
    /// stale file would linger and duplicate the thread on the next load.
    nonisolated static func flightThreadFilename(for thread: FlightThread) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmm"
        let dateStr = formatter.string(from: thread.createdAt)
        let label = thread.routeLabel.isEmpty ? "Thread" : thread.routeLabel
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "→", with: "-")
            .prefix(24)
        return "\(dateStr)_\(label)_\(thread.id.uuidString.prefix(8)).json"
    }

    /// Encode + write the given threads on the calling executor (no main-actor state), so a task tick
    /// never touches the main thread. Returns the ids **confirmed written** (RES-01), so the manager
    /// only marks those persisted and a failed write self-heals on the next save.
    @discardableResult
    nonisolated static func writeFlightThreadFiles(_ changed: [FlightThread], to directory: URL) -> [UUID] {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var written: [UUID] = []
        // The file name carries the route label, so a thread renamed since its last write (a stop
        // added, a landing elsewhere) would otherwise leave its older files behind: the loader keeps
        // the freshest per id, but a file that fails to decode loses to a stale one. (v5.1)
        let existing = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for thread in changed {
            let url = directory.appendingPathComponent(flightThreadFilename(for: thread))
            do {
                let data = try encoder.encode(thread)
                try data.write(to: url, options: protectedWriteOptions)
                let idSuffix = "_\(thread.id.uuidString.prefix(8)).json"
                for stale in existing where stale.lastPathComponent.hasSuffix(idSuffix)
                    && stale.lastPathComponent != url.lastPathComponent {
                    try? FileManager.default.removeItem(at: stale)
                }
                written.append(thread.id)
            } catch {
                AppLog.general.debugLine(
                    "Failed to save flight thread \(flightThreadFilename(for: thread)): \(error.localizedDescription)")
            }
        }
        return written
    }

    /// Saves only the changed threads, OFF the main actor.
    @discardableResult
    func saveFlightThreadsOffMain(changed: [FlightThread]) async -> [UUID] {
        guard !changed.isEmpty else { return [] }
        let directory = flightThreadsDirectory
        return await Task.detached(priority: .utility) {
            Self.writeFlightThreadFiles(changed, to: directory)
        }.value
    }

    // MARK: - Trips (v5.x)
    //
    // Trips are few and tiny — a handful of shared tasks and a list of ids — so they go in ONE file
    // rather than the file-per-object treatment threads get. They also deliberately do NOT live in
    // the FlightThreads directory: `decodeFlightThreads` enumerates that folder and would try to read
    // a trip as a thread on every launch.

    /// Beside the threads in iCloud, NOT in local Application Support. `FlightThread.tripId` syncs
    /// with the thread; leaving the trip itself device-local meant a second device saw two legs each
    /// claiming a trip that did not exist there — excluded from the standalone list (`tripId == nil`)
    /// AND from the trip list, so both flights were simply invisible, with their trip-scoped
    /// preparation already stripped off them by `formTrip`. (review F9)
    ///
    /// It sits in the iCloud Documents ROOT rather than the FlightThreads folder because
    /// `decodeFlightThreads` enumerates that folder and would try to read a trip as a thread.
    var tripsFileURL: URL {
        if let iCloudDocs = activeICloudDocumentsURL {
            return iCloudDocs.appendingPathComponent(Self.tripsFileName)
        }
        return localAppDirectory.appendingPathComponent(Self.tripsFileName)
    }

    nonisolated static let tripsFileName = "trips.json"

    /// The pre-v5.0.1 location, read once so a trip built before the move is not orphaned.
    ///
    /// Since "Sync to iCloud" covers iCloud Drive, this is also the local store's own trips.json. The
    /// fallback in `loadTripsOffMain` still only reads the pre-5.0.1 file: with the local store
    /// active it is the same file as `tripsFileURL`, and with iCloud Drive active it is read only
    /// when iCloud Drive has no trips.json at all (not even an evicted one). Turning the switch on
    /// always leaves a copy there first (the merge), and a pre-switch local file was set aside when
    /// iCloud Drive held one (`setAsidePreSwitchTrips`). What remains is the device whose trips never
    /// reached iCloud Drive: the pre-5.0.1 upgrade.
    var legacyLocalTripsFileURL: URL {
        localAppDirectory.appendingPathComponent(Self.tripsFileName)
    }

    /// The one encoding of `trips.json`, shared by the save and the switch's merge.
    nonisolated static func encodeTrips(_ trips: [Trip]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(trips)
    }

    /// Nil when the data is not a trips file this build can read.
    nonisolated static func decodeTrips(_ data: Data) -> [Trip]? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode([Trip].self, from: data)
    }

    /// Writes the whole array, without the trips the store's records say were dissolved: a device
    /// that has not reloaded since another one dissolved a trip still holds it, and its next trip save
    /// wrote it back with the rest. A trip edited after its record is alive, and written.
    func saveTripsOffMain(_ trips: [Trip]) async {
        let url = tripsFileURL
        let root = activeStoreRoot
        await Task.detached(priority: .utility) {
            let ledger = DeletionRecords.read(storeRoot: root, kinds: [.trip])
            let live = ledger.isEmpty ? trips : trips.filter { !ledger.isDead(.trip, id: $0.id, stamp: $0.updatedAt) }
            do {
                try Self.encodeTrips(live).write(to: url, options: Self.protectedWriteOptions)
            } catch {
                AppLog.general.debugLine("Failed to save trips: \(error.localizedDescription)")
            }
        }.value
    }

    /// The trips of the store in use, without the dissolved ones (deletion records). Those stay in
    /// the file until the next trip save writes what is live: a load writes nothing.
    func loadTripsOffMain() async -> [Trip] {
        let url = tripsFileURL
        let legacy = legacyLocalTripsFileURL
        let root = activeStoreRoot
        return await Task.detached(priority: .utility) {
            let trips = Self.readTrips(at: url, legacy: legacy)
            let ledger = DeletionRecords.read(storeRoot: root, kinds: [.trip])
            return ledger.isEmpty ? trips : trips.filter { !ledger.isDead(.trip, id: $0.id, stamp: $0.updatedAt) }
        }.value
    }

    private nonisolated static func readTrips(at url: URL, legacy: URL) -> [Trip] {
        // Evicted by iCloud: ask for it back, so a later load finds it. (Its legs are not lost
        // meanwhile: FlightThreadManager rebuilds a trip its legs point at.)
        let evicted = !FileManager.default.fileExists(atPath: url.path)
            && FileManager.default.fileExists(atPath: Self.evictedPlaceholder(of: url).path)
        if evicted { try? FileManager.default.startDownloadingUbiquitousItem(at: url) }
        // Migration: fall back to the old local path once, so trips built before the iCloud
        // move survive the upgrade. The next `saveTrips` writes them to the new location. Never
        // for an evicted file: its trips exist, and the local file (the local store's, since the
        // switch) would stand in for them until a save wrote it over them.
        let data = (try? Data(contentsOf: url)) ?? (evicted ? nil : try? Data(contentsOf: legacy))
        guard let data else { return [] }
        return Self.decodeTrips(data) ?? []
    }

    /// Loads + decodes all threads OFF the main actor (same reasoning as plans and flights: the
    /// directory sits in iCloud and can stall during launch).
    func loadFlightThreadsOffMain() async -> [FlightThread] {
        let directory = flightThreadsDirectory
        let (root, retired) = (activeStoreRoot, retiredDirectory)
        return await Task.detached(priority: .utility) {
            Self.requestICloudDownloads(in: directory)
            return Self.decodeFlightThreads(
                in: directory, deletions: DeletionFilter.reading(storeRoot: root, retiredRoot: retired, kinds: [.thread]))
        }.value
    }

    /// Pure directory-enumerate + decode, no main-actor state. `deletions` as for the flights.
    nonisolated static func decodeFlightThreads(in directory: URL, deletions: DeletionFilter? = nil) -> [FlightThread] {
        var threads: [FlightThread] = []
        let fileManager = FileManager.default

        guard fileManager.fileExists(atPath: directory.path) else { return [] }

        do {
            let files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            let jsonFiles = files.filter { $0.pathExtension == "json" }

            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601

            for fileURL in jsonFiles {
                do {
                    let data = try Data(contentsOf: fileURL)
                    let thread = try decoder.decode(FlightThread.self, from: data)
                    if let deletions, deletions.isDead(.thread, id: thread.id, stamp: thread.updatedAt) {
                        deletions.retire(fileURL, kind: .thread)
                        continue
                    }
                    threads.append(thread)
                } catch {
                    AppLog.general.debugLine(
                        "Failed to load flight thread \(fileURL.lastPathComponent): \(error.localizedDescription)")
                }
            }

            // One thread per id, freshest by updatedAt — belt and braces alongside the id-suffixed
            // filename, since an iCloud merge can still land two files for the same thread.
            var byId: [UUID: FlightThread] = [:]
            for thread in threads {
                if let existing = byId[thread.id], existing.updatedAt >= thread.updatedAt { continue }
                byId[thread.id] = thread
            }
            threads = Array(byId.values).sorted { $0.createdAt > $1.createdAt }
        } catch {
            AppLog.general.debugLine("Failed to enumerate flight threads directory: \(error.localizedDescription)")
        }

        return threads
    }

    /// Delete a thread's file. Matches on the id suffix rather than the whole filename, so a thread
    /// whose route label changed since it was written still gets its old file removed.
    func deleteFlightThread(_ thread: FlightThread) {
        let fileManager = FileManager.default
        let directory = flightThreadsDirectory
        let idSuffix = "_\(thread.id.uuidString.prefix(8)).json"
        do {
            let files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for url in files where url.lastPathComponent.hasSuffix(idSuffix) {
                try fileManager.removeItem(at: url)
                AppLog.general.debugLine("Deleted flight thread: \(url.lastPathComponent)")
            }
        } catch {
            AppLog.general.debugLine("Failed to delete flight thread: \(error.localizedDescription)")
        }
    }

    // MARK: - Aerodrome notes (6.7.0)
    //
    // One small file per aerodrome, so two devices editing notes on different fields never touch the
    // same file, and a deletion is the file going. Named after the aerodrome and ending with the
    // id's first 8 characters, as threads are, for the deletion records' probe.

    nonisolated static func aerodromeNoteFilename(for note: AerodromeNote) -> String {
        let ident = note.ident.isEmpty ? "Aerodrome" : String(note.ident
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: " ", with: "_")
            .prefix(16))
        return "\(ident)_\(note.id.uuidString.prefix(8)).json"
    }

    /// Encodes and writes the notes on the calling executor. Returns the ids confirmed written.
    @discardableResult
    nonisolated static func writeAerodromeNoteFiles(_ notes: [AerodromeNote], to directory: URL) -> [UUID] {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let existing = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var written: [UUID] = []
        for note in notes {
            let url = directory.appendingPathComponent(aerodromeNoteFilename(for: note))
            do {
                try encoder.encode(note).write(to: url, options: protectedWriteOptions)
                // A note whose aerodrome was renamed in the data is written under its new name: the
                // file under the old one goes.
                let idSuffix = "_\(note.id.uuidString.prefix(8)).json"
                for stale in existing where stale.lastPathComponent.hasSuffix(idSuffix)
                    && stale.lastPathComponent != url.lastPathComponent {
                    try? FileManager.default.removeItem(at: stale)
                }
                written.append(note.id)
            } catch {
                AppLog.general.debugLine("Failed to save an aerodrome note: \(error.localizedDescription)")
            }
        }
        return written
    }

    @discardableResult
    func saveAerodromeNotesOffMain(_ notes: [AerodromeNote]) async -> [UUID] {
        guard !notes.isEmpty else { return [] }
        let directory = aerodromeNotesDirectory
        return await Task.detached(priority: .utility) {
            Self.writeAerodromeNoteFiles(notes, to: directory)
        }.value
    }

    /// Loads every note off the main actor; the folder sits in iCloud Drive and can stall.
    func loadAerodromeNotesOffMain() async -> [AerodromeNote] {
        let directory = aerodromeNotesDirectory
        let (root, retired) = (activeStoreRoot, retiredDirectory)
        return await Task.detached(priority: .utility) {
            Self.requestICloudDownloads(in: directory)
            return Self.decodeAerodromeNotes(
                in: directory,
                deletions: DeletionFilter.reading(storeRoot: root, retiredRoot: retired, kinds: [.aerodromeNote]))
        }.value
    }

    /// Pure directory read. One note per id, the newest; a note deleted on another device since is
    /// retired, as threads are.
    nonisolated static func decodeAerodromeNotes(in directory: URL, deletions: DeletionFilter? = nil) -> [AerodromeNote] {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var byId: [UUID: AerodromeNote] = [:]
        for url in files where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let note = try? decoder.decode(AerodromeNote.self, from: data) else {
                AppLog.general.debugLine("Failed to load an aerodrome note: \(url.lastPathComponent)")
                continue
            }
            if let deletions, deletions.isDead(.aerodromeNote, id: note.id, stamp: note.updatedAt) {
                deletions.retire(url, kind: .aerodromeNote)
                continue
            }
            if let known = byId[note.id], known.updatedAt >= note.updatedAt { continue }
            byId[note.id] = note
        }
        return byId.values.sorted { $0.ident < $1.ident }
    }

    /// Removes a note's file, whatever aerodrome name it was written under.
    func deleteAerodromeNoteFile(_ note: AerodromeNote) {
        let directory = aerodromeNotesDirectory
        let idSuffix = "_\(note.id.uuidString.prefix(8)).json"
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for url in files where url.lastPathComponent.hasSuffix(idSuffix) {
            try? FileManager.default.removeItem(at: url)
        }
    }

}

// MARK: - Index Entry Types

/// Entry in the navigation plans index file
struct NavigationPlanIndexEntry: Codable {
    let id: UUID
    let filename: String
}

extension Notification.Name {
    /// Posted by a `DataPersistenceManager` (the object) when "Sync to iCloud" moved its store.
    static let datastoreLocationDidChange = Notification.Name("AeroCheck.datastoreLocationDidChange")
}
