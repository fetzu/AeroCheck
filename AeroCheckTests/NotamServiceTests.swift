import CoreLocation
import XCTest
@testable import AeroCheck

/// The files on the device: what's fetched and when, what stays for the flight, and what goes.
@MainActor
final class NotamServiceTests: XCTestCase {
    private let start = NotamTime.date("2026-11-06T07:15:00Z")!
    private var moment = NotamTime.date("2026-11-06T07:15:00Z")!
    private var requests: [String] = []
    /// The ETag each last request sent.
    private var conditional: [String: String?] = [:]
    private var failing = false
    /// The server, by file name.
    private var server: [String: Any] = [:]

    private func notam(_ id: String, at location: String = "LSZQ") -> [String: Any] {
        ["id": id, "number": "A\(id)/26", "location": location, "text": "TEXT \(id)"]
    }

    private func publish(updated: String = "2026-11-06T07:10:00Z", ch: [[String: Any]] = [], noList: [String] = ["AT"], note: Any = NSNull()) {
        server["index.json"] = ["v": 1, "generatedUtc": updated, "noList": noList,
                                "countries": ["CH": ["file": "ch.json", "count": ch.count, "updatedUtc": updated, "note": note],
                                              "FR": ["file": "fr.json", "updatedUtc": updated]]] as [String: Any]
        server["ch.json"] = ["v": 1, "country": "CH", "updatedUtc": updated, "notams": ch] as [String: Any]
        server["fr.json"] = ["v": 1, "country": "FR", "updatedUtc": updated, "notams": [notam("90", at: "LFGA")]] as [String: Any]
    }

    /// Answers as the server does: a file by its ETag, a 304 when the app's still stands; a file's ETag is its content's.
    private func service(folder: URL? = nil) -> NotamService {
        NotamService(folder: folder ?? makeTestDirectory(), fetch: { [unowned self] url, etag in
            let name = url.lastPathComponent
            requests.append(name)
            conditional[name] = etag
            if failing { throw URLError(.notConnectedToInternet) }
            guard let body = server[name] else { throw URLError(.fileDoesNotExist) }
            let data = try JSONSerialization.data(withJSONObject: body, options: .sortedKeys)
            if name == "index.json" { return .init(body: data) }
            let tag = "\"\(fileTag(name))\""
            return etag == tag ? .init(body: nil, etag: tag) : .init(body: data, etag: tag)
        }, now: { [unowned self] in moment })
    }

    /// Stands for the file's content: what `publish` changes.
    private func fileTag(_ name: String) -> Int {
        ((server[name] as? [String: Any])?["notams"] as? [[String: Any]])?.map { $0["id"] as? String ?? "" }.joined().hashValue ?? 0
    }

    /// A file name in the index is one plain name, or its country is left out: the name became a path on
    /// the device, and "../settings.json" wrote the downloaded body over the pilot's settings, one folder
    /// up from the NOTAMs. (review SEC11-07)
    func testAFileNameThatLeavesTheNotamFolderIsRefused() async throws {
        publish(ch: [notam("1")])
        var index = server["index.json"] as! [String: Any]
        var countries = index["countries"] as! [String: Any]
        countries["CH"] = ["file": "../settings.json", "updatedUtc": "2026-11-06T07:10:00Z"]
        index["countries"] = countries
        server["index.json"] = index
        server["settings.json"] = ["v": 1, "country": "CH", "updatedUtc": "2026-11-06T07:10:00Z", "notams": [notam("1")]]

        let root = makeTestDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let settings = root.appendingPathComponent("settings.json")
        let pilots = Data(#"{"pilotName":"A. Pilot"}"#.utf8)
        try pilots.write(to: settings)

        let s = service(folder: root.appendingPathComponent("notams", isDirectory: true))
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)

        XCTAssertEqual(try Data(contentsOf: settings), pilots, "the pilot's settings are as they were")
        XCTAssertFalse(s.hasList("CH"), "the country is left out of the index")
    }

    /// A country the index lists whose file didn't come down is "not downloaded yet", never "No list here", and the
    /// block keeps its refresh. It read as a country with no NOTAM list. (review ST11-31)
    func testAListedCountryWhoseFileDidNotComeDownIsMissingNotWithoutAList() async {
        publish(ch: [notam("1")])
        server["ch.json"] = nil
        let s = service()
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        XCTAssertNotNil(s.index)
        XCTAssertFalse(s.hasList("CH"))
        XCTAssertTrue(s.isListedButMissing("CH"))
        XCTAssertFalse(s.isListedButMissing("AT"), "the server has no list for Austria")
    }

    func testAFileNameIsOnePlainNameAsTheServerWritesThem() {
        for good in ["ch.json", "gb.json", "x-1.json"] { XCTAssertTrue(NotamIndex.Country.isFileName(good), good) }
        for bad in ["../settings.json", "a/b.json", ".json", "ch.txt", "ch", "../../x.json", "%2e%2e.json",
                    String(repeating: "a", count: 60) + ".json", "ch .json", "é.json"] {
            XCTAssertFalse(NotamIndex.Country.isFileName(bad), bad)
        }
    }

    func testItFetchesTheIndexAndOnlyTheRoutesCountries() async {
        publish(ch: [notam("1")])
        let s = service()
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        XCTAssertEqual(requests, ["index.json", "ch.json"])
        XCTAssertTrue(s.hasList("CH"))
        XCTAssertFalse(s.hasList("FR"), "listed, but no flight asked for it")
        XCTAssertFalse(s.hasList("AT"))
        XCTAssertEqual(s.notams(at: "LSZQ").map(\.id), ["1"])
    }

    /// The United Kingdom's file comes from another job on the server (6.11.0): its index entry carries a `source`
    /// this build doesn't read, and the Isle of Man reads the same file. A flight over both fetches it once, and
    /// a UK NOTAM's id and a SNOWTAM's number, which look like no other country's, are taken as they come.
    func testTheUnitedKingdomAndTheIsleOfManReadOneFile() async {
        publish()
        var index = server["index.json"] as! [String: Any]
        var countries = index["countries"] as! [String: Any]
        let entry: [String: Any] = ["file": "gb.json", "count": 2, "updatedUtc": "2026-11-13T07:00:37Z", "note": NSNull(),
                                    "bytes": 1200, "source": "nats"]
        countries["GB"] = entry
        countries["IM"] = entry
        index["countries"] = countries
        server["index.json"] = index
        server["gb.json"] = ["v": 1, "country": "GB", "updatedUtc": "2026-11-13T07:00:37Z", "notams": [
            ["id": "EGGN-L0012-26", "number": "L0012/26", "location": "EGNS", "text": "INVENTED CRANE"],
            ["id": "SNOWTAM-1", "number": "SWEG11130500", "location": "EGZX", "text": "SNOWTAM\nEGZX\n11130500 08 6/6/6"]
        ]] as [String: Any]

        let s = service()
        await s.refreshIfNeeded(countries: ["GB", "IM"], onGround: true)
        XCTAssertEqual(requests, ["index.json", "gb.json"], "one file for both")
        XCTAssertTrue(s.hasList("GB"))
        XCTAssertTrue(s.hasList("IM"))
        XCTAssertEqual(s.notams(in: ["GB", "IM"]).map(\.id).sorted(), ["EGGN-L0012-26", "SNOWTAM-1"], "and each NOTAM once")
        XCTAssertEqual(s.notams(at: "EGNS").map(\.number), ["L0012/26"])
    }

    /// The list's foot names where its copy comes from: the FAA's service for most countries, NATS's bulletin for the
    /// United Kingdom and the Isle of Man (the index's `source`), both on a flight across. A NOTAM opened on its own names
    /// its own file's source, not every file on the device. Before this, every foot named the FAA. (6.11.0)
    func testTheListsFootNamesWhereItsCopyComesFrom() async {
        publish(ch: [notam("1")])
        var index = server["index.json"] as! [String: Any]
        var countries = index["countries"] as! [String: Any]
        let entry: [String: Any] = ["file": "gb.json", "count": 1, "updatedUtc": "2026-11-06T07:00:00Z", "source": "nats"]
        countries["GB"] = entry
        countries["IM"] = entry
        index["countries"] = countries
        server["index.json"] = index
        server["gb.json"] = ["v": 1, "country": "GB", "updatedUtc": "2026-11-06T07:00:00Z",
                             "notams": [notam("EGGN-L0012-26", at: "EGNS")]] as [String: Any]

        let s = service()
        await s.refreshIfNeeded(countries: ["CH", "GB", "IM"], onGround: true)
        XCTAssertEqual(s.index?.countries["GB"]?.provider, .nats)
        XCTAssertEqual(s.index?.countries["CH"]?.provider, .faa, "no source: the FAA's, as before 6.11.0")

        XCTAssertEqual(s.copyState(countries: ["GB", "IM"]).providers, [.nats])
        XCTAssertEqual(s.copyState(countries: ["CH"]).providers, [.faa])
        XCTAssertEqual(s.copyState(countries: ["CH", "GB"]).providers, [.faa, .nats])
        XCTAssertEqual(s.copyState(notams: s.notams(at: "EGNS")).providers, [.nats], "the reader: that NOTAM's own file")
        XCTAssertEqual(s.copyState(notams: s.notams(at: "LSZQ")).providers, [.faa])

        let nats = L10n.Notams.copyFooter("07:00 UTC", providers: [.nats])
        let faa = L10n.Notams.copyFooter("07:00 UTC", providers: [.faa])
        let both = L10n.Notams.copyFooter("07:00 UTC", providers: [.faa, .nats])
        XCTAssertTrue(nats.contains("NATS") && !nats.contains("FAA"), nats)
        XCTAssertTrue(faa.contains("FAA") && !faa.contains("NATS"), faa)
        XCTAssertTrue(both.contains("FAA") && both.contains("NATS"), both)
        XCTAssertTrue([nats, faa, both].allSatisfy { $0.contains("07:00 UTC") })
    }

    func testNothingFetchesInFlightThoughTheCopyStays() async {
        let folder = makeTestDirectory()
        publish(ch: [notam("1")])
        let first = service(folder: folder)
        await first.refreshIfNeeded(countries: ["CH"], onGround: true)
        requests = []
        // A relaunch in the air: the copy comes back from the disk, and no signal is asked for.
        let relaunched = service(folder: folder)
        await relaunched.refreshIfNeeded(countries: ["CH"], onGround: false)
        XCTAssertEqual(requests, [])
        XCTAssertEqual(relaunched.notams(at: "LSZQ").map(\.id), ["1"])
    }

    func testAPageOpenedAgainSoonFetchesNothing() async {
        publish(ch: [notam("1")])
        let s = service()
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        requests = []
        moment = start.addingTimeInterval(NotamService.minInterval - 1)
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        XCTAssertEqual(requests, [])
        moment = start.addingTimeInterval(NotamService.minInterval + 1)
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        XCTAssertEqual(requests, ["index.json", "ch.json"], "the index and a conditional fetch")
        XCTAssertNotNil(conditional["ch.json"] ?? nil, "with the ETag it was given")
    }

    func testANewCountryDoesntWaitForTheInterval() async {
        publish(ch: [notam("1")])
        let s = service()
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        requests = []
        await s.refreshIfNeeded(countries: ["FR"], onGround: true)
        XCTAssertEqual(requests, ["index.json", "ch.json", "fr.json"], "the one on the device only asked whether it changed")
        XCTAssertNotNil(conditional["ch.json"] ?? nil)
        XCTAssertNil(conditional["fr.json"] ?? nil, "nothing to compare yet")
        XCTAssertTrue(s.hasList("CH"), "the first stays")
    }

    func testTheRefreshButtonHasItsOwnLimit() async {
        publish(ch: [notam("1")])
        let s = service()
        await s.refreshIfNeeded(countries: ["CH"], force: true, onGround: true)
        requests = []
        moment = start.addingTimeInterval(5)
        await s.refreshIfNeeded(countries: ["CH"], force: true, onGround: true)
        XCTAssertEqual(requests, [])
        moment = start.addingTimeInterval(NotamService.minForcedInterval + 1)
        await s.refreshIfNeeded(countries: ["CH"], force: true, onGround: true)
        XCTAssertEqual(requests, ["index.json", "ch.json"])
    }

    func testAFailedRefreshKeepsTheCopyAndSaysSo() async {
        publish(ch: [notam("1")])
        let s = service()
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        failing = true
        moment = start.addingTimeInterval(3 * 3600)
        await s.refreshIfNeeded(countries: ["CH"], force: true, onGround: true)
        XCTAssertEqual(s.notams(at: "LSZQ").map(\.id), ["1"])
        let copy = s.copyState(countries: ["CH"])
        XCTAssertTrue(copy.couldNotRefresh)
        XCTAssertTrue(copy.isOld(now: moment))
        failing = false
        moment = start.addingTimeInterval(3 * 3600 + 60)
        await s.refreshIfNeeded(countries: ["CH"], force: true, onGround: true)
        XCTAssertFalse(s.copyState(countries: ["CH"]).couldNotRefresh)
    }

    func testTheFirstCopyIsTheBaselineAndWhatComesLaterIsNew() async {
        publish(ch: [notam("1")])
        let s = service()
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        let tick = start.addingTimeInterval(60)
        XCTAssertLessThan(s.firstSeen["1"] ?? .distantFuture, tick)
        publish(updated: "2026-11-06T10:00:00Z", ch: [notam("1"), notam("2")])
        moment = start.addingTimeInterval(4 * 3600)
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        XCTAssertEqual(s.firstSeen["2"], moment)
        XCTAssertLessThan(s.firstSeen["1"] ?? .distantFuture, tick, "still the baseline")
    }

    func testACountryThatLosesItsListLosesItsFile() async {
        publish(ch: [notam("1")])
        let s = service()
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        publish(ch: [notam("1")], noList: ["AT", "CH"])
        moment = start.addingTimeInterval(NotamService.minInterval + 1)
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        XCTAssertFalse(s.hasList("CH"))
        XCTAssertTrue(s.notams(at: "LSZQ").isEmpty, "no row for it on a card")
    }

    func testACountryOnlyLookedAtOnTheMapLeavesAfterADay() async {
        publish(ch: [notam("1")])
        let s = service()
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        await s.refreshIfNeeded(countries: ["FR"], onGround: true, lookedAt: true)
        XCTAssertTrue(s.hasList("FR"), "the map's country comes down")
        moment = start.addingTimeInterval(NotamService.lookedAtKeptFor + 60)
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        XCTAssertFalse(s.hasList("FR"), "a day later, with no flight through it, it goes")
        XCTAssertTrue(s.hasList("CH"), "the flight's country keeps its 8 days")
    }

    func testACountryPlannedAndLookedAtKeepsAFlightsEightDays() async {
        publish(ch: [notam("1")])
        let s = service()
        await s.refreshIfNeeded(countries: ["FR"], onGround: true)
        moment = start.addingTimeInterval(NotamService.minInterval + 1)
        await s.refreshIfNeeded(countries: ["FR"], onGround: true, lookedAt: true)
        moment = start.addingTimeInterval(NotamService.lookedAtKeptFor * 2)
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        XCTAssertTrue(s.hasList("FR"), "a look never shortens what a flight asked for")
    }

    func testTheContractsTimesReadWithOrWithoutFractionsAndOffsets() {
        let t = Date(timeIntervalSince1970: 1_793_517_300)   // 2026-11-01T07:15:00Z
        XCTAssertEqual(NotamTime.date("2026-11-01T07:15:00Z"), t)
        XCTAssertEqual(NotamTime.date("2026-11-01T08:15:00+01:00"), t)
        XCTAssertEqual(NotamTime.date("2026-11-01T07:15:00.000Z"), t)
        XCTAssertEqual(NotamTime.date("2026-11-01T07:15:00.5Z")?.timeIntervalSince(t) ?? 0, 0.5, accuracy: 0.001)
        XCTAssertNil(NotamTime.date("2026-11-01"))
        XCTAssertNil(NotamTime.date(""))
        XCTAssertNil(NotamTime.date("PERM"))
    }

    func testAFieldsNotamsLeaveOutThoseOverFirstStartedFirst() {
        let s = service()
        let over = Notam(id: "1", number: "A1/26", location: "LSZQ", end: start.addingTimeInterval(-1), text: "OVER")
        let later = Notam(id: "2", number: "A2/26", location: "LSZQ", start: start.addingTimeInterval(3600), text: "LATER")
        let now = Notam(id: "3", number: "A3/26", location: "LSZQ", start: start.addingTimeInterval(-3600), text: "NOW")
        s.seedForTesting(index: NotamIndex(countries: ["CH": .init(file: "ch.json")]), files: ["ch.json": NotamFile(notams: [over, later, now])])
        XCTAssertEqual(s.notams(at: "lszq", now: start).map(\.id), ["3", "2"])
        XCTAssertTrue(s.notams(at: "LSGC", now: start).isEmpty)
    }

    func testAMissingOrNewerSchemaNeverReplacesTheCopy() async {
        publish(ch: [notam("1")])
        let s = service()
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        server["index.json"] = ["v": 2, "countries": [:]] as [String: Any]
        moment = start.addingTimeInterval(NotamService.minInterval + 1)
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        XCTAssertTrue(s.hasList("CH"))
        XCTAssertTrue(s.couldNotRefresh)
    }

    func testACountrysNoteComesFromTheIndex() async {
        publish(ch: [notam("1")], note: ["en": "Switzerland: obstacles are often missing here."])
        let s = service()
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        XCTAssertEqual(s.note(for: "CH"), "Switzerland: obstacles are often missing here.")
        XCTAssertNil(s.note(for: "FR"))
    }

    /// The index's time moves at every run; a 304 says the file on the device is that fresh, whatever its own time says.
    func testTheCopysAgeIsTheIndexsForTheCountryAcrossA304() async {
        publish(ch: [notam("1")])
        let s = service()
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        XCTAssertEqual(s.copyState(countries: ["CH"]).time, NotamTime.date("2026-11-06T07:10:00Z"))
        let unchanged = server["ch.json"]
        publish(updated: "2026-11-06T09:00:00Z", ch: [notam("1")])
        server["ch.json"] = unchanged
        moment = start.addingTimeInterval(2 * 3600)
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        XCTAssertEqual(s.copyState(countries: ["CH"]).time, NotamTime.date("2026-11-06T09:00:00Z"))
        XCTAssertEqual(s.files["ch.json"]?.updatedUtc, NotamTime.date("2026-11-06T07:10:00Z"), "the 304 kept the file")
    }

    func testAFileThatFailsKeepsItsOwnAgeThoughTheIndexMoved() async {
        publish(ch: [notam("1")])
        let s = service()
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        publish(updated: "2026-11-06T09:00:00Z", ch: [notam("1"), notam("2")])
        server["ch.json"] = nil
        moment = start.addingTimeInterval(2 * 3600)
        await s.refreshIfNeeded(countries: ["CH"], onGround: true)
        let copy = s.copyState(countries: ["CH"])
        XCTAssertEqual(copy.time, NotamTime.date("2026-11-06T07:10:00Z"))
        XCTAssertTrue(copy.couldNotRefresh)
    }

    func testTheOldestCountryGivesTheCopysTime() async {
        publish(ch: [notam("1")])
        var index = server["index.json"] as? [String: Any]
        var countries = index?["countries"] as? [String: [String: Any]]
        countries?["FR"]?["updatedUtc"] = "2026-11-06T02:00:00Z"
        index?["countries"] = countries
        server["index.json"] = index
        let s = service()
        await s.refreshIfNeeded(countries: ["CH", "FR"], onGround: true)
        XCTAssertEqual(s.copyState(countries: ["CH", "FR"]).time, NotamTime.date("2026-11-06T02:00:00Z"), "the amber age of a daily file")
        XCTAssertEqual(s.copyState(countries: ["CH"]).time, NotamTime.date("2026-11-06T07:10:00Z"))
    }

    func testANotamPastItsEndLeavesTheListAndTheMapBetweenRuns() {
        let s = service()
        let over = Notam(id: "1", number: "A1/26", location: "LSZQ", end: start.addingTimeInterval(-1), text: "OVER")
        let on = Notam(id: "2", number: "A2/26", location: "LSZQ", end: start.addingTimeInterval(60), text: "ON")
        s.seedForTesting(index: NotamIndex(countries: ["CH": .init(file: "ch.json")]), files: ["ch.json": NotamFile(notams: [over, on])])
        XCTAssertEqual(s.notams(in: ["CH"]).map(\.id), ["2"])
        XCTAssertEqual(s.allNotams.map(\.id), ["2"])
        moment = start.addingTimeInterval(61)
        XCTAssertTrue(s.notams(in: ["CH"]).isEmpty)
    }

    /// C) …EST: it stands until a cancellation or a replacement, which the copy brings within 15 minutes, so its
    /// estimated end doesn't take it off the list, the field or the map. A leftover past the 7 days does go
    /// (LIER's "airport closed" of March 2023 was still in the copy on 10 Nov 2026).
    func testAnEstimatedEndKeepsTheNotamSevenDays() {
        let s = service()
        let estimated = Notam(id: "1", number: "A1/26", location: "LSZQ", end: start.addingTimeInterval(-3600), estimated: true,
                              text: "CRANE")
        let leftover = Notam(id: "2", number: "A2/23", location: "LSZQ", end: start.addingTimeInterval(-8 * 86_400), estimated: true,
                             text: "AD CLSD")
        s.seedForTesting(index: NotamIndex(countries: ["CH": .init(file: "ch.json")]),
                         files: ["ch.json": NotamFile(notams: [estimated, leftover])])
        XCTAssertEqual(s.notams(in: ["CH"]).map(\.id), ["1"])
        XCTAssertEqual(s.allNotams.map(\.id), ["1"])
        XCTAssertEqual(s.notams(at: "LSZQ").map(\.id), ["1"])
    }

    /// Glère, on the Doubs: the coarse borders put it in no country at all, and the chip must still know where it is.
    func testAPointBetweenTheCoarseBordersStillHasACountry() {
        let glere = CLLocationCoordinate2D(latitude: 47.345151, longitude: 6.982395)
        XCTAssertTrue(CountryBoundaries.shared.countries(near: glere, bufferNm: 0).isEmpty, "if the asset improves, this test can go")
        XCTAssertFalse(NotamService.countries(at: glere).isEmpty)
        XCTAssertEqual(NotamService.countries(at: .init(latitude: 46.9, longitude: 7.5)), ["CH"], "inside, the exact answer")
    }

    func testLiechtensteinSharesSwitzerlandsFile() {
        let s = service()
        let index = NotamIndex(countries: ["CH": .init(file: "ch.json"), "LI": .init(file: "ch.json")])
        s.seedForTesting(index: index, files: ["ch.json": NotamFile(notams: [Notam(id: "1", number: "A1/26", location: "LSXV", text: "X")])])
        XCTAssertTrue(s.hasList("LI"))
        XCTAssertEqual(s.notams(in: ["CH", "LI"]).count, 1)
    }

    func testNoServiceReachesTheNetworkInATest() async {
        // The host is the app: the shared service, with no fetch of its own, stays quiet.
        await NotamService.shared.refreshIfNeeded(countries: ["CH"], force: true, onGround: true)
        XCTAssertFalse(NotamService.shared.isLoading)
    }
}
