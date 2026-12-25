import Foundation

// What each country asks of a private light aircraft at its border: the server's `border/v1/border.json`, curated and read
// twice, in codes and figures. The app writes the sentences (`BorderWords`). (6.12.0; until then five countries were
// compiled in, checked for flights to or from Switzerland only)
//
// Reading it never guesses: a code this build doesn't know stays a string or becomes `unreadable`, and the pilot is sent to
// the official page. Nothing unreadable is skipped, or the next rule, for other flights, would be taken for this one's.

struct BorderRegistry: Codable, Equatable, Sendable {
    static let schema = 1

    struct Link: Codable, Equatable, Hashable, Sendable {
        let name: String
        let url: URL
    }

    /// How firmly something is required.
    enum Need: String, Codable, Sendable {
        case required, conditional, notRequired
        /// Two readers looked and found no official text. Never shown as "no".
        case unknown
        /// Two official texts say different things, and neither clearly outranks the other.
        case disputed
        /// A word this build doesn't know.
        case unreadable

        init(from decoder: Decoder) throws {
            self = Need(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unreadable
        }
    }

    struct Fact: Codable, Equatable, Sendable {
        let need: Need
        var note: String?
        /// `aerodrome` and `entry`.
        var kind: String?
        /// `notice`: who has to be told.
        var to: String?
        /// `people`: the UK's GAR has a name of its own.
        var form: String?
        var channel: String?
        /// Hours before, and the most when it is a span; `counted` from take-off ("departure") or landing ("arrival").
        var hours: Int?
        var hoursMax: Int?
        var counted: String?
        /// `passport`: whom the check is for.
        var who: String?
        /// `permit`: working days ahead.
        var days: Int?
        /// The two texts that disagree. One whose site is down is left out.
        var texts: [Link]?
    }

    /// The other end of a crossing a rule is for.
    enum Who: Codable, Equatable, Sendable {
        case any, group(String), notGroup(String), states([String]), unreadable

        private enum Keys: String, CodingKey { case `in`, notIn, states }

        init(from decoder: Decoder) throws {
            if let word = try? decoder.singleValueContainer().decode(String.self) {
                self = word == "any" ? .any : .unreadable
                return
            }
            guard let c = try? decoder.container(keyedBy: Keys.self) else {
                self = .unreadable
                return
            }
            if let name = try? c.decode(String.self, forKey: .in) {
                self = .group(name)
            } else if let name = try? c.decode(String.self, forKey: .notIn) {
                self = .notGroup(name)
            } else if let codes = try? c.decode([String].self, forKey: .states) {
                self = .states(codes)
            } else {
                self = .unreadable
            }
        }

        func encode(to encoder: Encoder) throws {
            switch self {
            case .any, .unreadable:
                var c = encoder.singleValueContainer()
                try c.encode(self == .any ? "any" : "unreadable")
            case .group(let name):
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode(name, forKey: .in)
            case .notGroup(let name):
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode(name, forKey: .notIn)
            case .states(let codes):
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode(codes, forKey: .states)
            }
        }
    }

    /// One kind of crossing: the facts in the order they are shown.
    struct Rule: Codable, Equatable, Sendable {
        var from: Who?
        var to: Who?
        var aerodrome: Fact?
        var entry: Fact?
        var notice: Fact?
        var people: Fact?
        var passport: Fact?
        var permit: Fact?
        var notes: [String]?
    }

    struct Country: Codable, Equatable, Sendable {
        /// The day its texts were last read, "2026-12-23".
        let reviewed: String
        var page: Link?
        var arrive: [Rule]?
        var leave: [Rule]?
        /// The few rules left for a flight between two countries of the EU and Schengen.
        var within: Within?
        /// "prohibited" or "advisedAgainst": the red line with the measure, and no formalities.
        var state: String?
        var measure: Link?

        struct Within: Codable, Equatable, Sendable {
            var arrive: Rule?
            var leave: Rule?
        }
    }

    /// Passport checks a Schengen country has brought back at its borders, with an end date of their own.
    struct Control: Codable, Equatable, Sendable {
        let country: String
        let from: String
        let until: String
        /// The neighbours whose flights are checked; every Schengen country without it.
        var with: [String]?
    }

    let v: Int
    var generated: String?
    let groups: [String: [String]]
    var controls: [Control]
    var controlsPage: Link?
    let countries: [String: Country]
    /// A country without rules of its own: its neighbour's are used (Liechtenstein, Monaco, San Marino).
    var alias: [String: String]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decode(Int.self, forKey: .v)
        generated = try? c.decodeIfPresent(String.self, forKey: .generated)
        groups = try c.decode([String: [String]].self, forKey: .groups)
        controls = (try? c.decodeIfPresent([Control].self, forKey: .controls)) ?? []
        controlsPage = try? c.decodeIfPresent(Link.self, forKey: .controlsPage)
        // A country that can't be read is missing, and a missing one says "check": it must not cost the other 54.
        countries = try c.decode([String: Lenient<Country>].self, forKey: .countries).compactMapValues(\.value)
        alias = (try? c.decodeIfPresent([String: String].self, forKey: .alias)) ?? [:]
    }

    private struct Lenient<Value: Decodable>: Decodable {
        let value: Value?
        init(from decoder: Decoder) throws { value = try? Value(from: decoder) }
    }

    /// The country whose rules hold for `code`.
    func resolved(_ code: String) -> String {
        let code = code.trimmingCharacters(in: .whitespaces).uppercased()
        return alias[code] ?? code
    }

    func holds(_ code: String, in group: String) -> Bool { groups[group]?.contains(code) == true }

    /// One customs territory and no passport check: nothing to do between two of them, but for `within`.
    func isInTheEUAndSchengen(_ code: String) -> Bool { holds(code, in: "euCustoms") && holds(code, in: "schengen") }

    /// Whether a flight between the two has a border block at all: every one but those between two EU countries in Schengen
    /// (the author's answer, 24 Oct 2026).
    func hasFormalities(from departure: String, to arrival: String) -> Bool {
        let from = resolved(departure), to = resolved(arrival)
        return from != to && !(isInTheEUAndSchengen(from) && isInTheEUAndSchengen(to))
    }

    /// The first rule that is for the other end. An unreadable one stops the search: what follows is for other flights.
    func rule(of rules: [Rule]?, _ end: KeyPath<Rule, Who?>, for other: String) -> Rule? {
        for rule in rules ?? [] {
            switch rule[keyPath: end] {
            case .any: return rule
            case .group(let name):
                guard groups[name] != nil else { return nil }
                if holds(other, in: name) { return rule }
            case .notGroup(let name):
                guard groups[name] != nil else { return nil }
                if !holds(other, in: name) { return rule }
            case .states(let codes): if codes.contains(other) { return rule }
            case .unreadable, nil: return nil
            }
        }
        return nil
    }
}
