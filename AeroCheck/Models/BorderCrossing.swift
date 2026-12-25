import Foundation

// MARK: - Border crossing (v5.0.0; 6.12.0)
//
// What one flight has to do at its border, worked out from `BorderRegistry`: what the country it leaves asks, then what the
// one it lands in asks. Facts and a link to the authority's page, never paragraphs of regulation: those change, differ by
// direction and by aircraft, and are the authority's to say. A country nobody has read is never "nothing to do".

struct BorderCrossing: Equatable {
    enum Direction: Equatable { case leaving, arriving }

    /// One country's half of the block.
    struct Part: Equatable {
        let direction: Direction
        let country: String
        /// Nil: this country, or this crossing, can't be read from the data. The pilot is sent to the official page.
        let rule: BorderRegistry.Rule?
        let page: BorderRegistry.Link?
        /// The day the texts were read.
        let reviewed: String?
        /// Read more than a year ago: the official page comes first. (b8)
        let isOld: Bool
    }

    let parts: [Part]

    /// For a flight that crosses a border with formalities; a country with a state (prohibited, advised against) has no part.
    static func make(from departure: String, to arrival: String, in registry: BorderRegistry, on day: Date) -> BorderCrossing {
        let from = registry.resolved(departure), to = registry.resolved(arrival)
        let parts = [part(.leaving, country: from, other: to, registry, day), part(.arriving, country: to, other: from, registry, day)]
        return BorderCrossing(parts: parts.compactMap { $0 })
    }

    private static func part(_ direction: Direction, country code: String, other: String, _ registry: BorderRegistry, _ day: Date) -> Part? {
        guard let country = registry.countries[code] else {
            return Part(direction: direction, country: code, rule: nil, page: nil, reviewed: nil, isOld: false)
        }
        guard country.state == nil else { return nil }
        let rule = direction == .leaving ? registry.rule(of: country.leave, \.to, for: other)
            : registry.rule(of: country.arrive, \.from, for: other)
        return Part(direction: direction, country: code, rule: rule, page: country.page, reviewed: country.reviewed,
                    isOld: isOld(country.reviewed, on: day))
    }

    // MARK: Without a block

    /// Between two countries of the EU and Schengen: the few rules left there, each country's own. Empty for most.
    static func linesWithin(from departure: String, to arrival: String, in registry: BorderRegistry, on day: Date) -> [Part] {
        let from = registry.resolved(departure), to = registry.resolved(arrival)
        guard from != to, registry.isInTheEUAndSchengen(from), registry.isInTheEUAndSchengen(to) else { return [] }
        func part(_ direction: Direction, _ code: String, _ rule: (BorderRegistry.Country.Within) -> BorderRegistry.Rule?) -> Part? {
            guard let country = registry.countries[code], let held = country.within.flatMap(rule) else { return nil }
            return Part(direction: direction, country: code, rule: held, page: country.page, reviewed: country.reviewed,
                        isOld: isOld(country.reviewed, on: day))
        }
        return [part(.leaving, from, \.leave), part(.arriving, to, \.arrive)].compactMap { $0 }
    }

    /// The passport checks brought back between two Schengen countries, on the day of the flight. (b4)
    static func controls(from departure: String, to arrival: String, in registry: BorderRegistry, on day: Date) -> [BorderRegistry.Control] {
        let from = registry.resolved(departure), to = registry.resolved(arrival)
        guard from != to, registry.holds(from, in: "schengen"), registry.holds(to, in: "schengen") else { return [] }
        let today = dayWord(day)
        return registry.controls.filter { control in
            guard control.from <= today, today <= control.until else { return false }
            let other = control.country == from ? to : control.country == to ? from : nil
            return other.map { control.with?.contains($0) ?? true } ?? false
        }
    }

    /// The countries at either end with a red line in place of formalities, the one flown to first. (b2)
    static func states(from departure: String?, to arrival: String?, in registry: BorderRegistry) -> [(country: String, entry: BorderRegistry.Country)] {
        var seen = Set<String>()
        return [arrival, departure].compactMap { $0.map(registry.resolved) }.compactMap { code in
            guard seen.insert(code).inserted, let entry = registry.countries[code], entry.state != nil else { return nil }
            return (code, entry)
        }
    }

    // MARK: Days

    /// "2026-12-23", in the pilot's calendar day: the form the file's days have, which sort as text.
    static func dayWord(_ day: Date) -> String {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: day)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func day(_ word: String) -> Date? {
        let parts = word.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar(identifier: .gregorian).date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: 12))
    }

    /// Twelve months without a new read. A day that can't be read is old too.
    static func isOld(_ reviewed: String, on day: Date) -> Bool {
        guard let read = self.day(reviewed), let limit = Calendar(identifier: .gregorian).date(byAdding: .month, value: 12, to: read) else { return true }
        return day > limit
    }
}
