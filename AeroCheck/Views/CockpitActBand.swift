import SwiftUI
import UIKit
import os

// MARK: - The act band (6.2, the Cockpit's pages)
//
// What the pilot presses, in four fixed slots at the foot of the Cockpit, under every page: the same
// four frames whatever they hold, so the thumb learns the places once (AC 25-11B §6.2.1, the author's
// call of 3 Oct 2026). The page and the flight give the roles (`ActBandRoles`), never the frames
// (`ActBandLayout`):
//
//   CHECKLIST  S1 ENGINE START / SHUTDOWN in their phases, FREDA in cruise, else the check slot
//              S2 CHECK with the item, then ✓ DONE, NEXT, READY FOR LINE UP or END FLIGHT
//              S3 DEFER (dimmed when nothing can be deferred)   S4 More
//   MAP, ROUTE S1 the check slot   S2 START LEG, then MARK <wpt> with the leg timer (Routes, no route)
//              S3 Divert (amber while diverting)                S4 More
//   MAP and ROUTE, from the approach to the runway, and from circuit height:
//              S1 the check slot   S2 GO AROUND   S3 TOUCH-AND-GO   S4 More, Divert inside it
//
// Until 6.2 each page had a thumb bar of its own: the checklist's laid itself out again with the phase
// (CHECK at the right end, the phase's action, FREDA or the circuit buttons coming and going), the map's
// held the slot, MARK, Divert and More. The band is the frame's now, and what the map's bar owned (MARK's
// UNDO, the Divert sheet, the leg timer's actions, the routes) is `CockpitNavState`'s.

/// What one slot of the act band holds.
enum ActSlotRole: Equatable {
    /// The check slot (`CockpitCheckSlot`). On CHECKLIST its "open the list" brings the current item into
    /// view instead.
    case checkSlot
    case engineStart
    case engineShutdown
    /// FREDA, in cruise outside circuits (`FredaThumbButton`).
    case freda
    /// CHECK with the item; then ✓ DONE (a memory check), NEXT (READY FOR LINE UP out of the check before
    /// departure), END FLIGHT at the last one.
    case checklistPrimary
    /// NEW CIRCUIT, in NEXT's place at the end of a circuits flight's after landing check, on CHECKLIST and
    /// MAP: the check before departure next. The check slot beside it goes on to the parking check. (6.3.0)
    case newCircuit
    /// START LEG, then MARK <wpt> with the leg timer; dimmed once the route is flown.
    case mark
    /// No route: the way to one.
    case routes
    case goAround
    case touchAndGo
    /// DEFER: shown dimmed and disabled when there is nothing to defer (the check done, a memory check).
    case deferItem(enabled: Bool)
    /// Divert: amber while diverting, disabled with no route or with the route flown.
    case divert(enabled: Bool, diverting: Bool)
    /// More. `withDivert`: Divert is its first row, with a leg to fly, whatever S3 holds.
    case more(withDivert: Bool)
}

/// A slot that has just become MARK or Divert takes no tap for a moment. The last CHECK (or DEFER) of the climb,
/// cruise or descent check turns the page to MAP in the same frame, S2 from CHECK to MARK and S3 from DEFER to
/// Divert, under the thumb: a second tap (a bounce in turbulence, or one repeated because the first seemed lost)
/// marked the waypoint passed. Pure. (review UX11-10)
enum ActSlotTapGuard {
    /// How long the new role takes no tap.
    static let seconds: TimeInterval = 1.0

    /// Whether a slot going from `old` to `new` holds taps: it becomes MARK or Divert from another kind.
    static func holds(from old: ActSlotRole, to new: ActSlotRole) -> Bool {
        switch (old, new) {
        case (.mark, .mark), (.divert, .divert): return false
        case (_, .mark), (_, .divert): return true
        default: return false
        }
    }
}

/// The four roles for the page and the flight. Pure, so every combination is tested without a view.
enum ActBandRoles {
    /// `routeFlown`: every waypoint passed. `landingShown`: the landing check shown from circuit height
    /// (the flight cues). `canDefer`: an item to put off (the check open, not a memory check).
    /// `newCircuit`: the end of a circuits flight's after landing check (`AppState.offersNewCircuit`),
    /// where NEW CIRCUIT takes S2 on every page. (6.3.0)
    static func make(page: CockpitPage, phase: ChecklistPhase, hasRoute: Bool, routeFlown: Bool = false,
                     diverting: Bool = false, circuits: Bool = false, landingShown: Bool = false,
                     canDefer: Bool = true, newCircuit: Bool = false) -> [ActSlotRole] {
        var roles = pageRoles(page: page, phase: phase, hasRoute: hasRoute, routeFlown: routeFlown,
                              diverting: diverting, circuits: circuits, landingShown: landingShown,
                              canDefer: canDefer)
        if newCircuit { roles[1] = .newCircuit }
        return roles
    }

    private static func pageRoles(page: CockpitPage, phase: ChecklistPhase, hasRoute: Bool, routeFlown: Bool,
                                  diverting: Bool, circuits: Bool, landingShown: Bool,
                                  canDefer: Bool) -> [ActSlotRole] {
        let legToFly = hasRoute && !routeFlown
        switch page {
        case .checklist:
            return [checklistFirst(phase: phase, circuits: circuits), .checklistPrimary,
                    .deferItem(enabled: canDefer), .more(withDivert: legToFly)]
        case .map, .route:
            // ROUTE has MAP's roles: the legs to mark and divert from are on it. (6.2, ROUTE)
            // The destination is marked by the landing: from the approach on, the runway's buttons take
            // MARK's and Divert's places, and Divert goes into More. (6.1, mockup M3)
            if phase == .approach || phase == .landing || landingShown {
                return [.checkSlot, .goAround, .touchAndGo, .more(withDivert: legToFly)]
            }
            guard hasRoute else {
                return [.checkSlot, .routes, .divert(enabled: false, diverting: false), .more(withDivert: false)]
            }
            return [.checkSlot, .mark, .divert(enabled: legToFly, diverting: diverting), .more(withDivert: legToFly)]
        }
    }

    /// The roles for `page` as the flight and its plan stand: what the band draws, and what the replays read.
    @MainActor
    static func make(page: CockpitPage, appState: AppState, plans: FlightPlanManager) -> [ActSlotRole] {
        let plan = plans.activeFlightPlan
        return make(page: page, phase: appState.currentPhase, hasRoute: plan != nil,
                    routeFlown: plans.isFlightPlanCompleted, diverting: plan?.diversion != nil,
                    circuits: appState.isCircuitMode, landingShown: appState.landingCheckShown,
                    canDefer: !appState.currentCheckIsDone && !appState.currentCheckAwaitsConfirmation,
                    newCircuit: appState.offersNewCircuit)
    }

    /// The checklist's first slot: the phase's own action where it has one, FREDA in cruise, else the
    /// check slot (the plan's Q11).
    private static func checklistFirst(phase: ChecklistPhase, circuits: Bool) -> ActSlotRole {
        if phase.showsEngineStartButton { return .engineStart }
        if phase.showsEngineShutdownButton { return .engineShutdown }
        if phase == .cruise && !circuits { return .freda }
        return .checkSlot
    }
}

// MARK: - The four frames

/// The band's measures for a layout and a device: the room between the slots, a slot's height, and the
/// width of the narrow ones.
struct ActBandMetrics: Equatable {
    var spacing: CGFloat
    /// A slot's height.
    var height: CGFloat
    /// S3 and S4, in a row; S4 alone on the phone in portrait.
    var narrowWidth: CGFloat
    /// The phone on its side: two by two at the foot of its column, S1 and S2 over S3 and S4, the four
    /// as wide. (6.2, PR 5)
    var isGrid: Bool
    /// The phone in portrait: a row one line tall, S1, S2 and S3 as wide and More alone narrow (6.2.0).
    var isOneLine = false

    static func make(layout: CockpitLayout, scale: CockpitScale = .current,
                     language: String = AppLanguage.current) -> ActBandMetrics {
        let grid = layout == .columns
        if scale == .phone && layout == .narrow {
            return ActBandMetrics(spacing: 6, height: phoneLineHeight, narrowWidth: phoneMoreWidth(),
                                  isGrid: false, isOneLine: true)
        }
        return ActBandMetrics(spacing: CockpitType.size(kneeboard: 12, phone: 6, scale: scale),
                              height: grid ? gridSlotHeight : CockpitType.size(kneeboard: 104, phone: 92, scale: scale),
                              narrowWidth: narrowWidth(scale: scale, language: language), isGrid: grid)
    }

    /// The Companion iPhone's band, under NAV: as the phone's was until 6.2.0, 92 pt tall with S3 and S4
    /// narrow, where MARK shows the waypoint and the leg's time the Cockpit's read band and ROUTE show.
    static func companion(scale: CockpitScale = .current, language: String = AppLanguage.current) -> ActBandMetrics {
        ActBandMetrics(spacing: CockpitType.size(kneeboard: 12, phone: 6, scale: scale),
                       height: CockpitType.size(kneeboard: 104, phone: 92, scale: scale),
                       narrowWidth: narrowWidth(scale: scale, language: language), isGrid: false)
    }

    /// The phone in portrait: a slot one line of words tall (`ActFace.phoneLine`), the 15 mm thumb target's
    /// 92 pt given back to the page. The author, device check 11 Oct: "one line per button, since vertical
    /// space is critical on iPhone", as the ROUTE mockup (option A) drew the band. Above the 44 pt touch
    /// target; the slots' words at 20 pt where they fit. (6.2.0)
    static let phoneLineHeight: CGFloat = 56

    /// More, the phone's S4 in portrait: "More", "Plus" or "Mehr" at the slots' 20 pt, 6 pt clear of its frame
    /// each side (at the narrow padding's 3 "More" touched it), between 56 and 64 pt. What it leaves goes
    /// to S1, S2 and S3, which hold the long words: the check's name, GO AROUND, TOUCH-AND-GO. Measured
    /// once.
    static func phoneMoreWidth() -> CGFloat {
        if let cached = measured.withLock({ $0[.phoneMore] }) { return cached }
        let widest = AppLanguage.shipped.map { textWidth(localizedString(key: "nav.more", language: $0), size: ActFace.phoneLineSize) }
            .max() ?? 0
        let width = min(max((widest + 2 * 6).rounded(.up), 56), 64)
        measured.withLock { $0[.phoneMore] = width }
        return width
    }

    /// The phone on its side: a slot 76 pt tall, the author's answer to the plan's Q2 (with one header row,
    /// the strip's values at 28 pt and the next and NOW lines merged under 400 pt, the column holds in an
    /// iPhone 17e's 370 pt). At the portrait's 92 the grid alone took half of it.
    static let gridSlotHeight: CGFloat = 76

    /// The band's height: one row of slots, or two and the room between them.
    var bandHeight: CGFloat { isGrid ? 2 * height + spacing : height }

    /// The narrow slots' text, from their edges: what a word has, less this on each side.
    static func narrowPadding(_ scale: CockpitScale = .current) -> CGFloat {
        CockpitType.size(kneeboard: 12, phone: 3, scale: scale)
    }

    /// How wide S3 and S4 are: the widest word either can ever carry in the app's language, at the
    /// in-flight label size (DEFER, Divert, More, TOUCH-AND-GO on two lines), with its padding. Kept
    /// between 120 and 150 pt on the iPad and 72 and 80 on the Companion iPhone, where S1 and S2 need the
    /// rest. The Cockpit's phone in portrait has its own since 6.2.0 (`phoneMoreWidth`).
    /// Measured once a device and language: the frames never follow the words on screen. Until 6.5.0 the
    /// widest of every language: German's "Ausweichen" would have taken 9 pt from S1 and S2 in English and
    /// in French.
    static func narrowWidth(scale: CockpitScale, language: String = AppLanguage.current) -> CGFloat {
        let key: Measure = scale == .phone ? .phoneNarrow(language) : .kneeboardNarrow(language)
        if let cached = measured.withLock({ $0[key] }) { return cached }
        let widest = narrowTemplates(language: language, scale: scale)
            .map { textWidth($0, size: CockpitType.label(for: scale)) }.max() ?? 0
        let bounds: ClosedRange<CGFloat> = scale == .phone ? 72...80 : 120...150
        let width = min(max((widest + 2 * narrowPadding(scale)).rounded(.up), bounds.lowerBound), bounds.upperBound)
        measured.withLock { $0[key] = width }
        return width
    }

    /// Every line the narrow slots can show in `language`, each word as `ActNarrowLabel` sets it on `scale`.
    static func narrowTemplates(language: String, scale: CockpitScale) -> [String] {
        let touchAndGo = localizedString(key: "checklist.touchAndGo", language: language, defaultValue: "TOUCH-AND-GO")
        return ["cockpit.defer", "act.divert", "nav.more"]
            .flatMap { ActNarrowLabel.block(localizedString(key: $0, language: language), scale: scale).text.components(separatedBy: "\n") }
            + ActBandText.twoLines(touchAndGo).components(separatedBy: "\n")
    }

    /// `text` set in B612 Bold at `size`, as the slots set it.
    static func textWidth(_ text: String, size: CGFloat) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: UIFont.aero(size: size, weight: .bold)]).width
    }

    private enum Measure: Hashable { case kneeboardNarrow(String), phoneNarrow(String), phoneMore }
    private static let measured = OSAllocatedUnfairLock<[Measure: CGFloat]>(initialState: [:])
}

/// The four slots, left to right: S1 and S2 share what S3 and S4 leave. On a phone in portrait, one line
/// tall: S1, S2 and S3 share what More leaves. On a phone on its side, two by
/// two: S1 and S2 over S3 and S4, each half the column. From the row's width and the device's measures
/// alone, never from what the slots hold, so a role changing (CHECK becoming NEXT, MARK giving way to GO
/// AROUND) moves nothing.
struct ActBandLayout: Layout {
    var metrics: ActBandMetrics
    /// Each slot as laid out (its index, its frame in the band): for the tests.
    var onPlace: ((Int, CGRect) -> Void)? = nil

    static func frames(width: CGFloat, metrics m: ActBandMetrics) -> [CGRect] {
        if m.isGrid {
            let half = max(0, (width - m.spacing) / 2)
            let below = m.height + m.spacing
            return [CGRect(x: 0, y: 0, width: half, height: m.height),
                    CGRect(x: half + m.spacing, y: 0, width: half, height: m.height),
                    CGRect(x: 0, y: below, width: half, height: m.height),
                    CGRect(x: half + m.spacing, y: below, width: half, height: m.height)]
        }
        if m.isOneLine {
            // S1, S2 and S3 as wide, More narrow at the right end.
            let narrow = min(m.narrowWidth, max(0, width / 4))
            let wide = max(0, (width - narrow - 3 * m.spacing) / 3)
            return (0..<3).map { CGRect(x: CGFloat($0) * (wide + m.spacing), y: 0, width: wide, height: m.height) }
                + [CGRect(x: 3 * (wide + m.spacing), y: 0, width: narrow, height: m.height)]
        }
        let narrow = min(m.narrowWidth, max(0, width / 4))
        let wide = max(0, (width - 2 * narrow - 3 * m.spacing) / 2)
        let x = 2 * (wide + m.spacing)
        return [CGRect(x: 0, y: 0, width: wide, height: m.height),
                CGRect(x: wide + m.spacing, y: 0, width: wide, height: m.height),
                CGRect(x: x, y: 0, width: narrow, height: m.height),
                CGRect(x: x + narrow + m.spacing, y: 0, width: narrow, height: m.height)]
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil }
            ?? 4 * metrics.narrowWidth + 3 * metrics.spacing
        return CGSize(width: width, height: metrics.bandHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = Self.frames(width: bounds.width, metrics: metrics)
        for (index, subview) in subviews.enumerated() where frames.indices.contains(index) {
            let frame = frames[index]
            let size = ProposedViewSize(frame.size)
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          anchor: .topLeading, proposal: size)
            if let onPlace {
                let placed = subview.dimensions(in: size)
                onPlace(index, CGRect(origin: frame.origin, size: CGSize(width: placed.width, height: placed.height)))
            }
        }
    }
}

/// Words set for a narrow slot.
enum ActBandText {
    /// `text` on two lines, broken at the hyphen, the space or the soft hyphen nearest its middle: "TOUCH-"
    /// over "AND-GO", "POSÉ-" over "DÉCOLLÉ", "GO" over "AROUND", "AUF-" over "SCHIEBEN". A hyphen stays on
    /// the first line, a space goes, a soft hyphen shows as a hyphen. One line when there is nowhere to break.
    static func twoLines(_ text: String) -> String {
        let characters = Array(text)
        let middle = Double(characters.count) / 2
        let breaks = characters.indices.filter { ["-", " ", softHyphen].contains(characters[$0]) }
        guard let at = breaks.min(by: { abs(Double($0) + 0.5 - middle) < abs(Double($1) + 0.5 - middle) }),
              at > 0, at < characters.count - 1 else { return text }
        let first = characters[at] == softHyphen ? String(characters[..<at]) + "-"
                                                 : String(characters[...at]).trimmingCharacters(in: .whitespaces)
        let second = String(characters[(at + 1)...]).trimmingCharacters(in: .whitespaces)
        return "\(first)\n\(second)"
    }

    /// Where a word too long for a narrow slot may break, written into the catalog (U+00AD): German's DEFER,
    /// "AUF\u{AD}SCHIEBEN". Nothing shows on one line. (6.5.0)
    static let softHyphen: Character = "\u{AD}"
}

// MARK: - Words set in a slot, on the phone

/// One block of a slot's words on the phone (the check, the item, the waypoint, the leg time): what it
/// says, how it is set, and how far it may go.
struct ActFaceBlock: Hashable {
    var text: String
    var size: CGFloat
    var bold = true
    var monospaced = false
    /// The most lines it may take.
    var maxLines = 2
    /// The smallest size it is set at, unless one of its words alone is wider than the slot: the
    /// in-flight label size, or `size` where that is smaller.
    var floor: CGFloat = CockpitType.label(for: .phone)
    /// The words it keeps room for, where they are wider than `text`: a value at its widest ("FREDA in 10
    /// min", "0:00"), so the value ticking never moves a line.
    var room: String? = nil
    var color: Color? = nil
    var opacity: Double = 1
    /// Smaller on fewer lines rather than larger on more, as long as it stays at four fifths of its size
    /// and at its floor: the iPad's check name, "CRUISE CHECK" on one line at 21 pt rather than two at 25;
    /// but "MARQUER" over "LSGC" at 30 rather than one line at 20.
    var prefersFewerLines = false
    /// The room an icon takes beside the block's lines (the iPad's ✓ beside "CLIMB CHECK DONE"): its
    /// lines are that much narrower.
    var indent: CGFloat = 0

    var effectiveFloor: CGFloat { min(floor, size) }
}

/// How the phone's act band sets its words: since 6.2.0 one line in slots of about 95 × 56 pt
/// (`phoneLine`), the Companion iPhone's MARK in about 100 × 92. Each block on lines of its
/// own, broken between words and never inside one: a no-break space keeps a number with its noun ("2
/// éléments"), a French colon stays with its word, and a separator ("·", "-") is never at either end of
/// a line: where the words break at it, the break takes its place. A block takes another line before it
/// gets smaller; the blocks shrink, the largest first, as far as the slot's height asks, down to the
/// in-flight label size; under it only where a single word is wider than the slot, and then as large as
/// that word fits. Nothing is cut. Pure, so every role's words are tested in both languages at every
/// phone's width. Until 6.2 each face left this to SwiftUI: "LSGC ·" over "1:42", "2" over "éléments",
/// "SAIGNELÉGI" over "ER", "DÉ…". (6.2)
enum ActFace {
    /// A block as set: its lines, the lines its room takes, its size.
    struct Setting: Equatable {
        var lines: [String]
        var roomLines: [String]
        var size: CGFloat
    }

    /// Words that only separate others: never at either end of a line.
    static let separators: Set<Character> = ["·", "-", "–", "—", "|", "/"]
    /// What French sets after a space and keeps with the word before it.
    static let trailingPunctuation: Set<Character> = [":", ";", "!", "?"]
    /// The words' inset from the edges of S1 and S2 on the phone: 5 pt clear of the check slot's 3 pt
    /// amber border. S3 and S4 keep `ActBandMetrics.narrowPadding()`, where "Dérouter" needs the room.
    static let inset: CGFloat = 8

    /// The words' size on the phone's band: the rows' 20 pt, as large as the ROUTE mockup (option A) set
    /// them. (6.2.0)
    static let phoneLineSize: CGFloat = 20

    /// A slot's words on the phone, on one line: at `phoneLineSize` where they fit, as large as the slot's
    /// width allows where they don't ("ATTERRISSAGE", "REMISE DE GAZ"), never broken or cut. The author,
    /// device check 11 Oct: one line per button, since vertical space is critical on iPhone; until then
    /// a slot took up to four lines in 92 pt. The floor is the label size, so the tests know the words that
    /// go under it are the ones wider than the slot at it. (6.2.0)
    static func phoneLine(_ text: String) -> ActFaceBlock {
        ActFaceBlock(text: text.replacingOccurrences(of: "\n", with: " "), size: phoneLineSize, maxLines: 1,
                     floor: CockpitType.label(for: .phone))
    }

    /// `blocks`, one under the other, `spacing` apart, in `width` × `height`.
    static func set(_ blocks: [ActFaceBlock], width: CGFloat, height: CGFloat, spacing: CGFloat) -> [Setting] {
        let key = Key(blocks: blocks.map { SizingKey($0) }, width: width, height: height, spacing: spacing)
        let sizes = cache.withLock { $0[key] } ?? {
            let sizes = fittedSizes(blocks, width: width, height: height, spacing: spacing)
            cache.withLock { cache in
                if cache.count > 512 { cache.removeAll() }
                cache[key] = sizes
            }
            return sizes
        }()
        return zip(blocks, sizes).map { block, size in
            Setting(lines: lines(block.text, size: size, block: block, width: width - block.indent),
                    roomLines: lines(block.room ?? block.text, size: size, block: block, width: width - block.indent),
                    size: size)
        }
    }

    /// `text` on lines no wider than `width` at `size`, broken between words; "\n" breaks too.
    static func lines(_ text: String, size: CGFloat, block: ActFaceBlock, width: CGFloat) -> [String] {
        var lines: [String] = []
        for paragraph in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = ""
            var separator: String?
            for word in words(paragraph) {
                if word.isSeparator {
                    // Kept between two words of a line, dropped where the line breaks.
                    if !line.isEmpty { separator = word.text }
                    continue
                }
                let joined = [line, separator, word.text].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
                if line.isEmpty || self.width(joined, size: size, block: block) <= width {
                    line = joined
                } else {
                    lines.append(line)
                    line = word.text
                }
                separator = nil
            }
            lines.append(line)
        }
        return lines
    }

    static func width(_ text: String, size: CGFloat, block: ActFaceBlock) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font(size: size, block: block)]).width
    }

    static func lineHeight(size: CGFloat, block: ActFaceBlock) -> CGFloat {
        font(size: size, block: block).lineHeight
    }

    private static func font(size: CGFloat, block: ActFaceBlock) -> UIFont {
        UIFont.aero(size: size, weight: block.bold ? .bold : .regular, monospaced: block.monospaced)
    }

    /// The runs of a text that a line never breaks, separators aside ("2 éléments", "SUIVANT :").
    static func unbreakable(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .flatMap { words($0).filter { !$0.isSeparator }.map(\.text) }
    }

    private struct Word {
        var text: String
        var isSeparator: Bool
    }

    /// The words of a paragraph, as a line keeps them together: split at the spaces (not the no-break
    /// ones), a French colon joined to the word before it.
    private static func words(_ paragraph: Substring) -> [Word] {
        var words: [Word] = []
        for part in paragraph.split(separator: " ") {
            let text = String(part)
            if text.allSatisfy({ trailingPunctuation.contains($0) }), let last = words.last, !last.isSeparator {
                words[words.count - 1].text += "\u{00A0}" + text
            } else {
                words.append(Word(text: text, isSeparator: text.allSatisfy { separators.contains($0) }))
            }
        }
        return words
    }

    /// Each block's size: every way of giving the blocks their lines (one up to their most) is set, and
    /// the best kept: the least under a floor (the most, then all), the fewest lines where a block prefers
    /// them, then the least shrunk, the largest, the fewest lines.
    private static func fittedSizes(_ blocks: [ActFaceBlock], width: CGFloat, height: CGFloat,
                                    spacing: CGFloat) -> [CGFloat] {
        let texts = blocks.map { $0.room ?? $0.text }
        let choices = blocks.indices.map { i -> [Int] in
            let paragraphs = texts[i].split(separator: "\n", omittingEmptySubsequences: false).count
            return Array(paragraphs...max(paragraphs, blocks[i].maxLines))
        }
        var best: (score: [CGFloat], sizes: [CGFloat])?
        for counts in combinations(choices) {
            var sizes = blocks.indices.map {
                largestSize(blocks[$0], text: texts[$0], lines: counts[$0], width: width - blocks[$0].indent)
            }
            func lineCount(_ i: Int) -> Int {
                lines(texts[i], size: sizes[i], block: blocks[i], width: width - blocks[i].indent).count
            }
            var lineCounts = blocks.indices.map(lineCount)
            func setHeight() -> CGFloat {
                blocks.indices.reduce(spacing * CGFloat(max(0, blocks.count - 1))) { total, i in
                    total + CGFloat(lineCounts[i]) * lineHeight(size: sizes[i], block: blocks[i])
                }
            }
            // Too tall: the largest block above its floor gives a quarter point, then, all at their floors,
            // every block does.
            var steps = 0
            while setHeight() > height + 0.01, steps < 400 {
                steps += 1
                let above = blocks.indices.filter { sizes[$0] > blocks[$0].effectiveFloor + 0.001 }
                if let i = above.max(by: { sizes[$0] < sizes[$1] || (sizes[$0] == sizes[$1] && $0 < $1) }) {
                    sizes[i] = max(blocks[i].effectiveFloor, sizes[i] - 0.25)
                    lineCounts[i] = lineCount(i)
                } else {
                    sizes = sizes.map { max(1, $0 - 0.25) }
                    lineCounts = blocks.indices.map(lineCount)
                }
            }
            let under = blocks.indices.map { max(0, blocks[$0].effectiveFloor - sizes[$0]) }
            let shrunk = blocks.indices.map { sizes[$0] / blocks[$0].size }.min() ?? 1
            // A block preferring fewer lines counts its lines where it keeps four fifths of its size, more
            // than it can take where it doesn't.
            let fewer = blocks.indices.filter { blocks[$0].prefersFewerLines }.reduce(0) { total, i in
                total + (sizes[i] >= 0.8 * blocks[i].size - 0.001 ? lineCounts[i] : blocks[i].maxLines + 1)
            }
            let score = [-(under.max() ?? 0), -under.reduce(0, +), -CGFloat(fewer), shrunk, sizes.reduce(0, +),
                         -CGFloat(lineCounts.reduce(0, +))]
            if let current = best, !better(score, than: current.score) { continue }
            best = (score, sizes)
        }
        return best?.sizes ?? blocks.map(\.size)
    }

    /// `a` before `b`, comparing in order, a hair counting as equal.
    private static func better(_ a: [CGFloat], than b: [CGFloat]) -> Bool {
        for (x, y) in zip(a, b) where abs(x - y) > 0.0001 { return x > y }
        return false
    }

    /// The largest size, up to the block's, at which `text` takes at most `lines` lines with none wider
    /// than `width`; a quarter point at a time.
    private static func largestSize(_ block: ActFaceBlock, text: String, lines count: Int, width: CGFloat) -> CGFloat {
        func fits(_ size: CGFloat) -> Bool {
            let set = lines(text, size: size, block: block, width: width)
            return set.count <= count && set.allSatisfy { self.width($0, size: size, block: block) <= width }
        }
        if fits(block.size) { return block.size }
        // On the quarter-point grid, so a size that fits exactly (the floor) is found, not a hair under.
        var low = 4, high = Int((block.size * 4).rounded(.down))
        if fits(CGFloat(high) / 4) { return CGFloat(high) / 4 }
        if !fits(CGFloat(low) / 4) { return CGFloat(low) / 4 }
        while high - low > 1 {
            let middle = (low + high) / 2
            if fits(CGFloat(middle) / 4) { low = middle } else { high = middle }
        }
        return CGFloat(low) / 4
    }

    /// Every pick of one value from each list.
    private static func combinations(_ lists: [[Int]]) -> [[Int]] {
        lists.reduce([[]]) { partial, list in partial.flatMap { prefix in list.map { prefix + [$0] } } }
    }

    /// What a block's size depends on: its words for the room, its face, its limits; not its colour.
    private struct SizingKey: Hashable {
        let text: String, size: CGFloat, bold: Bool, monospaced: Bool, maxLines: Int, floor: CGFloat
        let prefersFewerLines: Bool, indent: CGFloat
        init(_ block: ActFaceBlock) {
            text = block.room ?? block.text
            size = block.size; bold = block.bold; monospaced = block.monospaced
            maxLines = block.maxLines; floor = block.effectiveFloor; prefersFewerLines = block.prefersFewerLines
            indent = block.indent
        }
    }

    private struct Key: Hashable {
        let blocks: [SizingKey]
        let width: CGFloat, height: CGFloat, spacing: CGFloat
    }

    /// The sizes, once a slot and its words: MARK's face is set again every second.
    private static let cache = OSAllocatedUnfairLock<[Key: [CGFloat]]>(initialState: [:])
}

/// A slot's words, as `ActFace` sets them in the room the slot leaves: each line a text of its own, so
/// nothing on screen wraps, shrinks or is cut but as set. VoiceOver reads the words once, whole. Fills the
/// slot; the slot's padding is its inset. `icon`: the iPad's, beside the first block (✓ beside "CLIMB
/// CHECK DONE", the pin beside "MARK LSGC"), as the iPad's buttons have always shown it; left out where
/// its room alone would set the words smaller.
struct ActFaceText: View {
    let blocks: [ActFaceBlock]
    var spacing: CGFloat = 2
    var alignment: HorizontalAlignment = .center
    /// Kept clear above and below, inside the slot: its border's width. B612's line keeps room above its
    /// capitals for the accents, so they sit further in. With 2 pt between blocks, four lines at 17 pt
    /// fit the phone's 92 pt.
    var verticalInset: CGFloat = 3
    var icon: String? = nil
    /// The icon's point size, and the room after it.
    var iconSize: CGFloat = 0
    var iconSpacing: CGFloat = 10

    var body: some View {
        GeometryReader { proxy in
            let height = max(0, proxy.size.height - 2 * verticalInset)
            let placed = ActFace.besideIcon(blocks, icon: icon, iconSize: iconSize, iconSpacing: iconSpacing,
                                            width: proxy.size.width, height: height, spacing: spacing)
            let settings = ActFace.set(placed.blocks, width: proxy.size.width, height: height, spacing: spacing)
            VStack(alignment: alignment, spacing: spacing) {
                ForEach(Array(zip(placed.blocks, settings).enumerated()), id: \.offset) { index, pair in
                    if index == 0, placed.showsIcon, let icon {
                        HStack(spacing: iconSpacing) {
                            Image(systemName: icon).font(.aero(size: iconSize, weight: .bold))
                            block(pair.0, pair.1)
                        }
                    } else {
                        block(pair.0, pair.1)
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height,
                   alignment: Alignment(horizontal: alignment, vertical: .center))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: spokenText))
    }

    private var spokenText: String {
        blocks.map { $0.text.replacingOccurrences(of: "\n", with: " ") }.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    @ViewBuilder
    private func block(_ block: ActFaceBlock, _ setting: ActFace.Setting) -> some View {
        let lines = ZStack(alignment: Alignment(horizontal: alignment, vertical: .top)) {
            column(setting.roomLines, block, setting.size).hidden()
            column(setting.lines, block, setting.size)
        }
        .opacity(block.opacity)
        if let color = block.color {
            lines.foregroundColor(color)
        } else {
            lines
        }
    }

    private func column(_ lines: [String], _ block: ActFaceBlock, _ size: CGFloat) -> some View {
        VStack(alignment: alignment, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(verbatim: line)
                    .font(.aero(size: size, weight: block.bold ? .bold : .regular,
                                design: block.monospaced ? .monospaced : nil))
                    .lineLimit(1)
                    // Set to fit already: this only takes up a rounding.
                    .minimumScaleFactor(0.9)
            }
        }
    }
}

extension ActFace {
    /// `blocks` with the first indented by the icon beside it, or as they are where the icon's room alone
    /// would set them smaller than without it.
    static func besideIcon(_ blocks: [ActFaceBlock], icon: String?, iconSize: CGFloat, iconSpacing: CGFloat,
                           width: CGFloat, height: CGFloat, spacing: CGFloat) -> (showsIcon: Bool, blocks: [ActFaceBlock]) {
        guard let icon, !blocks.isEmpty else { return (false, blocks) }
        var indented = blocks
        indented[0].indent = iconWidth(icon, size: iconSize) + iconSpacing
        func shortfall(_ blocks: [ActFaceBlock]) -> CGFloat {
            zip(blocks, set(blocks, width: width, height: height, spacing: spacing))
                .reduce(0) { $0 + max(0, $1.0.effectiveFloor - $1.1.size) }
        }
        return shortfall(indented) > shortfall(blocks) + 0.01 ? (false, blocks) : (true, indented)
    }

    /// An SF Symbol's width at `size`, and a little to be safe.
    static func iconWidth(_ name: String, size: CGFloat) -> CGFloat {
        let symbol = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .bold))
        return (symbol?.size.width ?? size) + 2
    }
}

// MARK: - What the band owns

/// What the map's thumb bar owned and the band does now, for every page: the last MARK or leg-timer
/// reset offered back, the Divert sheet, the routes, the request a tap in the band sends to a page (the
/// checklist's current item into view), and the leg ROUTE asked MAP to show. The Cockpit's, put in the
/// environment by `FlightView`; Plan › Map has none.
@MainActor
@Observable
final class CockpitNavState {
    /// The last MARK or leg-timer reset, offered back for a few seconds (MAP's status slot,
    /// `AutoMarkUndoToast`). (v6.0 · C2)
    var undoOffer: NavUndoOffer?
    /// When the band last offered an undo, kept after the offer goes: an older offer never comes back
    /// (`UndoOfferRule`). (6.2)
    private(set) var lastOfferAt: Date?
    /// The Divert sheet, and the field it opens on when reached from an airport callout. (v5.1)
    var showDivert = false
    var divertPreselect: String?
    /// The routes, as a cover (FlightPlanningView).
    var showRoutes = false
    /// Bumped by the check slot on CHECKLIST: the list brings the current item into view.
    var checklistScrollRequest = 0
    /// A leg tapped on ROUTE: MAP shows it framed (the waypoint before it and its own), with "Back to
    /// aircraft" and the leg's DIRECT or RESUME LEG, until the pilot goes back to the aircraft or leaves
    /// MAP. The index of the waypoint the leg arrives at; 0, the departure's row, is the first leg. (6.2,
    /// ROUTE, the plan's Q7)
    var framedLeg: Int?
    /// The list a phone's ROUTE shows: LEGS, unless the read band's NOW line opened it on RADIO; back to
    /// LEGS whenever the page leaves ROUTE (`RouteListSwitch`). (6.2.0)
    var routeList: RouteList = .legs

    /// MARK: the waypoint flown to is passed now, the next leg's timer starts, and the mark is offered
    /// back.
    func markWaypoint(in manager: FlightPlanManager, animated: Bool = true) {
        guard let plan = manager.activeFlightPlan, plan.currentWaypointIndex < plan.waypoints.count else { return }
        let index = plan.currentWaypointIndex
        let timer = manager.legTimerSnapshot
        manager.markWaypoint()
        guard let timer else { return }
        let name = plan.waypoints[index].name.isEmpty ? "WPT \(index + 1)" : plan.waypoints[index].name
        offerUndo(L10n.Nav.markedAt(name, FlightClock.now.formatted(date: .omitted, time: .shortened)),
                  in: manager, animated: animated) {
            manager.undoMark(ofWaypointAt: index, timer: timer)
        }
    }

    /// The leg timer back to zero, offered back.
    func resetLegTimer(in manager: FlightPlanManager, animated: Bool = true) {
        guard let timer = manager.legTimerSnapshot else { return }
        manager.resetChronometer()
        offerUndo(L10n.Nav.legTimerReset, in: manager, animated: animated) { manager.restoreLegTimer(timer) }
    }

    /// A mis-tap in turbulence is taken back with one tap, for a few seconds. One undo at a time: this one
    /// is newer than a waypoint the flight marked on its own. Outlined: what the app did by itself (the
    /// radio's switch at a latest point, 6.4.3).
    func offerUndo(_ message: String, in manager: FlightPlanManager, style: NavUndoToast.Style = .filled,
                   animated: Bool = true, undo: @escaping () -> Void) {
        manager.dismissAutoMarkNotice()
        let offer = NavUndoOffer(message: message, style: style, undo: undo)
        lastOfferAt = offer.madeAt
        withAnimation(animated ? .easeOut(duration: 0.2) : nil) {
            undoOffer = offer
        }
    }

    func openDivert(_ ident: String?) {
        divertPreselect = ident
        showDivert = true
    }

    func scrollChecklistToCurrentItem() {
        checklistScrollRequest &+= 1
    }

    /// The leg arriving at `index`, for MAP to frame; the page switch is the caller's.
    func showLeg(_ index: Int) {
        framedLeg = index
    }

    /// Back to the aircraft: the leg no longer framed.
    func endLegFraming() {
        framedLeg = nil
    }
}

/// What the band's buttons do that only `FlightView` can: its checklist's actions, its alerts, its
/// pages. The values are what it alone knows (the pulses).
struct CockpitActions {
    var check: () -> Void = {}
    var next: () -> Void = {}
    var memoryDone: () -> Void = {}
    var endFlight: () -> Void = {}
    var engineStart: () -> Void = {}
    var engineStartUpdate: () -> Void = {}
    var engineShutdown: () -> Void = {}
    var engineShutdownUpdate: () -> Void = {}
    /// NEW CIRCUIT: the check before departure, on a new lap. (6.3.0)
    var newCircuit: () -> Void = {}
    /// The CHECKLIST page, as a tap on the picker picks it.
    var showChecklist: () -> Void = {}
    /// The MAP page.
    var showMap: () -> Void = {}
    /// The ROUTE page: More's legs and frequencies. (6.2, ROUTE)
    var showRoute: () -> Void = {}
    /// The V-SPEEDS drawer: More's, on the phone, whose picker has no room left for its chip. (6.2, Q8)
    var showVSpeeds: () -> Void = {}
    /// The deferred list: More's, on MAP and ROUTE, whose picker row lost its chip. (6.2)
    var showDeferred: () -> Void = {}
    /// ENGINE START or SHUTDOWN pulses: the list is done, the action is still to press.
    var pulseAction = false
    /// NEXT pulses: the check done, its action recorded.
    var nextReady = false
}

/// The height of the act band's slot a button is in: 76 pt in the phone's grid on its side. Nil outside
/// the band (the Companion, the event cards), where a button keeps the thumb's height. (6.2, PR 5)
private struct ActSlotHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    var actSlotHeight: CGFloat? {
        get { self[ActSlotHeightKey.self] }
        set { self[ActSlotHeightKey.self] = newValue }
    }
}

// MARK: - The band

/// The four slots under the page, in the frame's place: across the iPad and the phone in portrait, two by
/// two at the foot of the phone's column on its side. The Divert sheet and the routes hang here, so they stay
/// up whichever page shows.
struct CockpitActBand: View {
    let page: CockpitPage
    let layout: CockpitLayout
    let actions: CockpitActions
    /// The device's measures; the tests lay the phone's out on an iPad.
    var scale: CockpitScale = .current
    /// For the tests: each slot as laid out.
    var onPlace: ((Int, CGRect) -> Void)? = nil

    @Environment(AppState.self) private var appState
    @Environment(\.cockpitTheme) private var theme
    @EnvironmentObject private var flightPlanManager: FlightPlanManager

    var body: some View {
        let metrics = ActBandMetrics.make(layout: layout, scale: scale)
        let roles = self.roles
        ActBandLayout(metrics: metrics, onPlace: onPlace) {
            ActSlotView(role: roles[0], page: page, grid: metrics.isGrid, actions: actions)
            ActSlotView(role: roles[1], page: page, grid: metrics.isGrid, actions: actions)
            ActSlotView(role: roles[2], page: page, grid: metrics.isGrid, actions: actions)
            ActSlotView(role: roles[3], page: page, grid: metrics.isGrid, actions: actions)
        }
        // Every slot's button as tall as its frame: 76 pt in the grid, the thumb's elsewhere.
        .environment(\.actSlotHeight, metrics.height)
        .padding(.horizontal, layout == .wide ? 16 : 12)
        .padding(.top, layout == .columns ? Self.columnTopPadding : layout == .wide ? 12 : 10)
        .padding(.bottom, layout == .columns ? Self.columnBottomPadding : layout == .wide ? 12 : 10)
        .background { if layout != .columns { theme.panel.ignoresSafeArea(edges: .bottom) } }
        .overlay(alignment: .top) {
            if layout != .columns { Rectangle().fill(theme.panelStroke).frame(height: 1) }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: appState.getHighlightedItem(for: appState.currentPhase))
        .modifier(ActBandPresentations())
        .marksTheActBand()
    }

    /// Above the grid at the column's foot, and below it, over the home indicator's own 20 pt: the
    /// column has no point to spare on a 6.1" phone. (6.2, PR 5)
    static let columnTopPadding: CGFloat = 4
    static let columnBottomPadding: CGFloat = 2

    private var roles: [ActSlotRole] {
        ActBandRoles.make(page: page, appState: appState, plans: flightPlanManager)
    }
}

/// A sheet as tall as the page on an iPad, where the system can (iOS 18): at the in-flight sizes the default one
/// showed four fields to divert to.
private struct TallSheet: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) { content.presentationSizing(.page) } else { content }
    }
}

/// The Divert sheet and the routes' cover, on the band rather than on `FlightView.body`, which is as long
/// as the compiler of the CodeQL job allows.
private struct ActBandPresentations: ViewModifier {
    @Environment(CockpitNavState.self) private var navState
    @Environment(AppState.self) private var appState
    @Environment(\.cockpitTheme) private var theme
    @EnvironmentObject private var flightPlanManager: FlightPlanManager
    @EnvironmentObject private var airportDataService: AirportDataService
    @EnvironmentObject private var locationManager: LocationManager
    @EnvironmentObject private var aircraftDataService: AircraftDataService
    @EnvironmentObject private var openAIPDataService: OpenAIPDataService
    @EnvironmentObject private var threadManager: FlightThreadManager

    func body(content: Content) -> some View {
        @Bindable var navState = navState
        content
            .sheet(isPresented: $navState.showDivert) { divertSheet }
            .fullScreenCover(isPresented: $navState.showRoutes) { routes }
    }

    private var divertSheet: some View {
        DivertSheet(onClose: { navState.showDivert = false }, preselectedIdent: navState.divertPreselect)
            .environment(\.cockpitTheme, theme)
            .environmentObject(flightPlanManager)
            .environmentObject(airportDataService)
            .environmentObject(locationManager)
            .presentationDetents([.large])
            .modifier(TallSheet())
    }

    private var routes: some View {
        FlightPlanningView()
            .environment(appState)
            .environmentObject(flightPlanManager)
            .environmentObject(threadManager)
            .environmentObject(airportDataService)
            .environmentObject(aircraftDataService)
            .environmentObject(openAIPDataService)
            .environmentObject(locationManager)
    }
}

/// One slot: its role's button, filling the frame it is given. `grid`: the phone's band on its side, two by
/// two, where S3 is as wide as S1.
struct ActSlotView: View {
    let role: ActSlotRole
    let page: CockpitPage
    var grid = false
    let actions: CockpitActions

    @Environment(AppState.self) private var appState
    @Environment(CockpitNavState.self) private var navState
    @Environment(\.cockpitTheme) private var theme
    /// Taps held a moment after the slot became MARK or Divert (`ActSlotTapGuard`). (review UX11-10)
    @State private var holdsTaps = false

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(!holdsTaps)
            .onChange(of: role) { old, new in
                guard ActSlotTapGuard.holds(from: old, to: new) else { return }
                holdsTaps = true
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: UInt64(ActSlotTapGuard.seconds * 1_000_000_000))
                    holdsTaps = false
                }
            }
            .modifier(ActSlotCoachTarget(role: role))
    }

    @ViewBuilder
    private var content: some View {
        switch role {
        case .checkSlot:
            // On CHECKLIST the list is there already: "N items" brings the current one into view.
            CockpitCheckSlot(onShowChecklist: page == .checklist ? { navState.scrollChecklistToCurrentItem() }
                                                                 : actions.showChecklist)
        case .engineStart, .engineShutdown:
            ActPhaseActionButton(shutdown: role == .engineShutdown, actions: actions)
        case .freda:
            FredaThumbButton()
        case .checklistPrimary:
            ActChecklistPrimary(actions: actions)
        case .newCircuit:
            ActNewCircuitButton(actions: actions)
        case .mark:
            ActMarkButton()
        case .routes:
            ActRoutesButton()
        case .goAround:
            // About 100 pt on the phone, its words on one line (6.2.0).
            MapFlightEventButton(event: .goAround, narrow: CockpitScale.current == .phone)
        case .touchAndGo:
            // The iPad's narrow slot: "TOUCH-" over "AND-GO"; the phone's on one line, S3 as wide as S1
            // since 6.2.0. In the grid, its words as far in as S1's ("Maintenir pour confirmer" ran to
            // within 3 pt of the border).
            MapFlightEventButton(event: .touchAndGo, narrow: true, twoLines: CockpitScale.current != .phone,
                                 horizontalInset: grid ? ActFace.inset : nil)
        case .deferItem(let enabled):
            Button { appState.deferHighlightedItem() } label: {
                ActNarrowLabel(icon: "clock.arrow.circlepath", title: L10n.Cockpit.deferItem, tint: theme.warning)
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.4)
            .accessibilityLabel(L10n.Cockpit.deferItem)
            .accessibilityHint(L10n.Cockpit.deferHint)
            .accessibilityIdentifier("cockpit.defer")
        case .divert(let enabled, let diverting):
            Button { navState.openDivert(nil) } label: {
                ActNarrowLabel(icon: "arrow.triangle.turn.up.right.diamond.fill", title: L10n.Act.divert,
                               tint: diverting ? theme.warning : theme.action)
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.4)
            .accessibilityLabel(L10n.Act.divert)
            .accessibilityIdentifier("act.divert")
        case .more(let withDivert):
            CockpitMoreMenu(page: page, withDivert: withDivert, actions: actions)
        }
    }
}

/// A narrow slot's face: the icon over the word (DEFER, Divert, More), at the in-flight label size, set to
/// fit the slot (`ActFace`): smaller only where the word is wider than it (the phone's "REPORTER"). Its
/// button says the word to VoiceOver, not the icon's name.
struct ActNarrowLabel: View {
    let icon: String
    let title: String
    let tint: Color

    var body: some View {
        let block = Self.block(title, scale: .current)
        VStack(spacing: 6) {
            // The phone's band is words only, the word at 20 pt where it fits (6.2.0).
            if CockpitScale.current != .phone {
                Image(systemName: icon).font(.aero(size: CockpitType.response, weight: .semibold))
            }
            ActFaceText(blocks: [block], verticalInset: 0)
                .frame(height: ActFace.lineHeight(size: block.size, block: block) * CGFloat(block.maxLines))
        }
        .padding(.horizontal, ActBandMetrics.narrowPadding())
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundColor(tint)
        .background(RoundedRectangle(cornerRadius: 18).fill(tint.opacity(0.12)))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(tint.opacity(0.45), lineWidth: 1))
        .contentShape(Rectangle())
    }
}

extension ActNarrowLabel {
    /// The word, on one line: at the label size under the iPad's icon; on the phone, with no icon, the
    /// band's one line ("Divert", "More"; at the button's 25 they ran into the narrow slot's edges).
    /// (6.2.0) Under the iPad's icon, a word that carries a soft hyphen goes on two lines there, as
    /// TOUCH-AND-GO does: "AUF-" over "SCHIEBEN", where one line asked 157 pt of a slot English and French
    /// keep at 126. (6.5.0)
    static func block(_ title: String, scale: CockpitScale) -> ActFaceBlock {
        if scale == .phone { return ActFace.phoneLine(title) }
        let text = title.contains(ActBandText.softHyphen) ? ActBandText.twoLines(title) : title
        return ActFaceBlock(text: text, size: CockpitType.label(for: scale), maxLines: text.contains("\n") ? 2 : 1,
                            floor: CockpitType.label(for: scale))
    }
}

extension View {
    /// What VoiceOver says for a slot whose face shows a short word: the phone's, on one line, "DONE"
    /// for "CLIMB CHECK DONE". Elsewhere, the face as it is. (6.2.0)
    @ViewBuilder
    func spokenAs(_ label: String?) -> some View {
        if let label { accessibilityLabel(label) } else { self }
    }
}

// MARK: - The checklist's slots

/// CHECK while items are open; the next phase once they're all done (a different gesture, so finishing
/// a list is never an accident); END FLIGHT at the end. A memory check (every item hidden) is confirmed
/// and left in one tap: "✓ CLIMB CHECK DONE", "NEXT: CRUISE CHECK · from memory", with the undo toast,
/// which takes both back (6.1, author's decision). Where it can't go on (the phase's own action still
/// to press, the last check), it only confirms, and NEXT follows. Out of the check before departure,
/// NEXT reads READY FOR LINE UP (`CockpitNextLabel`, 6.2). Always the second slot since 6.2.
struct ActChecklistPrimary: View {
    let actions: CockpitActions

    @Environment(AppState.self) private var appState
    @Environment(\.cockpitTheme) private var theme

    var body: some View {
        let phone = CockpitScale.current == .phone
        let filled = CockpitThumbButton.Style.filled(fill: theme.action, text: theme.actionText)
        // The words set to fit the slot (`ActFace`) on both devices (6.2): about 100 pt wide on the phone,
        // 180 of text beside the iPad's icon. Left to SwiftUI, the iPad cut "CHECK AFTER ENGINE START DONE"
        // and "NEXT: TAXI CHECK · from memory" (the ground replays, flight-1).
        let lines = Self.lines(.current)
        let padding = phone ? ActFace.inset : 14
        if appState.currentCheckAwaitsConfirmation {
            let next = appState.memoryConfirmationMovesTo
            // The phone's band is words only, on one line (6.2.0): DONE, the check and its line for
            // VoiceOver. "NEXT: CRUISE CHECK · from memory" took four lines there; the iPad keeps it whole.
            let spoken = next.map { L10n.Cockpit.fromMemoryThenNext($0.shortTitle) } ?? L10n.Cockpit.fromMemory
            let subtitle = phone ? nil : spoken
            let done = L10n.Cockpit.memoryCheckDone(appState.currentPhase.shortTitle)
            CockpitThumbButton(title: phone ? L10n.Cockpit.memoryCheckDoneShort : done,
                               subtitle: subtitle, icon: phone ? nil : "checkmark", style: filled,
                               titleLines: lines.title, subtitleLines: lines.subtitle, horizontalPadding: padding,
                               fitted: true, action: actions.memoryDone)
                .accessibilityIdentifier("cockpit.memoryDone")
                .spokenAs(phone ? done : nil)
                .accessibilityValue(phone ? spoken : "")
        } else if !appState.currentCheckIsDone {
            // CHECK and the item it checks; on the phone CHECK alone, the item highlighted in the list above.
            CockpitThumbButton(title: L10n.Cockpit.check, subtitle: phone ? nil : currentItemChallenge,
                               icon: phone ? nil : "checkmark", style: filled, subtitleLines: lines.item,
                               horizontalPadding: padding, fitted: true, action: actions.check)
                .accessibilityIdentifier("cockpit.check")
                .accessibilityValue(phone ? currentItemChallenge ?? "" : "")
        } else if appState.isLastPhase {
            CockpitThumbButton(title: phone ? L10n.Button.endFlightShort : L10n.Button.endFlight,
                               icon: phone ? nil : "flag.checkered",
                               style: .filled(fill: theme.danger, text: .white), titleLines: lines.title,
                               horizontalPadding: padding, fitted: true, action: actions.endFlight)
                .accessibilityIdentifier("cockpit.endFlight")
                .spokenAs(phone ? L10n.Button.endFlight : nil)
        } else if appState.waitsForTakeoff {
            // The line up check done, on the runway: the climb check comes once airborne (6.4.0).
            CockpitThumbButton(title: L10n.Cockpit.afterTakeoff, subtitle: phone ? nil : L10n.Cockpit.climbCheckOnceAirborne,
                               icon: phone ? nil : "airplane.departure", style: .outlined(tint: theme.textSecondary),
                               titleLines: lines.title, subtitleLines: lines.subtitle, horizontalPadding: padding,
                               fitted: true, action: {})
                .accessibilityIdentifier("cockpit.afterTakeoff")
                .accessibilityValue(phone ? L10n.Cockpit.climbCheckOnceAirborne : "")
        } else {
            let label = CockpitNextLabel(
                leaving: appState.currentPhase,
                to: appState.currentPhase.nextNavigable(circuitMode: appState.isCircuitMode),
                deferred: appState.currentPhaseDeferredIds.count)
            // The phone: NEXT or READY, on one line (6.2.0); the check it goes to for VoiceOver.
            CockpitThumbButton(title: phone ? label.phoneTitle : label.title, subtitle: phone ? nil : label.subtitle,
                               icon: phone ? nil : label.icon,
                               style: filled, titleLines: lines.title, subtitleLines: lines.subtitle,
                               horizontalPadding: padding, fitted: true, action: actions.next)
                .accessibilityIdentifier("cockpit.next")
                .spokenAs(phone ? label.title : nil)
                .accessibilityValue(phone ? label.subtitle : "")
                .accessibilityHint(label.accessibilityHint ?? "")
                .modifier(PulseModifier(isActive: actions.nextReady))
        }
    }

    /// The most lines S2's words take: the title (✓ DONE, NEXT, READY FOR LINE UP, END FLIGHT), the line
    /// under it, CHECK's item. One on the phone (its words alone, since 6.2.0); on the iPad the title two,
    /// the rest three.
    static func lines(_ scale: CockpitScale) -> (title: Int, subtitle: Int, item: Int) {
        scale == .phone ? (1, 1, 1) : (2, 3, 3)
    }

    /// The challenge of the highlighted item, shown on CHECK so the button says what it checks.
    private var currentItemChallenge: String? {
        let items = appState.activeChecklist.visibleItems(for: appState.currentPhase,
                                                          learningMode: appState.effectiveLearningMode)
        let index = appState.getHighlightedItem(for: appState.currentPhase)
        return items.indices.contains(index) ? items[index].challenge : nil
    }
}

/// NEW CIRCUIT, filled, in NEXT's place at the end of a circuits flight's after landing check (6.3.0, the
/// author's Q2): one tap to the check before departure, on a new lap. On the iPad the words and the check it
/// goes to, as NEXT names its own; on the phone "↻ CIRCUIT" on one line, the whole for VoiceOver. The check
/// slot beside it reads the parking check, the other way on.
struct ActNewCircuitButton: View {
    let actions: CockpitActions

    @Environment(\.cockpitTheme) private var theme

    var body: some View {
        let phone = CockpitScale.current == .phone
        let lines = ActChecklistPrimary.lines(.current)
        let then = L10n.Cockpit.thenCheck(ChecklistPhase.beforeDeparture.shortTitle)
        CockpitThumbButton(title: phone ? L10n.Cockpit.newCircuitShort : L10n.Cockpit.newCircuit,
                           subtitle: phone ? nil : then, icon: phone ? nil : "arrow.triangle.2.circlepath",
                           style: .filled(fill: theme.action, text: theme.actionText),
                           titleLines: lines.title, subtitleLines: lines.subtitle,
                           horizontalPadding: phone ? ActFace.inset : 14, fitted: true, action: actions.newCircuit)
            .accessibilityIdentifier("cockpit.newCircuit")
            .spokenAs(phone ? L10n.Cockpit.newCircuit : nil)
            .accessibilityValue(phone ? then : "")
            .accessibilityHint(L10n.Cockpit.newCircuitHint)
            .modifier(PulseModifier(isActive: actions.nextReady))
    }
}

/// ENGINE START or ENGINE SHUTDOWN, in their phases: the first slot, where the hand finds them before
/// CHECK. Recorded, they show their time and keep their place (held 1.5 s, they ask to update it).
struct ActPhaseActionButton: View {
    let shutdown: Bool
    let actions: CockpitActions

    @Environment(AppState.self) private var appState
    @Environment(\.cockpitTheme) private var theme
    @Environment(\.actSlotHeight) private var slotHeight

    var body: some View {
        let language = appState.settings.checklistLanguage.resolvedLanguage
        // The phone: START or SHUTDOWN on one line (6.2.0), the whole name for VoiceOver.
        let phone = CockpitScale.current == .phone
        if shutdown {
            TimestampActionButton(
                title: phone ? L10n.ChecklistAction.engineShutdownShort(language: language)
                             : L10n.ChecklistAction.engineShutdown(language: language),
                icon: "engine.combustion.fill", color: theme.danger,
                timestamp: appState.formattedEngineShutdownTime,
                timestampLabel: L10n.ChecklistAction.shutdown(language: language),
                isPulsing: actions.pulseAction, compact: true, minHeight: slotHeight ?? CockpitTarget.thumb,
                fitted: true, onFirstPress: actions.engineShutdown, onUpdateTime: actions.engineShutdownUpdate)
            .accessibilityIdentifier("cockpit.engineShutdown")
            .spokenAs(phone ? L10n.ChecklistAction.engineShutdown(language: language) : nil)
        } else {
            TimestampActionButton(
                title: phone ? L10n.ChecklistAction.engineStartShort(language: language)
                             : L10n.ChecklistAction.engineStart(language: language),
                icon: "engine.combustion.fill", color: theme.onTarget,
                timestamp: appState.formattedEngineStartTime,
                timestampLabel: L10n.ChecklistAction.started(language: language),
                isPulsing: actions.pulseAction, compact: true, minHeight: slotHeight ?? CockpitTarget.thumb,
                fitted: true, onFirstPress: actions.engineStart, onUpdateTime: actions.engineStartUpdate)
            .accessibilityIdentifier("cockpit.engineStart")
            .spokenAs(phone ? L10n.ChecklistAction.engineStart(language: language) : nil)
        }
    }
}

// MARK: - The map's slots

/// START LEG before the timer runs, then MARK named after the waypoint, with the leg timer under it:
/// "LEG 2:05 / 17:32" on the iPad; on the phone MARK alone (words only since 6.2.0), the waypoint and the
/// leg's time said to VoiceOver. The route flown, MARK keeps its place, dimmed. The one-second clock is
/// this view's alone. (6.1, mockup M2)
struct ActMarkButton: View {
    @EnvironmentObject private var flightPlanManager: FlightPlanManager
    @Environment(CockpitNavState.self) private var navState
    @Environment(\.cockpitTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let plan = flightPlanManager.activeFlightPlan, plan.currentWaypointIndex < plan.waypoints.count {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                button(plan, leg: ActLegTimer(plan: plan, manager: flightPlanManager))
            }
        } else {
            // The route flown: nothing left to mark, the slot kept.
            face(icon: "mappin.and.ellipse", title: L10n.Nav.mark, subtitle: nil)
                .opacity(0.4)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(L10n.Nav.mark)
                .accessibilityAddTraits(.isButton)
        }
    }

    @ViewBuilder
    private func button(_ plan: FlightPlan, leg: ActLegTimer) -> some View {
        if !leg.started {
            primary(icon: "stopwatch", title: L10n.Nav.startLegTimer, subtitle: nil) {
                flightPlanManager.startChronometer()
            }
            .accessibilityIdentifier("map.startLeg")
        } else {
            let name = plan.waypoints[plan.currentWaypointIndex].name
            if CockpitScale.current == .phone {
                // The phone: MARK alone on the face (6.2.0); the waypoint and the leg's time go to VoiceOver.
                primary(icon: "mappin.and.ellipse", title: L10n.Nav.mark, subtitle: nil,
                        details: [name, leg.text(planned: false)]) {
                    navState.markWaypoint(in: flightPlanManager, animated: !reduceMotion)
                }
                .accessibilityIdentifier("map.mark")
            } else {
                primary(icon: "mappin.and.ellipse", title: name.isEmpty ? L10n.Nav.mark : "\(L10n.Nav.mark) \(name)",
                        subtitle: "\(L10n.Nav.leg) \(leg.text(planned: true))") {
                    navState.markWaypoint(in: flightPlanManager, animated: !reduceMotion)
                }
                .accessibilityIdentifier("map.mark")
            }
        }
    }

    /// `details`: the phone's waypoint and leg time, for VoiceOver.
    private func primary(icon: String, title: String, subtitle: String?, details: [String] = [],
                         action: @escaping () -> Void) -> some View {
        Button(action: action) { face(icon: icon, title: title, subtitle: subtitle, details: details) }
            .buttonStyle(.plain)
            .accessibilityLabel(([title, subtitle].compactMap { $0 } + details).filter { !$0.isEmpty }.joined(separator: " "))
    }

    /// Set to fit the slot (`ActFace`). The iPad: the icon beside "MARK LSGC" (two lines where the name
    /// runs long, "MARK" over "SAIGNELÉGIER") over the leg's time. The phone: the verb, the waypoint, the time.
    private func face(icon: String, title: String, subtitle: String?, details: [String] = []) -> some View {
        let phone = CockpitScale.current == .phone
        return Group {
            if phone {
                // Words only on the phone, on one line (6.2.0): MARK or START LEG. The waypoint is the read
                // band's next line, the leg's time ROUTE's ACT; VoiceOver hears both.
                ActFaceText(blocks: [ActFace.phoneLine(title)])
            } else {
                ActFaceText(blocks: Self.kneeboardBlocks(title: title, subtitle: subtitle), icon: icon,
                            iconSize: CockpitType.button, iconSpacing: 12)
            }
        }
        .foregroundColor(theme.actionText)
        .padding(.horizontal, CockpitType.size(kneeboard: 16, phone: ActFace.inset))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 18).fill(theme.action))
        .contentShape(Rectangle())
    }

    /// The iPad's MARK: "MARK LSGC" (or START LEG) at the button size, on one line while it stays at the
    /// label size; "LEG 2:05 / 17:32" under it, its figures keeping their place.
    static func kneeboardBlocks(title: String, subtitle: String?) -> [ActFaceBlock] {
        let label = CockpitType.label(for: .kneeboard)
        var blocks = [ActFaceBlock(text: title, size: CockpitType.button(for: .kneeboard), maxLines: 2, floor: label,
                                   prefersFewerLines: true)]
        if let subtitle, !subtitle.isEmpty {
            blocks.append(ActFaceBlock(text: subtitle, size: label, monospaced: true, maxLines: 2, floor: label,
                                       room: CheckSlot.widestFigures(subtitle, atLeast: 1)))
        }
        return blocks
    }

    /// The Companion iPhone's MARK: the verb (or START LEG), the waypoint's name (two lines where it has two
    /// words), the leg's time in figures that keep their place ("0:00" its room). The Cockpit's phone shows
    /// the verb alone, on one line, since 6.2.0.
    static func phoneBlocks(title: String, name: String?, time: String?) -> [ActFaceBlock] {
        var blocks = [ActFaceBlock(text: title, size: CockpitType.button(for: .phone), maxLines: 2)]
        if let name, !name.isEmpty {
            blocks.append(ActFaceBlock(text: name, size: CockpitType.label(for: .phone), maxLines: 2))
        }
        if let time, !time.isEmpty {
            blocks.append(ActFaceBlock(text: time, size: CockpitType.label(for: .phone), monospaced: true, maxLines: 1,
                                       room: CheckSlot.widestFigures(time, atLeast: 1)))
        }
        return blocks
    }
}

/// The leg timer as MARK reads it.
struct ActLegTimer {
    let planned: TimeInterval?
    let running: Bool
    let elapsed: TimeInterval
    var started: Bool { running || elapsed > 0.5 }

    @MainActor
    init(plan: FlightPlan, manager: FlightPlanManager) {
        planned = plan.legArriving(at: plan.currentWaypointIndex)?.totalLegEET
        running = manager.isChronometerRunning
        elapsed = manager.chronometerElapsed
    }

    init(planned: TimeInterval?, running: Bool, elapsed: TimeInterval) {
        self.planned = planned
        self.running = running
        self.elapsed = elapsed
    }

    /// The leg time so far, against the planned one where there's room ("2:05 / 17:32"); paused, it says so.
    /// No-break spaces: the two times and the pause mark stay on one line.
    func text(planned withPlanned: Bool) -> String {
        var text = Self.clock(elapsed)
        if withPlanned, let planned { text += "\u{00A0}/\u{00A0}\(Self.clock(planned))" }
        if !running { text += "\u{00A0}‖" }
        return text
    }

    /// A duration as "M:SS" (or "H:MM:SS" past an hour).
    static func clock(_ t: TimeInterval) -> String {
        let total = Int(t.rounded())
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// A leg's time in the legs' columns (PLAN, ACT and Δ, on ROUTE and in Plan › Map's panel): "M:SS" as
    /// `clock`, and an hour or more as "1h05", in whole minutes. It fits the column at full size, where
    /// "1:05:00" shrank to 80 % (#317), and can't be read as minutes and seconds, as "1:05" could. MARK's
    /// running timer keeps its seconds (`clock`). (6.3.0, the author's pick)
    static func columnClock(_ t: TimeInterval) -> String {
        let total = Int(t.rounded())
        guard total >= 3600 else { return clock(t) }
        return String(format: "%dh%02d", total / 3600, (total % 3600) / 60)
    }
}

/// No route on the map: the way to one, where MARK would be, as tall.
struct ActRoutesButton: View {
    @Environment(CockpitNavState.self) private var navState
    @Environment(\.cockpitTheme) private var theme

    var body: some View {
        let phone = CockpitScale.current == .phone
        CockpitThumbButton(title: L10n.Ground.planRoutes,
                           icon: phone ? nil : "point.topleft.down.to.point.bottomright.curvepath",
                           style: .outlined(tint: theme.action), titleLines: phone ? 1 : 2,
                           horizontalPadding: phone ? ActFace.inset : 14, fitted: true) {
            navState.showRoutes = true
        }
        .accessibilityIdentifier("act.routes")
    }
}

/// The rarer actions, on every page, in `CockpitMorePanel`: Divert first, wherever there is a leg to fly, its own button on the
/// page or not (the place is learnt once); the routes, the legs and frequencies, the SIGMETs, the whole route on MAP, what is
/// deferred, V-SPEEDS on the phone; the leg timer's pause and, apart, its reset. (6.12.0, s1 A)
struct CockpitMoreMenu: View {
    let page: CockpitPage
    let withDivert: Bool
    let actions: CockpitActions

    @Environment(CockpitNavState.self) private var navState
    @Environment(CockpitMapState.self) private var cockpitMap: CockpitMapState?
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var flightPlanManager: FlightPlanManager

    var body: some View { CockpitMoreButton(identifier: "act.more", rows: { rows }) }

    private var rows: [CockpitMoreRow] {
        var rows: [CockpitMoreRow] = []
        if withDivert {
            rows.append(.init(id: "divert", title: L10n.Act.divert, icon: "arrow.triangle.turn.up.right.diamond.fill", tone: .caution) {
                navState.openDivert(nil)
            })
        }
        rows.append(.init(id: "routes", title: L10n.Ground.planRoutes, icon: "point.topleft.down.to.point.bottomright.curvepath") {
            navState.showRoutes = true
        })
        if page != .route {
            rows.append(.init(id: "legs", title: L10n.Nav.legsAndFrequencies, icon: "list.bullet", action: actions.showRoute))
        }
        if let cockpitMap {
            let count = cockpitMap.hazardCount
            rows.append(.init(id: "sigmets", title: L10n.CockpitMore.sigmets, detail: count == 0 ? L10n.CockpitMore.none : "\(count)",
                              icon: "exclamationmark.triangle", isEnabled: count > 0) {
                guard page != .map else { return cockpitMap.showHazards() }
                actions.showMap()
                // The chart answers a request made once it is there.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(500))
                    cockpitMap.showHazards()
                }
            })
            if page == .map, (flightPlanManager.activeFlightPlan?.waypoints.count ?? 0) >= 2 {
                rows.append(.init(id: "wholeRoute", title: L10n.MapChrome.wholeRoute(), icon: "arrow.up.left.and.arrow.down.right") {
                    cockpitMap.showWholeRoute()
                })
            }
        }
        if appState.hasDeferredWork {
            rows.append(.init(id: "deferred", title: L10n.Deferred.summary(checks: appState.deferredChecks.count, items: appState.deferredItemCount),
                              icon: "clock.arrow.circlepath", action: actions.showDeferred))
        }
        if CockpitScale.current == .phone {
            // V-SPEEDS stays English in French, as on its chip.
            rows.append(.init(id: "vspeeds", title: "V-SPEEDS", icon: "speedometer", action: actions.showVSpeeds))
        }
        let running = flightPlanManager.isChronometerRunning
        if flightPlanManager.activeFlightPlan != nil, running || flightPlanManager.chronometerElapsed > 0.5 {
            rows.append(.init(id: "legTimer", title: running ? L10n.Nav.pauseChronometer : L10n.Nav.startChronometer,
                              icon: running ? "pause.fill" : "play.fill") {
                flightPlanManager.isChronometerRunning ? flightPlanManager.pauseChronometer() : flightPlanManager.startChronometer()
            })
            rows.append(.init(id: "resetLegTimer", title: L10n.Nav.resetChronometer, icon: "arrow.counterclockwise", tone: .danger,
                              confirm: L10n.CockpitMore.confirmReset) {
                navState.resetLegTimer(in: flightPlanManager, animated: !reduceMotion)
            })
        }
        return rows
    }
}

/// Where a dry run's coach finds the act band's slots (6.4.0): the first (the check slot, ENGINE START, ENGINE
/// SHUTDOWN), the checklist's CHECK and what follows it, DEFER. Nothing else reads it.
private struct ActSlotCoachTarget: ViewModifier {
    let role: ActSlotRole

    func body(content: Content) -> some View {
        switch role {
        case .checkSlot, .engineStart, .engineShutdown: content.coachTarget(.first)
        case .checklistPrimary: content.coachTarget(.primary)
        case .deferItem: content.coachTarget(.deferItem)
        case .mark: content.coachTarget(.legControls)
        default: content
        }
    }
}
