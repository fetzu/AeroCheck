import CoreLocation
import Foundation

// The names around the aircraft and the height of the ground under it, read from the pilot's map as downloaded on this
// device: no network, no allowance. Without the region's download there are none, and the screen leaves them out.
// (6.12.0, the passenger's screen)

/// A summit, a town or a lake of the map.
struct MapName: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case peak, town, lake }

    let name: String
    let kind: Kind
    let latitude: Double
    let longitude: Double
    /// A lake's shore, as far as its tile shows it.
    var shore: MapShore? = nil
}

/// The rings of a water polygon, in degrees (x = longitude).
struct MapShore: Equatable, Sendable {
    let rings: [[SIMD2<Double>]]
    /// The lake goes on in the next tile: its nearest shore may be there, so no distance is said from here.
    let isCut: Bool

    /// Inside: an odd number of rings around the point.
    func contains(latitude: Double, longitude: Double) -> Bool {
        var inside = false
        for ring in rings where ring.count > 2 {
            var j = ring.count - 1
            for i in ring.indices {
                let a = ring[i], b = ring[j]
                if (a.y > latitude) != (b.y > latitude),
                   longitude < (b.x - a.x) * (latitude - a.y) / (b.y - a.y) + a.x { inside.toggle() }
                j = i
            }
        }
        return inside
    }
}

/// One of the names near the aircraft, and where to look for it.
struct NearbyName: Equatable, Sendable {
    enum Side: Equatable, Sendable { case below, ahead, aheadLeft, left, aheadRight, right }

    let name: String
    let kind: MapName.Kind
    let kilometres: Double
    /// Nil without a track: the distance is still true.
    let side: Side?

    /// As far as a name is worth looking for.
    static let farthestKm = 20.0
    /// Closer than this and it is under the wing, on no side.
    static let belowKm = 1.5
    /// Past this from the track, it is behind.
    static let behindDegrees = 115.0

    /// The nearest first, at most `limit`, none behind. The side is from the aircraft's track, which a crosswind sets a
    /// few degrees off its nose: hence four broad sides and no angle.
    static func around(latitude: Double, longitude: Double, course: Double?, names: [MapName], limit: Int = 2) -> [NearbyName] {
        let near = names.compactMap { nearby($0, latitude: latitude, longitude: longitude, course: course) }
            .sorted { $0.kilometres < $1.kilometres }
        // A name cut by two regions' outlines is in both.
        var seen = Set<String>()
        return Array(near.filter { seen.insert($0.name).inserted }.prefix(limit))
    }

    private static func nearby(_ place: MapName, latitude: Double, longitude: Double, course: Double?) -> NearbyName? {
        guard let at = offset(to: place, latitude: latitude, longitude: longitude) else { return nil }
        let km = length(at)
        guard km <= farthestKm else { return nil }
        if km < belowKm { return NearbyName(name: place.name, kind: place.kind, kilometres: km, side: .below) }
        guard let course, course.isFinite else {
            return NearbyName(name: place.name, kind: place.kind, kilometres: km, side: nil)
        }
        let bearing = atan2(at.x, at.y) * 180 / .pi
        guard let side = side(CompanionFlightView.signedAngle(bearing - course)) else { return nil }
        return NearbyName(name: place.name, kind: place.kind, kilometres: km, side: side)
    }

    /// Kilometres east and north to a place: to a lake's nearest shore, not its middle, and nothing over it. Nil for a
    /// lake cut by its tile's edge: its nearest shore may be in the next.
    private static func offset(to place: MapName, latitude: Double, longitude: Double) -> SIMD2<Double>? {
        let kmPerDegree = 111.32
        let scale = SIMD2(kmPerDegree * cos(latitude * .pi / 180), kmPerDegree)
        let here = SIMD2(longitude, latitude)
        guard let shore = place.shore else { return (SIMD2(place.longitude, place.latitude) - here) * scale }
        if shore.contains(latitude: latitude, longitude: longitude) { return .zero }
        guard !shore.isCut else { return nil }
        let points = shore.rings.joined().map { ($0 - here) * scale }
        return points.min { length($0) < length($1) }
    }

    private static func length(_ v: SIMD2<Double>) -> Double { (v * v).sum().squareRoot() }

    static func side(_ relative: Double) -> Side? {
        guard abs(relative) <= behindDegrees else { return nil }
        if abs(relative) < 20 { return .ahead }
        if relative < 0 { return relative > -65 ? .aheadLeft : .left }
        return relative < 65 ? .aheadRight : .right
    }
}

/// Reads the downloaded regions. An actor: a tile is unpacked off the main thread, once, and kept while it is near.
actor MapSurroundings {
    static let shared = MapSurroundings(storage: PilotMap.shared.storage)

    private let storage: PilotMapStorage
    private var tiles: [Tile: [MapName]] = [:]
    private var relief: (region: String, tile: Tile, pixels: PilotTileMerge.Pixels)?

    struct Tile: Hashable, Sendable {
        let z: Int, x: Int, y: Int
    }

    /// Zoomed out from here the map leaves the lakes' names out; closer, it needs more tiles for the same view.
    static let namesZoom = 10

    init(storage: PilotMapStorage) {
        self.storage = storage
    }

    // MARK: Names

    func names(latitude: Double, longitude: Double) -> [MapName] {
        let wanted = Self.tiles(around: latitude, longitude, km: NearbyName.farthestKm, zoom: Self.namesZoom)
        let old = tiles
        tiles = [:]
        for tile in wanted { tiles[tile] = old[tile] ?? read(tile) }
        return wanted.flatMap { tiles[$0] ?? [] }
    }

    private func read(_ tile: Tile) -> [MapName] {
        regions(touching: tile).flatMap { region -> [MapName] in
            guard let stored = storage.archive(region: region, kind: .map)?.tile(z: tile.z, x: tile.x, y: tile.y),
                  let plain = PMTiles.plain(stored) else { return [] }
            return MapNameReader.names(in: plain, tile: tile)
        }
    }

    // MARK: The ground

    /// Metres above the sea of the ground at a point, nil without the region's relief on this device.
    func groundMetres(latitude: Double, longitude: Double) -> Double? {
        for region in storage.downloaded where region.contains(latitude: latitude, longitude: longitude) {
            guard let archive = storage.archive(region: region.id, kind: .relief) else { continue }
            let at = Self.position(latitude, longitude, zoom: archive.header.maxZoom)
            if relief?.region != region.id || relief?.tile != at.tile {
                guard let stored = archive.tile(z: at.tile.z, x: at.tile.x, y: at.tile.y),
                      let pixels = PilotTileMerge.pixels(stored) else { continue }
                relief = (region.id, at.tile, pixels)
            }
            if let pixels = relief?.pixels, let metres = Self.metres(in: pixels, x: at.x, y: at.y) { return metres }
        }
        return nil
    }

    /// The height at a place in a relief tile, 0 to 1 from its top left; nil outside the region's outline.
    static func metres(in pixels: PilotTileMerge.Pixels, x: Double, y: Double) -> Double? {
        let column = min(pixels.width - 1, max(0, Int(x * Double(pixels.width))))
        let row = min(pixels.height - 1, max(0, Int(y * Double(pixels.height))))
        let i = (row * pixels.width + column) * 4
        guard pixels.bytes.indices.contains(i + 2) else { return nil }
        let (r, g, b) = (pixels.bytes[i], pixels.bytes[i + 1], pixels.bytes[i + 2])
        if (r, g, b) == PilotTileMerge.outside { return nil }
        return Double(r) * 256 + Double(g) + Double(b) / 256 - 32768
    }

    // MARK: Tiles

    private func regions(touching tile: Tile) -> [String] {
        storage.downloaded.filter { $0.id != PilotMapRegion.overviewID && $0.touches(z: tile.z, x: tile.x, y: tile.y) }.map(\.id)
    }

    /// The tile a point is in, and where in it, 0 to 1 from the top left.
    static func position(_ latitude: Double, _ longitude: Double, zoom: Int) -> (tile: Tile, x: Double, y: Double) {
        let n = Double(1 << zoom)
        let phi = min(85.05, max(-85.05, latitude)) * .pi / 180
        let x = min(n - 1e-9, max(0, (longitude + 180) / 360 * n))
        let y = min(n - 1e-9, max(0, (1 - asinh(tan(phi)) / .pi) / 2 * n))
        return (Tile(z: zoom, x: Int(x), y: Int(y)), x - x.rounded(.down), y - y.rounded(.down))
    }

    /// The tiles within `km` of a point.
    static func tiles(around latitude: Double, _ longitude: Double, km: Double, zoom: Int) -> [Tile] {
        let dLat = km / 111.32
        let dLon = km / (111.32 * max(0.05, cos(latitude * .pi / 180)))
        let topLeft = position(latitude + dLat, longitude - dLon, zoom: zoom).tile
        let bottomRight = position(latitude - dLat, longitude + dLon, zoom: zoom).tile
        guard topLeft.x <= bottomRight.x, topLeft.y <= bottomRight.y else { return [] }
        return (topLeft.y...bottomRight.y).flatMap { y in (topLeft.x...bottomRight.x).map { Tile(z: zoom, x: $0, y: y) } }
    }
}

/// The names in one of the map's vector tiles: the layers and kinds the style labels (`pilot-day.json`). Pure.
enum MapNameReader {
    /// How far a summit stands from a higher one to be worth a name: Chasseral, Mont Vully and Vanil Noir are, the hill
    /// nobody has heard of isn't, though the map writes it when zoomed in.
    static let wellKnownKm = 10.0

    static func names(in data: Data, tile: MapSurroundings.Tile) -> [MapName] {
        guard let layers = try? PilotTileMerge.layers(of: data) else { return [] }
        var names: [MapName] = []
        for layer in layers {
            switch layer.name {
            case "peaks":
                names += features(of: layer).filter { ($0.properties["isolation_km"].flatMap(Double.init) ?? 0) >= wellKnownKm }
                    .compactMap { point($0, .peak, layer, tile) }
            case "places":
                names += features(of: layer).filter { ["city", "town"].contains($0.properties["kind_detail"]) }
                    .compactMap { point($0, .town, layer, tile) }
            case "water":
                names += lakes(in: layer, tile)
            default:
                break
            }
        }
        return names
    }

    /// A lake's name is a point of its own, in one tile; its shore is the polygon that point lies in.
    private static func lakes(in layer: PilotTileMerge.Layer, _ tile: MapSurroundings.Tile) -> [MapName] {
        let all = features(of: layer)
        return all.filter { $0.type == 1 && $0.properties["kind_detail"] == "lake" }.compactMap { feature in
            guard let label = point(feature, .lake, layer, tile), let at = feature.lines.first?.first else { return nil }
            for water in all where water.type == 3 {
                let shore = MapShore(rings: water.lines.map { $0.map { degrees($0, layer, tile) } },
                                     isCut: water.lines.joined().contains { isAtEdge($0, extent: Double(layer.extent)) })
                let here = degrees(at, layer, tile)
                guard shore.contains(latitude: here.y, longitude: here.x) else { continue }
                return MapName(name: label.name, kind: .lake, latitude: label.latitude, longitude: label.longitude, shore: shore)
            }
            // A label with no water under it says nothing of where the lake is.
            return nil
        }
    }

    private static func isAtEdge(_ p: SIMD2<Double>, extent: Double) -> Bool {
        p.x <= 0 || p.y <= 0 || p.x >= extent || p.y >= extent
    }

    private static func point(_ feature: Feature, _ kind: MapName.Kind, _ layer: PilotTileMerge.Layer,
                              _ tile: MapSurroundings.Tile) -> MapName? {
        guard feature.type == 1, let name = feature.properties["name"], !name.isEmpty,
              let at = feature.lines.first?.first else { return nil }
        // A tile holds a margin of its neighbours: their names are theirs to give.
        guard at.x >= 0, at.y >= 0, at.x < Double(layer.extent), at.y < Double(layer.extent) else { return nil }
        let here = degrees(at, layer, tile)
        return MapName(name: name, kind: kind, latitude: here.y, longitude: here.x)
    }

    private static func degrees(_ p: SIMD2<Double>, _ layer: PilotTileMerge.Layer, _ tile: MapSurroundings.Tile) -> SIMD2<Double> {
        let n = Double(1 << tile.z), extent = Double(max(1, layer.extent))
        let x = (Double(tile.x) + p.x / extent) / n, y = (Double(tile.y) + p.y / extent) / n
        return SIMD2(x * 360 - 180, atan(sinh(.pi * (1 - 2 * y))) * 180 / .pi)
    }

    // MARK: Features

    struct Feature {
        /// 1 point, 2 line, 3 polygon.
        var type = 0
        /// Its text and number properties, as text.
        var properties: [String: String] = [:]
        var lines: [[SIMD2<Double>]] = []
    }

    static func features(of layer: PilotTileMerge.Layer) -> [Feature] {
        let keys = layer.keys.map { String(decoding: $0, as: UTF8.self) }
        let values = layer.values.map(text)
        return layer.features.compactMap { try? feature($0, keys: keys, values: values) }
    }

    private static func text(_ value: Data) -> String? {
        var reader = Proto.Reader(value)
        guard let (field, wire) = try? reader.key() else { return nil }
        switch (field, wire) {
        case (1, 2): return (try? reader.bytes()).map { String(decoding: $0, as: UTF8.self) }
        case (3, 1): return (try? reader.fixed64()).map { "\(Double(bitPattern: $0))" }
        case (4, 0), (5, 0): return (try? reader.varint()).map { "\($0)" }
        case (6, 0): return (try? reader.varint()).map { "\(Int64(bitPattern: $0 >> 1) ^ -Int64(bitPattern: $0 & 1))" }
        default: return nil
        }
    }

    private static func feature(_ data: Data, keys: [String], values: [String?]) throws -> Feature {
        var out = Feature()
        var reader = Proto.Reader(data)
        while let (field, wire) = try reader.key() {
            switch (field, wire) {
            case (2, 2):
                var tags = Proto.Reader(try reader.bytes())
                while !tags.atEnd {
                    let key = Int(clamping: try tags.varint()), value = Int(clamping: try tags.varint())
                    if keys.indices.contains(key), values.indices.contains(value) { out.properties[keys[key]] = values[value] }
                }
            case (3, 0): out.type = Int(clamping: try reader.varint())
            case (4, 2): out.lines = try lines(try reader.bytes())
            default: try reader.skip(wire)
            }
        }
        return out
    }

    /// The geometry's commands: move to, line to, close, their points as steps from the last.
    private static func lines(_ data: Data) throws -> [[SIMD2<Double>]] {
        var reader = Proto.Reader(data)
        var lines: [[SIMD2<Double>]] = []
        var x: Int64 = 0, y: Int64 = 0
        func step(_ v: UInt64) -> Int64 { Int64(bitPattern: v >> 1) ^ -Int64(bitPattern: v & 1) }
        while !reader.atEnd {
            let command = try reader.varint()
            let id = command & 7
            guard id == 1 || id == 2 else { continue }
            for _ in 0..<(command >> 3) {
                x &+= step(try reader.varint())
                y &+= step(try reader.varint())
                if id == 1 { lines.append([]) }
                guard !lines.isEmpty else { throw Proto.Failure.truncated }
                lines[lines.count - 1].append(SIMD2(Double(x), Double(y)))
            }
        }
        return lines
    }
}
