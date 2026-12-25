import XCTest
@testable import AeroCheck

/// The border block (6.12.0): the shipped data, the rules picked for a crossing, and its words; then the A5 nav log.
///
/// The block's whole value is that it never overstates a requirement and never understates one, so most of this is about what
/// it says when the data doesn't settle something.
final class BorderCrossingTests: XCTestCase {

    private var shipped: BorderRegistry { get throws { try XCTUnwrap(BorderDataService.shipped, "AeroCheck/Resources/border-rules.json") } }
    private let flightDay = BorderCrossing.day("2027-01-15")!

    private func crossing(_ from: String, _ to: String, on day: Date? = nil) throws -> BorderCrossing {
        .make(from: from, to: to, in: try shipped, on: day ?? flightDay)
    }

    private func text(_ part: BorderCrossing.Part?) -> String {
        part.map { BorderWords.lines($0).map { [$0.text, $0.note].compactMap { $0 }.joined(separator: " | ") }.joined(separator: "\n") } ?? ""
    }

    // MARK: - The shipped data

    func testTheShippedCopyHasEveryCountry() throws {
        let registry = try shipped
        XCTAssertEqual(registry.countries.count, 55)
        XCTAssertEqual(registry.countries.values.filter { $0.state != nil }.count, 6)
        for (code, country) in registry.countries {
            XCTAssertNotNil(BorderCrossing.day(country.reviewed), code)
            for link in [country.page, country.measure].compactMap({ $0 }) { XCTAssertEqual(link.url.scheme, "https", code) }
            guard country.state == nil else { continue }
            XCTAssertNotNil(country.page, "\(code) needs a page to send the pilot to")
            for (rules, end) in [(country.arrive, \BorderRegistry.Rule.from), (country.leave, \.to)] {
                XCTAssertEqual(rules?.last?[keyPath: end], .any, "\(code): a crossing without a rule")
            }
        }
    }

    /// Every fact and note of every country has its words in the app: no code of the data falls back to the official page.
    func testEveryRuleOfTheShippedDataHasWords() throws {
        let fallback = BorderWords.text("fallback")
        XCTAssertFalse(fallback.isEmpty)
        var seen = 0
        for (code, country) in try shipped.countries {
            let rules = (country.arrive ?? []) + (country.leave ?? []) + [country.within?.arrive, country.within?.leave].compactMap { $0 }
            for rule in rules {
                let lines = BorderWords.lines(.init(direction: .arriving, country: code, rule: rule, page: country.page, reviewed: country.reviewed, isOld: false))
                XCTAssertFalse(lines.isEmpty, code)
                for line in lines {
                    seen += 1
                    XCTAssertNotEqual(line.need, .unreadable, "\(code): \(line.text)")
                    XCTAssertFalse(line.text.isEmpty || line.text.contains(fallback) || line.text.contains("%"), "\(code): \(line.text)")
                    XCTAssertNotEqual(line.note, fallback, "\(code): a note without words")
                }
            }
        }
        XCTAssertGreaterThan(seen, 1_000)
    }

    func testEveryNeedHasItsOwnSentence() {
        // Two needs with one wording would be a silent mistranslation of an obligation.
        for topic in BorderWords.Topic.allCases {
            let needs: [BorderRegistry.Need] = [.required, .conditional, .notRequired, .unknown, .disputed, .unreadable]
            let texts = needs.map { need in
                BorderWords.line(topic, .init(need: need, kind: topic == .entry ? "borderPoint" : "customs", to: "customs",
                                              who: need == .conditional ? "notLocal" : "all")).text
            }
            XCTAssertEqual(Set(texts).count, needs.count, "\(topic): \(texts)")
        }
    }

    // MARK: - Crossings known by heart

    func testSwitzerlandToFranceShowsCustomsNoticeOnBothSides() throws {
        // LSZQ to LFGA. Until 6.12.0 France's side said "no notice".
        let parts = try crossing("CH", "FR").parts
        XCTAssertEqual(parts.map(\.country), ["CH", "FR"])
        XCTAssertEqual(parts.map(\.direction), [.leaving, .arriving])
        XCTAssertEqual(parts[1].rule?.notice?.to, "customs")
        XCTAssertEqual(parts[1].rule?.notice?.need, .conditional)
        XCTAssertEqual(parts[1].rule?.aerodrome?.need, .disputed)
        let line = BorderWords.lines(parts[1])[0]
        XCTAssertEqual(line.need, .disputed)
        XCTAssertEqual(line.links.count, 2, "both texts, for the pilot to read")
        XCTAssertEqual(BorderWords.leadTime(try crossing("CH", "FR")), "1–24 h")
    }

    /// "No passport check" beside "France checks passports until 30 April" would be two answers to one question.
    func testAPassportCheckBroughtBackTakesTheLineOfNone() throws {
        let registry = try shipped, none = BorderWords.text("passport.none")
        func lines(_ day: String) throws -> [String] {
            let day = BorderCrossing.day(day)!, controls = BorderCrossing.controls(from: "CH", to: "FR", in: registry, on: day)
            return BorderCrossing.make(from: "CH", to: "FR", in: registry, on: day).parts.flatMap { BorderWords.lines($0, controls: controls) }.map(\.text)
        }
        let during = try lines("2027-04-30"), after = try lines("2027-05-01")
        XCTAssertEqual(during.filter { $0 == none }.count, 1, "Switzerland's own")
        XCTAssertEqual(after.filter { $0 == none }.count, 2)
        XCTAssertTrue(during.contains(BorderWords.control(try XCTUnwrap(registry.controls.first { $0.country == "FR" }))))
    }

    func testLeavingTheUKShowsItsReportBeforeTakeOff() throws {
        // EGKA to LSGL: the UK's side was missing altogether.
        let parts = try crossing("GB", "CH").parts
        XCTAssertEqual(parts[0].country, "GB")
        XCTAssertEqual(parts[0].rule?.people?.form, "GAR")
        XCTAssertTrue(text(parts[0]).contains("GAR"), text(parts[0]))
        XCTAssertTrue(text(parts[0]).contains("2–48"), text(parts[0]))
    }

    func testFranceToIrelandHasABlockThoughBothAreInTheEU() throws {
        XCTAssertTrue(try shipped.hasFormalities(from: "FR", to: "IE"))
        let parts = try crossing("FR", "IE").parts
        XCTAssertEqual(parts[1].rule?.passport?.need, .required)
        XCTAssertTrue(try BorderCrossing.linesWithin(from: "FR", to: "IE", in: shipped, on: flightDay).isEmpty)
    }

    func testTheSameCountryAsksDifferentThingsOfDifferentFlights() throws {
        // The first rule that holds is the crossing's: France checks passports from the UK, not from Switzerland.
        XCTAssertEqual(try crossing("GB", "FR").parts[1].rule?.passport?.need, .required)
        XCTAssertEqual(try crossing("CH", "FR").parts[1].rule?.passport?.need, .notRequired)
        XCTAssertEqual(try crossing("GB", "FR").parts[1].rule?.entry?.need, .required)
    }

    // MARK: - Inside the EU and Schengen

    func testGermanyToFranceHasNoBlockButTheLineOnPassportChecks() throws {
        // EDTF to LFGA: France's checks run to 30 Apr 2027, and the line goes by itself.
        let registry = try shipped
        XCTAssertFalse(registry.hasFormalities(from: "DE", to: "FR"))
        func controls(_ from: String, _ to: String, _ day: String) -> [String] {
            BorderCrossing.controls(from: from, to: to, in: registry, on: BorderCrossing.day(day)!).map(\.country)
        }
        XCTAssertEqual(controls("DE", "FR", "2027-04-30"), ["FR"])
        XCTAssertEqual(controls("FR", "DE", "2027-04-30"), ["FR"], "in and out")
        XCTAssertEqual(controls("DE", "FR", "2027-05-01"), [])
        XCTAssertEqual(controls("AT", "FR", "2027-01-15"), [], "not one of the neighbours it checks")
        XCTAssertEqual(controls("CH", "FR", "2027-01-15"), ["FR"], "Switzerland is in Schengen: inside its block")
        XCTAssertEqual(controls("DK", "SE", "2027-01-15"), ["SE"], "Sweden checks them all")
        XCTAssertEqual(controls("GB", "FR", "2027-01-15"), [], "always checked anyway")
    }

    func testACountrysOwnRuleIsTheOnlyLineInsideTheEU() throws {
        // Colmar to Corfu: Greece's form, nothing for France. Colmar to Freiburg: nothing at all.
        let registry = try shipped
        XCTAssertEqual(BorderCrossing.linesWithin(from: "FR", to: "GR", in: registry, on: flightDay).map(\.country), ["GR"])
        XCTAssertTrue(BorderCrossing.linesWithin(from: "FR", to: "DE", in: registry, on: flightDay).isEmpty)
        XCTAssertTrue(BorderCrossing.linesWithin(from: "CH", to: "GR", in: registry, on: flightDay).isEmpty, "a block there")
    }

    // MARK: - What isn't settled

    func testACountryEASAWarnsAboutShowsNoFormalities() throws {
        let registry = try shipped
        XCTAssertEqual(BorderCrossing.states(from: "PL", to: "UA", in: registry).map(\.country), ["UA"])
        XCTAssertEqual(try crossing("PL", "UA").parts.map(\.country), ["PL"])
        XCTAssertNotNil(registry.countries["UA"]?.measure)
        XCTAssertTrue(BorderCrossing.states(from: "CH", to: "FR", in: registry).isEmpty)
        XCTAssertNotEqual(BorderWords.state(registry.countries["BY"]!), BorderWords.state(registry.countries["UA"]!))
    }

    func testACountryNobodyReadIsNeverNothingToDo() throws {
        let part = try XCTUnwrap(try crossing("TR", "GE").parts.last)
        XCTAssertNil(part.rule)
        XCTAssertEqual(BorderWords.lines(part).map(\.text), [L10n.Border.notCurated])
        XCTAssertTrue(try shipped.hasFormalities(from: "TR", to: "GE"))
    }

    func testANeighboursRulesHoldForACountryWithoutItsOwn() throws {
        XCTAssertEqual(try crossing("CH", "MC").parts[1].country, "FR")
        XCTAssertFalse(try shipped.hasFormalities(from: "CH", to: "LI"), "one customs territory")
    }

    func testAnOldReadingSendsThePilotToTheOfficialPageFirst() throws {
        let part = try XCTUnwrap(try crossing("CH", "FR", on: BorderCrossing.day("2027-01-15")!).parts.last)
        XCTAssertFalse(part.isOld)
        let later = try XCTUnwrap(try crossing("CH", "FR", on: BorderCrossing.day("2028-01-15")!).parts.last)
        XCTAssertTrue(later.isOld)
        XCTAssertNotEqual(BorderWords.foot(part), BorderWords.foot(later))
        XCTAssertTrue(BorderCrossing.isOld("someday", on: flightDay))
    }

    // MARK: - A later file, in this build

    private func registry(_ rules: String, extra: String = "") throws -> BorderRegistry {
        try JSONDecoder().decode(BorderRegistry.self, from: Data("""
            {"v":1,"groups":{"euCustoms":["FR"],"schengen":["FR","CH"]},"countries":{
              "FR":{"reviewed":"2027-01-01","page":{"name":"Customs","url":"https://example.com"},"arrive":[\(rules)],"leave":[{"to":"any","permit":{"need":"notRequired"}}]}
              \(extra)}}
            """.utf8))
    }

    func testACodeThisBuildDoesNotKnowSendsToTheOfficialPage() throws {
        let later = try registry(#"{"from":"any","aerodrome":{"need":"required","kind":"spaceport"},"notice":{"need":"sometimes","to":"customs"},"people":{"need":"required","channel":"pigeon"},"permit":{"need":"notRequired","note":"aNewOne"}}"#)
        let lines = BorderWords.lines(try XCTUnwrap(BorderCrossing.make(from: "CH", to: "FR", in: later, on: flightDay).parts.last))
        XCTAssertEqual(lines.map(\.need), [.unreadable, .unreadable, .unreadable, .notRequired])
        XCTAssertTrue(lines[0].text.hasSuffix(BorderWords.text("fallback")), lines[0].text)
        XCTAssertEqual(lines[3].note, BorderWords.text("fallback"))
    }

    /// The rule after it is for other flights: taking it would be an answer to another question.
    func testAnUnreadableRuleIsNeverSkippedForTheNext() throws {
        let any = #"{"from":"any","notice":{"need":"notRequired"}}"#
        for who in [#"{"from":{"near":"CH"},"notice":{"need":"required","to":"customs"}}"#, #"{"from":{"in":"aNewGroup"},"notice":{"need":"required","to":"customs"}}"#,
                    #"{"notice":{"need":"required","to":"customs"}}"#] {
            let part = try XCTUnwrap(BorderCrossing.make(from: "CH", to: "FR", in: try registry(who + "," + any), on: flightDay).parts.last)
            XCTAssertNil(part.rule, who)
            XCTAssertEqual(BorderWords.lines(part).map(\.text), [BorderWords.text("fallback")])
        }
    }

    func testACountryThatCannotBeReadCostsOnlyItself() throws {
        let later = try registry(#"{"from":"any","permit":{"need":"notRequired"}}"#, extra: #","DE":{"reviewed":7}"#)
        XCTAssertNil(later.countries["DE"])
        XCTAssertNotNil(later.countries["FR"])
    }

    // MARK: - The service

    @MainActor
    func testTheServersCopyReplacesTheShippedOneAndSurvivesARelaunch() async throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("border-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: cache) }
        let file = try Data(contentsOf: XCTUnwrap(Bundle.main.url(forResource: "border-rules", withExtension: "json")))
        func dated(_ day: String) throws -> Data {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: file) as? [String: Any])
            object["generated"] = day
            return try JSONSerialization.data(withJSONObject: object)
        }
        let shippedCopy = try dated("2026-12-25T00:00:00Z"), newer = try dated("2027-01-07T05:00:00Z")
        let service = BorderDataService(cacheURL: cache, bundled: shippedCopy, fetch: { _ in newer })
        XCTAssertEqual(service.registry?.generated, "2026-12-25T00:00:00Z")
        XCTAssertTrue(service.isStale)
        await service.refreshIfNeeded()
        XCTAssertEqual(service.registry?.generated, "2027-01-07T05:00:00Z")
        XCTAssertFalse(service.isStale)
        let relaunched = BorderDataService(cacheURL: cache, bundled: shippedCopy, fetch: { _ in Data() })
        XCTAssertEqual(relaunched.registry?.generated, "2027-01-07T05:00:00Z")
        // An app update ships a newer copy than the last download.
        let updated = BorderDataService(cacheURL: cache, bundled: try dated("2027-03-01T00:00:00Z"), fetch: { _ in Data() })
        XCTAssertEqual(updated.registry?.generated, "2027-03-01T00:00:00Z")
        XCTAssertTrue(updated.isStale)
    }

    @MainActor
    func testABrokenFileKeepsTheLastOne() async throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("border-\(UUID().uuidString).json")
        for body in [#"{"v":2,"groups":{},"countries":{}}"#, #"{"v":1,"groups":{},"countries":{}}"#, "<html>"] {
            let service = BorderDataService(cacheURL: cache, bundled: nil, fetch: { _ in Data(body.utf8) })
            await service.refreshIfNeeded()
            XCTAssertEqual(service.registry?.countries.count, 55, body)
            XCTAssertTrue(service.isStale)
        }
    }

    // MARK: - A5 nav log

    private func plan() -> FlightPlan {
        var plan = FlightPlan(name: "Test")
        plan.waypoints = [
            FlightPlanWaypoint(name: "LSZQ", coordinate: .init(latitude: 47.4247, longitude: 7.1869)),
            FlightPlanWaypoint(name: "LSGY", coordinate: .init(latitude: 46.7619, longitude: 6.6141)),
        ]
        plan.fuelFlow = 25
        plan.tripFuel = 20
        return plan
    }

    func testA4RemainsTheDefaultSoExistingCallSitesAreUnchanged() {
        let data = try! XCTUnwrap(FlightPlanExportService.exportToPDF(plan()))
        XCTAssertEqual(pageSize(of: data)?.width ?? 0, 595, accuracy: 1)
        XCTAssertEqual(pageSize(of: data)?.height ?? 0, 842, accuracy: 1)
    }

    func testA5ProducesAKneeboardSizedPage() {
        let data = try! XCTUnwrap(FlightPlanExportService.exportToPDF(plan(), paperSize: .a5))
        let size = try! XCTUnwrap(pageSize(of: data))
        XCTAssertEqual(size.width, 420, accuracy: 1)
        XCTAssertEqual(size.height, 595, accuracy: 1)
    }

    func testBothPaperSizesRenderASinglePage() {
        for paper in FlightPlanExportService.PaperSize.allCases {
            let data = try! XCTUnwrap(FlightPlanExportService.exportToPDF(plan(), paperSize: paper))
            XCTAssertEqual(pageCount(of: data), 1, "\(paper.label) should be one sheet")
        }
    }

    /// Reads the first page's media box straight from the produced PDF, so this tests the artefact
    /// rather than the constant that made it.
    private func pageSize(of data: Data) -> CGSize? {
        guard let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider),
              let page = document.page(at: 1) else { return nil }
        let box = page.getBoxRect(.mediaBox)
        return CGSize(width: box.width, height: box.height)
    }

    private func pageCount(of data: Data) -> Int {
        guard let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider) else { return 0 }
        return document.numberOfPages
    }
}
