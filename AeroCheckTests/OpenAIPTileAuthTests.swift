import CoreLocation
import MapKit
import XCTest
@testable import AeroCheck

/// SA-11: the OpenAIP key must never appear in a tile URL.
///
/// A key in a query string lands in every URL-level log along the path — the device's on-disk
/// `URLCache` entries, any enterprise/MDM TLS-inspecting proxy, and OpenAIP's own access logs.
/// The REST path (`OpenAIPDataService`) always sent it as a header; the tile path did not, which
/// was an internal inconsistency rather than a platform constraint. If the key leaks, an attacker
/// burns the operator's quota until it is throttled and the airspace overlay silently stops
/// rendering for every user.
///
/// (The residual "a client-embedded key is extractable from the binary" half is inherent to
/// calling a keyed third-party API directly from the app — see L5 in the audit. These tests cover
/// the fixable half.)
final class OpenAIPTileAuthTests: XCTestCase {

    func testTileURLCarriesNoQueryParameters() throws {
        let url = try XCTUnwrap(OpenAIPConfig.tileURL(z: 10, x: 530, y: 355))

        XCTAssertNil(url.query, "tile URLs must have no query string at all")
        XCTAssertFalse(url.absoluteString.lowercased().contains("apikey"),
                       "no apiKey parameter may appear in a tile URL")
        XCTAssertEqual(url.path, "/api/data/openaip/10/530/355.png")
    }

    func testTileRequestSendsTheKeyAsAHeader() throws {
        let request = try XCTUnwrap(OpenAIPConfig.tileRequest(z: 8, x: 1, y: 2))

        XCTAssertEqual(request.value(forHTTPHeaderField: OpenAIPConfig.apiKeyHeader),
                       OpenAIPConfig.apiKey)
        XCTAssertEqual(OpenAIPConfig.apiKeyHeader, "x-openaip-api-key",
                       "must match the header the REST path already uses")
    }

    func testTileRequestURLDoesNotLeakTheKey() throws {
        let request = try XCTUnwrap(OpenAIPConfig.tileRequest(z: 12, x: 3, y: 4))
        let urlString = try XCTUnwrap(request.url?.absoluteString)

        XCTAssertNil(request.url?.query)
        // Only meaningful when a key is actually configured (it is absent in a fresh checkout and
        // in CI without the secret), but it is the assertion that matters when one IS present.
        if !OpenAIPConfig.apiKey.isEmpty {
            XCTAssertFalse(urlString.contains(OpenAIPConfig.apiKey),
                           "the key must not appear anywhere in the request URL")
        }
    }

    /// One host, as OpenAIP asks since its tiles moved (Oct 2026): the `a.`, `b.`, `c.` addresses stopped answering. (6.5.0)
    func testTilesComeFromOpenAIPsOneHost() throws {
        let url = try XCTUnwrap(OpenAIPConfig.tileURL(z: 9, x: 5, y: 6))
        XCTAssertEqual(url.absoluteString, "https://api.tiles.openaip.net/api/data/openaip/9/5/6.png")
        XCTAssertEqual(OpenAIPTileOverlay().url(forTilePath: MKTileOverlayPath(x: 5, y: 6, z: 9, contentScaleFactor: 2)), url)
    }
}

/// The OpenAIP raster tile cache was the only one of six layers with NO eviction: tiles are keyed
/// `{z}/{x}/{y}.png` with no country namespace, so deselecting a country left its tiles on disk
/// permanently — nothing outside the new bounding box is ever revisited. The cache only ever grew,
/// with the Settings size readout as the only clue and a full delete as the only remedy. (APP-10)
@MainActor
final class OpenAIPTilePruneTests: XCTestCase {

    /// This test's own tile cache. It used to be the simulator app's real one: pruning to CH deleted
    /// every real tile outside Switzerland, and tearDown then removed the whole OpenAIP cache.
    private var datastore: DataPersistenceManager!

    override func setUp() {
        super.setUp()
        datastore = makeTestDatastore()
    }

    private var tileRoot: URL {
        datastore.mapTilesDirectory
            .appendingPathComponent("OpenAIP", isDirectory: true)
    }

    private func makeManager() -> OpenAIPCacheManager {
        OpenAIPCacheManager(defaults: makeTestDefaults(), persistence: datastore)
    }

    private func writeTile(z: Int, x: Int, y: Int) throws {
        let dir = tileRoot
            .appendingPathComponent("\(z)", isDirectory: true)
            .appendingPathComponent("\(x)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: dir.appendingPathComponent("\(y).png"))
    }

    private func tileExists(z: Int, x: Int, y: Int) -> Bool {
        FileManager.default.fileExists(atPath: tileRoot
            .appendingPathComponent("\(z)")
            .appendingPathComponent("\(x)")
            .appendingPathComponent("\(y).png").path)
    }

    /// A tile far outside any plausible Swiss bounding box must be reclaimed, while the cache root
    /// itself survives. Zoom 7 x=0 y=0 is the Atlantic near (0°, 85°N) — never inside CH.
    func testPruneRemovesTilesOutsideTheSelection() async throws {
        try writeTile(z: 7, x: 0, y: 0)
        XCTAssertTrue(tileExists(z: 7, x: 0, y: 0), "precondition: the stray tile is on disk")

        let manager = makeManager()
        let deleted = await manager.pruneTilesOutside(countries: ["CH"])

        XCTAssertEqual(deleted, 1)
        XCTAssertFalse(tileExists(z: 7, x: 0, y: 0), "a tile outside the selection must be reclaimed")
    }

    /// An empty selection also occurs transiently while the Settings list is being edited, so it
    /// must never be treated as "delete everything" — that is what `deleteCache()` is for.
    func testPruneRefusesToRunForAnEmptySelection() async throws {
        try writeTile(z: 7, x: 0, y: 0)

        let manager = makeManager()
        let deleted = await manager.pruneTilesOutside(countries: [])

        XCTAssertEqual(deleted, 0, "an empty selection must not wipe the cache")
        XCTAssertTrue(tileExists(z: 7, x: 0, y: 0))
    }

    /// Tiles the current selection still wants must survive — the prune is a reconcile, not a purge.
    func testPruneKeepsTilesInsideTheSelection() async throws {
        let manager = makeManager()
        // Ask the manager itself which tiles CH wants, so the test cannot drift from the projection.
        let wanted = manager.tilesForCountriesForTesting(["CH"])
        let keep = try XCTUnwrap(wanted.first, "CH must project to at least one tile")
        try writeTile(z: keep.z, x: keep.x, y: keep.y)

        let deleted = await manager.pruneTilesOutside(countries: ["CH"])

        XCTAssertEqual(deleted, 0)
        XCTAssertTrue(tileExists(z: keep.z, x: keep.x, y: keep.y),
                      "a tile the current selection still covers must be kept")
    }
}

/// S9-26: the two requests carrying the OpenAIP key that bypassed `ExternalRequest` (the CTRs-near-me
/// fetch and the bulk tile download) now go through it, so the key header is stripped on a
/// cross-host redirect (SEC-C33) and the body is capped (SEC-C32). The bulk path is driven here
/// through a stub transport; nothing reaches the network.
final class OpenAIPRequestGuardTests: XCTestCase {

    /// Answers by host instead of the network, and remembers the headers each host was sent.
    final class StubProtocol: URLProtocol {
        private static let lock = NSLock()
        private static var headersByHost: [String: [String: String]] = [:]

        static func reset() { lock.withLock { headersByHost = [:] } }
        static func headers(sentTo host: String) -> [String: String]? { lock.withLock { headersByHost[host] } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            guard let url = request.url, let host = url.host else { return }
            Self.lock.withLock { Self.headersByHost[host] = request.allHTTPHeaderFields ?? [:] }
            switch host {
            case "api.tiles.openaip.net":
                // A cross-host redirect, as a compromised or misconfigured origin could send. The
                // new request starts as a copy of the old one, headers and all, as CFNetwork's does.
                let target = URL(string: "https://elsewhere.example/tile.png")!
                let redirect = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                               headerFields: ["Location": target.absoluteString])!
                var next = request
                next.url = target
                client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: redirect)
                client?.urlProtocol(self, didReceive: redirect, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
            default:
                // A small body with no declared length: only counting while it streams can bound it.
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(count: 2048))
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    private var session: URLSession!

    override func setUp() {
        super.setUp()
        StubProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        session = URLSession(configuration: config)
    }

    override func tearDown() {
        session.invalidateAndCancel()
        super.tearDown()
    }

    private func keyedRequest(_ string: String) -> URLRequest {
        var request = URLRequest(url: URL(string: string)!)
        request.setValue("test-openaip-key", forHTTPHeaderField: OpenAIPConfig.apiKeyHeader)
        return request
    }

    func testABulkTileRedirectedToAnotherHostArrivesWithoutTheKey() async throws {
        let (_, response) = try await OpenAIPCacheManager.fetchTile(
            keyedRequest("https://api.tiles.openaip.net/api/data/openaip/1/2/3.png"), session: session)

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(StubProtocol.headers(sentTo: "api.tiles.openaip.net")?[OpenAIPConfig.apiKeyHeader],
                       "test-openaip-key", "OpenAIP itself still gets the key")
        let elsewhere = try XCTUnwrap(StubProtocol.headers(sentTo: "elsewhere.example"), "the redirect was followed")
        XCTAssertNil(elsewhere[OpenAIPConfig.apiKeyHeader], "the key must not follow a redirect off OpenAIP")
    }

    func testABulkTileIsCappedWhileItStreams() async {
        do {
            _ = try await OpenAIPCacheManager.fetchTile(
                keyedRequest("https://example.invalid/api/data/openaip/1/2/3.png"), session: session,
                maxResponseBytes: 1024)
            XCTFail("a body over the ceiling must be refused even without a Content-Length")
        } catch {
            XCTAssertTrue(error is ExternalRequest.SizeError, "refused on size, got \(error)")
        }
    }

    /// The CTRs near the aircraft are asked for by country, found on the device: the position never leaves
    /// it. The position search OpenAIP has refused since 31 Oct 2026 went first at every launch, with the
    /// position to about 1 km and the key. (review SEC11-29)
    @MainActor
    func testTheCTRsNearTheAircraftAreAskedForByCountryWithNoPosition() throws {
        let bern = CLLocationCoordinate2D(latitude: 46.912345, longitude: 7.498765)
        let countries = OpenAIPDataService.streamingCountries(near: bern)
        XCTAssertTrue(countries.contains("CH"), "\(countries)")
        for country in countries {
            let request = try XCTUnwrap(OpenAIPDataService.streamingCTRRequest(country: country))
            let url = try XCTUnwrap(request.url?.absoluteString)
            XCTAssertFalse(url.contains("pos="), url)
            XCTAssertFalse(url.contains("46.9") || url.contains("7.5"), url)
        }
    }

    /// Since 31 Oct 2026 OpenAIP refuses the position search: the country's CTRs, no position sent at all.
    func testTheCountryCTRRequestCarriesTheKeyInAHeaderAndNoPosition() throws {
        let request = try XCTUnwrap(OpenAIPDataService.streamingCTRRequest(country: "FR"))
        let items = try XCTUnwrap(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems)

        XCTAssertEqual(request.value(forHTTPHeaderField: OpenAIPConfig.apiKeyHeader), OpenAIPConfig.apiKey)
        XCTAssertEqual(items.first { $0.name == "country" }?.value, "FR")
        XCTAssertEqual(items.first { $0.name == "type" }?.value, "4", "CTRs only")
        XCTAssertFalse(items.contains { $0.name == "pos" })
        XCTAssertFalse(items.contains { $0.name.lowercased().contains("key") })
    }

    /// From a country's list, what the position search would have answered: the nearest first, none far off, none twice.
    func testFromACountrysCTRsTheNearestAreKept() {
        func ctr(_ id: String, _ lat: Double, _ lon: Double) -> Airspace {
            let ring = [[lon - 0.05, lat - 0.05], [lon - 0.05, lat + 0.05], [lon + 0.05, lat + 0.05],
                        [lon + 0.05, lat - 0.05], [lon - 0.05, lat - 0.05]]
            return Airspace(id: id, name: id, type: 4, icaoClass: 3, country: "FR",
                            upperCeiling: AltitudeLimit(value: 45, unit: 6, referenceDatum: 2),
                            lowerCeiling: AltitudeLimit(value: 0, unit: 1, referenceDatum: 0),
                            geometry: AirspaceGeometry(type: "Polygon", coordinates: [ring]), activity: nil,
                            frequencies: nil)
        }
        let porrentruy = CLLocationCoordinate2D(latitude: 47.40, longitude: 7.08)
        let basel = ctr("BASEL", 47.60, 7.53)     // 22 NM
        let belfort = ctr("BELFORT", 47.62, 6.86) // 16 NM
        let paris = ctr("PARIS", 48.86, 2.35)     // far off
        let kept = OpenAIPDataService.nearbyCTRs([paris, basel, belfort, basel], to: porrentruy)
        XCTAssertEqual(kept.map(\.id), ["BELFORT", "BASEL"])
    }
}
