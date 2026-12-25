import Foundation

/// Fetches and caches the border registry, as `BriefingRegistryService` does the briefing's: on disk, refreshed when a week
/// old, silent on failure. Until the first download the app reads the copy it shipped with, `border-rules.json`, refreshed
/// at every release by `scripts/sync-border-rules.sh`; a shipped copy newer than the cached one wins too. (6.12.0)
@MainActor
final class BorderDataService: ObservableObject {
    static let shared = BorderDataService()

    static let registryURL = APIConfig.dataURL("border/v1/border.json")
    static let allowedHosts = Set([registryURL.host?.lowercased()].compactMap { $0 })
    /// About 340 KB for 55 countries, with the sources the app doesn't show.
    static let maxBytes = 2 * 1024 * 1024
    /// A week, the job's own rhythm.
    nonisolated static let maxAge: TimeInterval = 7 * 24 * 60 * 60
    /// Fewer countries than this is a broken file, not a short list: the last one stays.
    nonisolated static let leastCountries = 40

    @Published private(set) var registry: BorderRegistry?
    @Published private(set) var isLoading = false
    /// When the registry in use was downloaded; nil while it is the shipped copy.
    private(set) var lastFetch: Date?

    private let cacheURL: URL
    private let fetchOverride: ((URL) async throws -> Data)?
    private let now: () -> Date

    /// - Parameters: tests only: where the cache is, the shipped copy (nil reads the app bundle's), the network, the clock.
    init(cacheURL: URL? = nil, bundled: Data? = nil, fetch: ((URL) async throws -> Data)? = nil, now: @escaping () -> Date = Date.init) {
        self.cacheURL = cacheURL ?? DataPersistenceManager.shared.localAppDirectory.appendingPathComponent("border-rules.json")
        fetchOverride = fetch
        self.now = now
        let shipped = bundled.map(Self.decode) ?? Self.shipped
        if let cached = loadCache(), (cached.registry.generated ?? "") >= (shipped?.generated ?? "") {
            registry = cached.registry
            lastFetch = cached.fetchedAt
        } else {
            registry = shipped
        }
    }

    var isStale: Bool {
        guard let lastFetch else { return true }
        let age = now().timeIntervalSince(lastFetch)
        return age < 0 || age >= Self.maxAge
    }

    func refreshIfNeeded() async {
        guard isStale, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let data = try await fetch(Self.registryURL)
            guard let decoded = Self.decode(data) else {
                AppLog.general.publicLine("Border registry: not readable, the last one kept")
                return
            }
            registry = decoded
            lastFetch = now()
            saveCache(data)
        } catch {
            AppLog.general.debugLine("Border registry fetch failed: \(error.localizedDescription)")
        }
    }

    private enum FetchError: Error { case http(Int), tooLarge }

    /// GET the registry: on the allow-list, under the size cap, a 200, with the API's app-client hurdle.
    private func fetch(_ url: URL) async throws -> Data {
        guard ExternalRequest.isAllowed(url, hosts: Self.allowedHosts) else { throw ExternalRequest.HostError.notAllowed }
        if let fetchOverride { return try await fetchOverride(url) }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let secret = APIConfig.appClientSecret { request.setValue(secret, forHTTPHeaderField: "X-AeroCheck-Client") }
        let (body, response) = try await ExternalRequest.data(for: request, maxResponseBytes: Self.maxBytes, allowedHosts: Self.allowedHosts)
        guard response.statusCode == 200 else { throw FetchError.http(response.statusCode) }
        return body
    }

    /// The shipped copy, decoded once: also for what runs off the main actor (a trip rebuilt at load).
    nonisolated static let shipped: BorderRegistry? =
        Bundle.main.url(forResource: "border-rules", withExtension: "json").flatMap { try? Data(contentsOf: $0) }.flatMap(decode)

    /// Nil for another schema, or a file that lost its countries.
    nonisolated static func decode(_ data: Data) -> BorderRegistry? {
        guard let decoded = try? JSONDecoder().decode(BorderRegistry.self, from: data), decoded.v == BorderRegistry.schema,
              decoded.countries.count >= leastCountries else { return nil }
        return decoded
    }

    // MARK: Cache

    /// The file as it came: a later build then reads what this one couldn't.
    private struct Cached: Codable {
        let fetchedAt: Date
        /// A cache from the other server (a switch between TestFlight and the App Store) is read, and counts as stale.
        let source: String
        let body: Data
    }

    private func loadCache() -> (registry: BorderRegistry, fetchedAt: Date?)? {
        guard let data = try? Data(contentsOf: cacheURL), let cached = try? JSONDecoder().decode(Cached.self, from: data),
              let registry = Self.decode(cached.body) else { return nil }
        return (registry, cached.source == Self.registryURL.absoluteString ? cached.fetchedAt : nil)
    }

    private func saveCache(_ body: Data) {
        guard let lastFetch else { return }
        do {
            try JSONEncoder().encode(Cached(fetchedAt: lastFetch, source: Self.registryURL.absoluteString, body: body))
                .write(to: cacheURL, options: DataPersistenceManager.protectedWriteOptions)
        } catch {
            AppLog.general.debugLine("Failed to cache the border registry: \(error.localizedDescription)")
        }
    }
}
