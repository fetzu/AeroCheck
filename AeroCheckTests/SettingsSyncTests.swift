import XCTest
@testable import AeroCheck

/// Settings sync between builds of different generations (6.1).
///
/// Settings sync as one last-writer-wins record. Review F8 stamped each record with its writer's
/// schema so a newer device keeps what an older one can't express. But an older build keeps the stamp
/// it read: a 6.0 device that received a schema-6 record sent "6" back, without the home aerodrome, and
/// a 6.1 device took that record whole. A record now counts as expressing a protected field only if it
/// carries the field's key, the merged record goes back to CloudKit, and a device stamps what it writes
/// with its own schema.
@MainActor
final class SettingsSyncTests: XCTestCase {

    // MARK: - Fixtures

    /// This device: every protected field away from its default.
    private func local() -> AppSettings {
        var settings = AppSettings()
        settings.pilotName = "J. Bono"
        settings.isStudentPilot = true
        settings.instructorName = "M. Durand"
        settings.sunlightBoost = true
        settings.aircraftRates = ["HB-PFA": AircraftRateProfile(hourlyRate: 280)]
        settings.weightBalanceProfiles = ["HB-PFA": WeightBalanceProfile(emptyWeightKg: 620, maxTakeoffWeightKg: 1000)]
        settings.massBalance = MassBalanceSettings(
            setups: ["HB-PFA": MassBalanceSetup(confirmedRevision: 1, confirmedAt: Date(timeIntervalSince1970: 1_763_000_000))],
            pilotMassKg: 82)
        settings.enableCostTracking = false
        settings.learningMode = false
        settings.stepByStepHighlighting = false
        settings.fullTanksLitres = ["F-HVXA": 100]
        settings.homeAerodromeIdent = "LSZQ"
        settings.showAirspaceLimits = false
        settings.showNotamAreasOnMap = true
        settings.cruiseSpeedKIAS = ["F-HVXA": 97]
        settings.showVFRCircuitsOnMap = true
        settings.showVFRRoutesOnMap = true
        settings.showNonPoweredCircuitsOnMap = true
        return settings
    }

    /// `settings` as a device that doesn't know `dropping` writes it back: the same record without
    /// those keys, and the stamp it read (`stamp`), then decoded as sync decodes it.
    private func record(_ settings: AppSettings, dropping: [String] = [], stamp: Int? = nil,
                        extra: [String: Any] = [:]) throws -> AppSettings {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        dropping.forEach { object.removeValue(forKey: $0) }
        if let stamp { object["schemaVersion"] = stamp }
        extra.forEach { object[$0.key] = $0.value }
        return try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: object))
            .clampedForIngest()
    }

    // MARK: - An older record

    /// The case that erased the home aerodrome: a 6.0 device relays a schema-6 record with the "6" it
    /// read, but without the key it doesn't know. What it does know still wins.
    func testAnOlderBuildRelayingANewerRecordKeepsTheNewerFields() throws {
        var remote = local()
        remote.alwaysUseUTC = true
        let relayed = try record(remote, dropping: ["homeAerodromeIdent"], stamp: 6)

        let merged = local().preservingFieldsUnknownTo(relayed)

        XCTAssertEqual(merged.homeAerodromeIdent, "LSZQ", "kept: the record couldn't carry it")
        XCTAssertTrue(merged.alwaysUseUTC, "what the older build knows still wins")
        XCTAssertEqual(merged.schemaVersion, AppSettings.currentSchemaVersion)
    }

    /// Generic: whichever protected field a record lacks, this device's value stays, whatever stamp
    /// the record claims. Each field starts away from its default, so the test sees the difference.
    func testEveryProtectedFieldIsKeptWhenTheRecordLacksIt() throws {
        let mine = local()
        for field in AppSettings.protectedFields {
            XCTAssertTrue(field.differs(mine, AppSettings()), "\(field.key): set it away from its default here")
            let relayed = try record(AppSettings(), dropping: [field.key], stamp: AppSettings.currentSchemaVersion)
            let merged = mine.preservingFieldsUnknownTo(relayed)
            XCTAssertFalse(field.differs(merged, mine), "\(field.key) was taken from a record that lacked it")
        }
    }

    /// The rule rests on every protected key being written whatever its value: a missing key has to
    /// mean "couldn't express it", never "empty". A new field that leaves out `nil` fails here.
    func testEveryProtectedKeyIsWrittenEvenWhenEmpty() throws {
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(AppSettings())) as? [String: Any])
        for field in AppSettings.protectedFields {
            XCTAssertNotNil(written[field.key], "\(field.key) is left out when empty")
        }
    }

    /// Schema 8 (6.2): a 6.1 device relays a record without the aerodrome procedures' switches; the ones
    /// this pilot turned on stay on. And a settings file from before 6.2 reads them as off.
    func testTheAerodromeProceduresSwitchesSurviveAnOlderRecord() throws {
        XCTAssertGreaterThanOrEqual(AppSettings.currentSchemaVersion, 8)
        let keys = ["showVFRCircuitsOnMap", "showVFRRoutesOnMap", "showNonPoweredCircuitsOnMap"]
        XCTAssertTrue(keys.allSatisfy { key in AppSettings.protectedFields.contains { $0.key == key } })

        var remote = local()
        remote.alwaysUseUTC = true
        let relayed = try record(remote, dropping: keys, stamp: 7)
        XCTAssertFalse(relayed.showVFRCircuitsOnMap, "an older record reads them as off")
        let merged = local().preservingFieldsUnknownTo(relayed)
        XCTAssertTrue(merged.showVFRCircuitsOnMap)
        XCTAssertTrue(merged.showVFRRoutesOnMap)
        XCTAssertTrue(merged.showNonPoweredCircuitsOnMap)
        XCTAssertTrue(merged.alwaysUseUTC)

        // A wrong type doesn't throw the whole settings away.
        let odd = try record(local(), extra: ["showVFRRoutesOnMap": "yes"])
        XCTAssertFalse(odd.showVFRRoutesOnMap)
        XCTAssertEqual(odd.homeAerodromeIdent, "LSZQ")
    }

    /// A writer stamped with an older schema is still caught by its stamp (F8), keys or not.
    func testAnOlderStampStillProtects() throws {
        let older = try record(AppSettings(), stamp: 5)
        XCTAssertEqual(local().preservingFieldsUnknownTo(older).homeAerodromeIdent, "LSZQ")
    }

    // MARK: - The merged result, and the re-push

    /// The merged record is the newer one again: our stamp, and every key, with our values.
    func testTheMergedRecordIsANewerRecord() throws {
        let relayed = try record(local(), dropping: ["homeAerodromeIdent", "fullTanksLitres"], stamp: 6)
        let merged = local().preservingFieldsUnknownTo(relayed)

        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(merged)) as? [String: Any])
        XCTAssertEqual(written["schemaVersion"] as? Int, AppSettings.currentSchemaVersion)
        XCTAssertEqual(written["homeAerodromeIdent"] as? String, "LSZQ")
        XCTAssertEqual(written["fullTanksLitres"] as? [String: Double], ["F-HVXA": 100])
        XCTAssertTrue(merged.restoresFields(missingFrom: relayed))

        // And another 6.1 device, one that had none of it, takes it all from there.
        let elsewhere = AppSettings().preservingFieldsUnknownTo(try record(merged))
        XCTAssertEqual(elsewhere.homeAerodromeIdent, "LSZQ")
        XCTAssertEqual(elsewhere.fullTanksLitres, ["F-HVXA": 100])
    }

    /// Through AppState: a relayed record arrives, and the merged record is queued back to CloudKit.
    func testAMergedRecordGoesBackToCloudKit() async throws {
        let defaults = makeTestDefaults()
        defaults.set(true, forKey: DataPersistenceManager.syncPreferenceKey)
        let manager = SyncManager(defaults: defaults, backend: StubSyncBackend())
        await manager.engineStartTask?.value
        let appState = makeTestAppState(syncManager: manager)
        appState.settings.homeAerodromeIdent = "LSZQ"
        XCTAssertNil(manager.getPendingSettings())

        var remote = AppSettings()
        remote.alwaysUseUTC = true
        await manager.onSettingsUpdated?(try record(remote, dropping: ["homeAerodromeIdent"], stamp: 6))

        XCTAssertEqual(appState.settings.homeAerodromeIdent, "LSZQ")
        XCTAssertTrue(appState.settings.alwaysUseUTC)
        let resent = try XCTUnwrap(manager.getPendingSettings(), "the merged record goes back")
        XCTAssertEqual(resent.homeAerodromeIdent, "LSZQ")
        XCTAssertEqual(resent.schemaVersion, AppSettings.currentSchemaVersion)
        XCTAssertTrue(manager.settingsOwed)
    }

    /// A record that carried everything goes nowhere: nothing to put back, and no echo between two
    /// current devices.
    func testACompleteRecordIsNotSentBack() async throws {
        let defaults = makeTestDefaults()
        defaults.set(true, forKey: DataPersistenceManager.syncPreferenceKey)
        let manager = SyncManager(defaults: defaults, backend: StubSyncBackend())
        await manager.engineStartTask?.value
        let appState = makeTestAppState(syncManager: manager)
        appState.settings.homeAerodromeIdent = "LSZQ"

        var remote = local()
        remote.homeAerodromeIdent = "LSGN"
        await manager.onSettingsUpdated?(try record(remote))

        XCTAssertEqual(appState.settings.homeAerodromeIdent, "LSGN", "taken at its word")
        XCTAssertNil(manager.getPendingSettings())
        XCTAssertFalse(manager.settingsOwed)
    }

    /// The countries a device downloads are its own: another device's list made a fresh install fetch every country
    /// that device had (the author's device check, 31 Oct 2026). (6.8.0)
    func testTheCountriesDownloadedStayThisDevicesOwn() async throws {
        let defaults = makeTestDefaults()
        defaults.set(true, forKey: DataPersistenceManager.syncPreferenceKey)
        let manager = SyncManager(defaults: defaults, backend: StubSyncBackend())
        await manager.engineStartTask?.value
        let appState = makeTestAppState(syncManager: manager)
        appState.settings.openAIPOfflineCountries = ["CH"]

        var remote = local()
        remote.openAIPOfflineCountries = ["BE", "CH", "DE", "FR", "GB", "US"]
        remote.homeAerodromeIdent = "LSGN"
        await manager.onSettingsUpdated?(try record(remote))

        XCTAssertEqual(appState.settings.openAIPOfflineCountries, ["CH"])
        XCTAssertEqual(appState.settings.homeAerodromeIdent, "LSGN", "the rest is taken as usual")
    }

    /// Companion mode is each device's own: "Go Standalone" on the phone turned it off on the iPad too.
    /// (6.12.0)
    func testCompanionModeStaysThisDevicesOwn() async throws {
        let defaults = makeTestDefaults()
        defaults.set(true, forKey: DataPersistenceManager.syncPreferenceKey)
        let manager = SyncManager(defaults: defaults, backend: StubSyncBackend())
        await manager.engineStartTask?.value
        let appState = makeTestAppState(syncManager: manager)
        for mine in [true, false] {
            appState.settings.enableCompanionMode = mine
            var remote = local()
            remote.enableCompanionMode = !mine
            remote.homeAerodromeIdent = mine ? "LSGN" : "LSGC"
            await manager.onSettingsUpdated?(try record(remote))
            XCTAssertEqual(appState.settings.enableCompanionMode, mine)
            XCTAssertEqual(appState.settings.homeAerodromeIdent, mine ? "LSGN" : "LSGC", "the rest is taken as usual")
        }
    }

    /// The other way in: settings.json in iCloud Drive is one file for every device on the Apple Account, and
    /// the phone's last save is in it at the iPad's next launch. (6.12.0)
    func testCompanionModeStaysThisDevicesOwnInTheSharedFile() {
        var here = local()
        here.enableCompanionMode = true
        var file = local()
        file.enableCompanionMode = false
        file.homeAerodromeIdent = "LSGN"
        let taken = AppSettings.takingFile(file, lastSavedHere: here)
        XCTAssertTrue(taken.enableCompanionMode)
        XCTAssertEqual(taken.homeAerodromeIdent, "LSGN")

        // An update from a build that kept no copy: the file is all there is, and Companion mode stays as it was.
        file.enableCompanionMode = true
        XCTAssertTrue(AppSettings.takingFile(file, lastSavedHere: nil).enableCompanionMode)
    }

    // MARK: - A newer record

    /// A record from a newer schema, carrying every key we know, is still taken at its word, a cleared
    /// home aerodrome included; it only gets our stamp, so what we write next says what we can express.
    func testANewerRecordIsStillTakenAtItsWord() throws {
        var remote = local()
        remote.pilotName = "Julien Bono"
        remote.homeAerodromeIdent = nil
        let newer = try record(remote, stamp: AppSettings.currentSchemaVersion + 1, extra: ["someFutureField": 42])

        let merged = local().preservingFieldsUnknownTo(newer)

        XCTAssertNil(merged.homeAerodromeIdent, "cleared on purpose, and taken")
        XCTAssertEqual(merged.pilotName, "Julien Bono")
        XCTAssertEqual(merged.schemaVersion, AppSettings.currentSchemaVersion, "our own stamp")
        XCTAssertFalse(merged.restoresFields(missingFrom: newer))
    }

    /// A settings file a newer build left on this device (a downgrade) takes this build's stamp too.
    func testANewerLocalFileTakesThisBuildsStamp() {
        var file = local()
        file.schemaVersion = AppSettings.currentSchemaVersion + 1
        let migrated = file.migratedLocally()
        XCTAssertEqual(migrated.schemaVersion, AppSettings.currentSchemaVersion)
        XCTAssertFalse(migrated.learningMode, "nothing else touched")
    }
    // MARK: - The settings file in iCloud Drive (review ST11-13)

    /// The pilot's whole mass and balance side, every part away from its default. Invented figures.
    private func massBalanceSide() throws -> MassBalanceSettings {
        let own = try JSONDecoder().decode(AircraftMassBalance.self, from: Data("""
        { "schema": 1, "aircraftId": "test-own", "registration": "T-OWN1", "revision": 0, "updated": "2026-11-01",
          "units": { "mass": "kg", "arm": "m", "fuel": "l" },
          "limits": { "maxTakeoff": 600 },
          "categories": [ { "id": "normal", "maxTakeoff": 600, "envelope": [[2.70, 400], [2.70, 600], [2.85, 600], [2.85, 400]] } ],
          "stations": [ { "id": "row1", "kind": "seats", "arm": 3.10, "layout": "side-by-side",
                          "seats": [ { "id": "pilot", "role": "pilot" } ] },
                        { "id": "fuel", "kind": "fuel", "arm": 2.50, "usable": 90, "density": 0.72 } ],
          "empty": { "mass": 330, "moment": 867.9, "date": "2025-03-10" },
          "sources": [] }
        """.utf8))
        let day = Date(timeIntervalSince1970: 1_763_000_000)
        return MassBalanceSettings(setups: [
            "T-EST1": MassBalanceSetup(confirmedRevision: 2, confirmedAt: day,
                                       ownEmpty: .init(mass: 335, moment: 880.1, date: "2026-10-02", entry: "weighed"),
                                       lastLoad: MassBalanceLoad(seats: ["pilot": .person(kg: 77)], fuelLitres: 60,
                                                                 isTodays: true),
                                       lastLoadDay: day),
            "T-OWN1": MassBalanceSetup(declinedRevision: 1, ownData: own, ownConfirmedAt: day),
        ], pilotMassKg: 77)
    }

    /// A 6.10 device rewrites the shared settings.json at its launch and for every settings record it
    /// receives: without the mass and balance key, stamped 10. The next launch here took that file
    /// whole, and the confirmations, the own figures, the newer empty mass and the last loads were gone
    /// on every 6.11 device. They come from this device's own copy now; what 6.10 can express still
    /// wins, and the shared file gets the side back.
    func testASettingsFileAnOlderBuildRewroteKeepsTheMassAndBalanceSide() throws {
        let root = makeTestDirectory()
        let cloud = root.appendingPathComponent("iCloud", isDirectory: true)
        let local = root.appendingPathComponent("local", isDirectory: true)
        let defaults = makeTestDefaults()
        let side = try massBalanceSide()

        let before = makeTestAppState(
            datastore: DataPersistenceManager(rootDirectory: local, iCloudDocumentsDirectory: cloud, preferences: defaults),
            defaults: defaults)
        before.settings.massBalance = side
        before.settings.pilotName = "A. Pilot"
        before.saveSettings()

        // The 6.10 device's file: everything it knows, a change of its own, no mass and balance.
        let file = cloud.appendingPathComponent("settings.json")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertNotNil(object["massBalance"], "the fixture's file carries the side")
        object.removeValue(forKey: "massBalance")
        object["schemaVersion"] = 10
        object["pilotName"] = "B. Pilot"
        try JSONSerialization.data(withJSONObject: object).write(to: file)

        let after = makeTestAppState(
            datastore: DataPersistenceManager(rootDirectory: local, iCloudDocumentsDirectory: cloud, preferences: defaults),
            defaults: defaults)
        XCTAssertEqual(after.settings.massBalance, side, "confirmations, own figures, newer empty mass, last loads")
        XCTAssertEqual(after.settings.pilotName, "B. Pilot", "a field the older build can express is taken at its word")

        let shared = try JSONDecoder().decode(AppSettings.self, from: Data(contentsOf: file))
        XCTAssertEqual(shared.massBalance, side, "the shared file is written back with the side")
        XCTAssertEqual(shared.schemaVersion, AppSettings.currentSchemaVersion)
    }

    /// A file a 6.11 device wrote is taken at its word, a cleared side included: the copy only fills in
    /// what the writer could not express.
    func testASettingsFileThatCarriesTheSideIsTakenAtItsWord() throws {
        let root = makeTestDirectory()
        let cloud = root.appendingPathComponent("iCloud", isDirectory: true)
        let local = root.appendingPathComponent("local", isDirectory: true)
        let defaults = makeTestDefaults()

        let before = makeTestAppState(
            datastore: DataPersistenceManager(rootDirectory: local, iCloudDocumentsDirectory: cloud, preferences: defaults),
            defaults: defaults)
        before.settings.massBalance = try massBalanceSide()
        before.saveSettings()

        // Another 6.11 device cleared it and wrote the file.
        var other = before.settings
        other.massBalance = MassBalanceSettings()
        try JSONEncoder().encode(other).write(to: cloud.appendingPathComponent("settings.json"))

        let after = makeTestAppState(
            datastore: DataPersistenceManager(rootDirectory: local, iCloudDocumentsDirectory: cloud, preferences: defaults),
            defaults: defaults)
        XCTAssertEqual(after.settings.massBalance, MassBalanceSettings())
    }
    // MARK: - A settings file this build can't read (review ST11-16)

    /// One value this build doesn't know (a theme, a language or an aircraft a newer build added) costs
    /// that one field its default. It used to throw the whole file away, and the defaults then went
    /// over it on every device.
    func testAValueThisBuildDoesNotKnowCostsOnlyThatField() throws {
        var known = AppSettings()
        known.pilotName = "A. Pilot"
        known.learningMode = false
        known.homeAerodromeCode = "LSZQ"
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(known)) as? [String: Any])
        object["themePreference"] = "aurora"
        object["checklistLanguage"] = "rm"
        object["selectedAircraft"] = "Some Future Aircraft"
        object["gpsPriority"] = 7
        let read = try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(read.pilotName, "A. Pilot")
        XCTAssertFalse(read.learningMode)
        XCTAssertEqual(read.homeAerodromeCode, "LSZQ")
        XCTAssertEqual(read.checklistLanguage, .auto, "the unknown language falls back to its default")
        XCTAssertEqual(read.gpsPriority, .precision)
    }

    /// A settings file that is there but doesn't read is never written over by the defaults: not by
    /// the onboarding flag once the logbook loads, and it is kept aside as it was.
    func testAnUnreadableSettingsFileIsNeverReplacedByTheDefaults() async throws {
        let root = makeTestDirectory()
        let local = root.appendingPathComponent("local", isDirectory: true)
        let defaults = makeTestDefaults()
        let datastore = DataPersistenceManager(rootDirectory: local, preferences: defaults)
        var flight = Flight(airplane: "wt9-dynamic")
        flight.startTime = Date(timeIntervalSince1970: 1_763_000_000)
        flight.stopTime = flight.startTime?.addingTimeInterval(3_600)
        XCTAssertTrue(datastore.saveFlight(flight))
        let file = datastore.settingsFileLocation
        let damaged = Data(#"{"pilotName": "A. Pilot", "learningMode": fals"#.utf8)
        try damaged.write(to: file)

        let appState = makeTestAppState(datastore: datastore, defaults: defaults)
        XCTAssertFalse(appState.settingsFileRead)
        for _ in 0..<500 where appState.isLoadingFlights { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(appState.isLoadingFlights)
        XCTAssertFalse(appState.flights.isEmpty, "the logbook loaded")

        XCTAssertEqual(try Data(contentsOf: file), damaged, "the file is as it was: the defaults never went over it")
        XCTAssertEqual(try Data(contentsOf: DataPersistenceManager.unreadableCopyURL(for: file)), damaged,
                       "and a copy is kept beside it")
    }

    /// In iCloud Drive, this device's own last copy stands in for a shared file that doesn't read.
    func testThisDevicesOwnCopyStandsInForASharedFileThatDoesNotRead() throws {
        let root = makeTestDirectory()
        let cloud = root.appendingPathComponent("iCloud", isDirectory: true)
        let local = root.appendingPathComponent("local", isDirectory: true)
        let defaults = makeTestDefaults()
        let before = makeTestAppState(
            datastore: DataPersistenceManager(rootDirectory: local, iCloudDocumentsDirectory: cloud, preferences: defaults),
            defaults: defaults)
        before.settings.pilotName = "A. Pilot"
        before.settings.homeAerodromeCode = "LSZQ"
        before.saveSettings()
        let file = cloud.appendingPathComponent("settings.json")
        try Data("not json".utf8).write(to: file)

        let after = makeTestAppState(
            datastore: DataPersistenceManager(rootDirectory: local, iCloudDocumentsDirectory: cloud, preferences: defaults),
            defaults: defaults)
        XCTAssertEqual(after.settings.pilotName, "A. Pilot")
        XCTAssertEqual(after.settings.homeAerodromeCode, "LSZQ")
        XCTAssertEqual(try Data(contentsOf: file), Data("not json".utf8), "nothing written over the shared file")
    }
}
