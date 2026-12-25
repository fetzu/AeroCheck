import SwiftUI

// The border on a flight's page: what the country left asks, then what the one landed in asks. (6.12.0, b3 A)

// MARK: - The words

/// The registry's codes as sentences. A code without words sends the pilot to the official page.
enum BorderWords {
    struct Line: Equatable {
        let need: BorderRegistry.Need
        let text: String
        var note: String?
        /// The two texts that disagree.
        var links: [BorderRegistry.Link] = []
    }

    /// The six subjects, in the order they are always shown.
    enum Topic: String, CaseIterable { case aerodrome, entry, notice, people, passport, permit }

    static func title(_ part: BorderCrossing.Part) -> String {
        String(format: text(part.direction == .leaving ? "part.leaving" : "part.arriving"), OpenAIPConfig.countryName(for: part.country))
    }

    /// `controls`: the passport checks brought back on the day of the flight. A country's own takes the place of its "No
    /// passport check", which it makes untrue.
    static func lines(_ part: BorderCrossing.Part, controls: [BorderRegistry.Control] = []) -> [Line] {
        guard let rule = part.rule else {
            return [Line(need: .unreadable, text: part.page == nil ? L10n.Border.notCurated : text("fallback"))]
        }
        let back = controls.first { $0.country == part.country }
        let facts = Topic.allCases.compactMap { topic -> Line? in
            guard let fact = fact(topic, of: rule) else { return nil }
            if topic == .passport, fact.need == .notRequired, let back { return Line(need: .required, text: control(back)) }
            return line(topic, fact)
        }
        // A note of the rule itself stands alone, after the facts.
        return facts + (rule.notes ?? []).map { Line(need: .conditional, text: note($0)) }
    }

    /// The foot of a part: when its texts were read, or that this is long ago.
    static func foot(_ part: BorderCrossing.Part) -> String? {
        guard !part.isOld else { return text("foot.old") }
        guard let day = part.reviewed.flatMap(BorderCrossing.day) else { return nil }
        return String(format: text("foot.read"), day.formatted(date: .abbreviated, time: .omitted))
    }

    static func control(_ control: BorderRegistry.Control) -> String {
        let until = BorderCrossing.day(control.until)?.formatted(date: .abbreviated, time: .omitted) ?? control.until
        return String(format: text("controls"), OpenAIPConfig.countryName(for: control.country), until)
    }

    static func state(_ entry: BorderRegistry.Country) -> String {
        text(entry.state == "prohibited" ? "state.prohibited" : "state.advised")
    }

    /// For the head of the block: the longest notice either country asks for, "24 h", "2–48 h".
    static func leadTime(_ crossing: BorderCrossing) -> String? {
        crossing.parts.flatMap { [$0.rule?.notice, $0.rule?.people] }.compactMap { $0 }
            .filter { ($0.need == .required || $0.need == .conditional) && $0.hours != nil }
            .max { ($0.hours ?? 0) < ($1.hours ?? 0) }.flatMap(span).map { "\($0) h" }
    }

    // MARK: One fact

    private static func fact(_ topic: Topic, of rule: BorderRegistry.Rule) -> BorderRegistry.Fact? {
        switch topic {
        case .aerodrome: return rule.aerodrome
        case .entry: return rule.entry
        case .notice: return rule.notice
        case .people: return rule.people
        case .passport: return rule.passport
        case .permit: return rule.permit
        }
    }

    static func line(_ topic: Topic, _ fact: BorderRegistry.Fact) -> Line {
        let sentence: String?
        switch fact.need {
        case .unknown: sentence = String(format: text("unknown"), text("topic.\(topic.rawValue)"))
        case .disputed: sentence = String(format: text("disputed"), text("topic.\(topic.rawValue)"))
        case .unreadable: sentence = nil
        case .required, .conditional, .notRequired: sentence = self.sentence(topic, fact)
        }
        guard let sentence else {
            return Line(need: .unreadable, text: "\(text("topic.\(topic.rawValue)")): \(text("fallback"))")
        }
        return Line(need: fact.need, text: sentence, note: fact.note.map(note), links: fact.need == .disputed ? fact.texts ?? [] : [])
    }

    private static func sentence(_ topic: Topic, _ fact: BorderRegistry.Fact) -> String? {
        let maybe = fact.need == .conditional, none = fact.need == .notRequired
        switch topic {
        case .aerodrome:
            if none { return text("aerodrome.any") }
            switch (fact.kind, maybe) {
            case ("customs", false): return text("aerodrome.customs")
            case ("customs", true): return text("aerodrome.customsMaybe")
            case ("international", false): return text("aerodrome.international")
            case ("international", true): return text("aerodrome.internationalMaybe")
            case ("regulated", false): return text("aerodrome.regulated")
            default: return nil
            }
        case .entry:
            if none { return text("entry.none") }
            switch (fact.kind, maybe) {
            case ("borderPoint", false): return text("entry.required")
            case ("borderPoint", true): return text("entry.maybe")
            case ("approvedPort", true): return text("entry.approvedMaybe")
            default: return nil
            }
        case .notice:
            if none { return text("notice.none") }
            let known: Set = ["customs", "borderService", "police", "aerodrome", "authority", "flightPlan"]
            guard let to = fact.to, known.contains(to) else { return nil }
            return joined([text("notice.\(to)"), when(fact), maybe ? text("when.someCases") : nil])
        case .people:
            if none { return text("people.none") }
            if let form = fact.form, form != "GAR" { return nil }
            let known: Set = ["online", "email", "paper"]
            if let channel = fact.channel, !known.contains(channel) { return nil }
            return joined([text(maybe ? "people.maybe" : fact.form == "GAR" ? "people.gar" : "people.required"),
                           fact.channel.map { text("channel.\($0)") }, when(fact)])
        case .passport:
            if none { return text("passport.none") }
            switch (fact.who, maybe) {
            case ("all", false): return text("passport.checked")
            case ("notLocal", true): return text("passport.notLocal")
            case ("all", true): return text("passport.maybe")
            default: return nil
            }
        case .permit:
            if none { return text("permit.none") }
            if maybe { return text("permit.maybe") }
            return fact.days.map { String(format: text("permit.days"), "\($0)") } ?? text("permit.required")
        }
    }

    private static func joined(_ words: [String?]) -> String { words.compactMap { $0 }.joined(separator: ", ") }

    private static func span(_ fact: BorderRegistry.Fact) -> String? {
        fact.hours.map { hours in fact.hoursMax.map { "\(hours)–\($0)" } ?? "\(hours)" }
    }

    /// Hours counted from something this build doesn't know are left out: the page has them.
    private static func when(_ fact: BorderRegistry.Fact) -> String? {
        guard let span = span(fact) else { return nil }
        switch fact.counted {
        case "departure": return String(format: text("when.takeOff"), span)
        case "arrival": return String(format: text("when.landing"), span)
        default: return nil
        }
    }

    static func note(_ code: String) -> String { found("border.note.\(code)") ?? text("fallback") }

    static func text(_ key: String) -> String { found("border.\(key)") ?? "" }

    private static func found(_ key: String) -> String? {
        let value = Bundle.main.localizedString(forKey: key, value: nil, table: nil)
        return value == key ? nil : value
    }
}

// MARK: - The block

/// Both halves, each with its page and the day it was read. The tick is the block's head.
struct BorderBlockBody: View {
    let crossing: BorderCrossing
    var controls: [BorderRegistry.Control] = []
    let onOpen: (URL) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(crossing.parts.enumerated()), id: \.offset) { _, part in
                BorderPartView(part: part, controls: controls, onOpen: onOpen)
            }
            Text(L10n.Border.advisory)
                .scaledFont(size: 12, relativeTo: .caption)
                .foregroundColor(.dimText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct BorderPartView: View {
    let part: BorderCrossing.Part
    var controls: [BorderRegistry.Control] = []
    let onOpen: (URL) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(BorderWords.title(part))
                .scaledFont(size: 14, weight: .bold, relativeTo: .subheadline)
                .foregroundColor(.primaryText)
                .accessibilityAddTraits(.isHeader)
            if part.isOld { foot }
            ForEach(Array(BorderWords.lines(part, controls: controls).enumerated()), id: \.offset) { _, line in BorderLineView(line: line, onOpen: onOpen) }
            if !part.isOld { foot }
            if let page = part.page {
                ThreadLinkRow(link: ThreadTaskLink(label: page.name, url: page.url, purpose: L10n.Border.openOfficial)) { onOpen(page.url) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("border.\(part.direction == .leaving ? "leaving" : "arriving").\(part.country)")
    }

    @ViewBuilder private var foot: some View {
        if let words = BorderWords.foot(part) {
            Text(words)
                .scaledFont(size: 12, weight: part.isOld ? .semibold : .regular, relativeTo: .caption)
                .foregroundColor(part.isOld ? .aviationAmber : .dimText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct BorderLineView: View {
    let line: BorderWords.Line
    let onOpen: (URL) -> Void

    /// The shape says it, the colour repeats it.
    private var mark: (symbol: String, color: Color) {
        switch line.need {
        case .required: return ("exclamationmark.circle.fill", .aviationAmber)
        case .conditional: return ("exclamationmark.circle", .aviationAmber)
        case .notRequired: return ("checkmark.circle", .aviationGreen)
        case .unknown, .unreadable: return ("questionmark.circle", .aviationRed)
        case .disputed: return ("arrow.left.arrow.right.circle", .aviationRed)
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: mark.symbol)
                .scaledFont(size: 14, weight: .semibold, relativeTo: .footnote)
                .foregroundColor(mark.color)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(line.text)
                    .scaledFont(size: 14, relativeTo: .subheadline)
                    .foregroundColor(line.need == .notRequired ? .secondaryText : .primaryText)
                if let note = line.note {
                    Text(note)
                        .scaledFont(size: 12, relativeTo: .caption)
                        .foregroundColor(.secondaryText)
                }
                ForEach(line.links, id: \.url) { link in
                    ThreadLinkRow(link: ThreadTaskLink(label: link.name, url: link.url)) { onOpen(link.url) }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: line.links.isEmpty ? .combine : .contain)
    }
}

private struct BorderControlLine: View {
    let control: BorderRegistry.Control

    var body: some View {
        Label(BorderWords.control(control), systemImage: "person.text.rectangle")
            .scaledFont(size: 14, relativeTo: .subheadline)
            .foregroundColor(.primaryText)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("border.control.\(control.country)")
    }
}

// MARK: - Without a block

/// A flight between two EU countries in Schengen: no border block and nothing to tick, but a country's own rule, or the
/// passport checks one has brought back. (b4 A; "one line", 24 Dec 2026)
struct BorderLinesCard: View {
    let parts: [BorderCrossing.Part]
    let controls: [BorderRegistry.Control]
    let controlsPage: BorderRegistry.Link?
    let onOpen: (URL) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(BorderWords.text("lines.title"), systemImage: "globe.europe.africa")
                .scaledFont(size: 15, weight: .semibold, relativeTo: .headline)
                .foregroundColor(.primaryText)
                .accessibilityAddTraits(.isHeader)
            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in BorderPartView(part: part, onOpen: onOpen) }
            ForEach(controls, id: \.country) { BorderControlLine(control: $0) }
            if !controls.isEmpty, let page = controlsPage {
                ThreadLinkRow(link: ThreadTaskLink(label: page.name, url: page.url)) { onOpen(page.url) }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color.cardBackground))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("border.lines")
    }
}
