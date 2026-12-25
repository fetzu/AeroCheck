import SwiftUI
import XCTest
@testable import AeroCheck

/// More's panel in the Cockpit: large rows beside the band, never over it, and nothing done by a bounce. (6.12.0, UX11-12)
@MainActor
final class CockpitMorePanelTests: XCTestCase {

    private func row(_ id: String, tone: CockpitMoreRow.Tone = .plain, confirm: String? = nil, enabled: Bool = true,
                     _ action: @escaping () -> Void = {}) -> CockpitMoreRow {
        CockpitMoreRow(id: id, title: id, icon: "circle", tone: tone, confirm: confirm, isEnabled: enabled, action: action)
    }

    func testATapDoesItAndCloses() {
        let state = CockpitMoreState()
        var done = 0
        let divert = row("divert") { done += 1 }
        state.open([divert])
        state.tap(divert)
        XCTAssertEqual(done, 1)
        XCTAssertFalse(state.isOpen)
        let off = row("sigmets", enabled: false) { done += 1 }
        state.open([off])
        state.tap(off)
        XCTAssertEqual(done, 1)
        XCTAssertTrue(state.isOpen, "a row with nothing in it does nothing")
    }

    /// The reset is asked once, in the panel; opening it again asks again.
    func testTheResetIsAskedOnce() {
        let state = CockpitMoreState()
        var resets = 0
        let reset = row("resetLegTimer", tone: .danger, confirm: "Reset it?") { resets += 1 }
        state.open([reset])
        state.tap(reset)
        XCTAssertEqual(resets, 0)
        XCTAssertEqual(state.confirming, "resetLegTimer")
        state.close()
        state.open([reset])
        XCTAssertNil(state.confirming)
        state.tap(reset)
        state.tap(reset)
        XCTAssertEqual(resets, 1)
        XCTAssertFalse(state.isOpen)
    }

    func testABounceOnMoreDoesNotCloseIt() {
        let state = CockpitMoreState(), now = Date(timeIntervalSince1970: 1_800_000_000)
        state.open([row("routes")], now: now)
        state.tapOutside(now: now.addingTimeInterval(0.2))
        XCTAssertTrue(state.isOpen)
        state.tapOutside(now: now.addingTimeInterval(1))
        XCTAssertFalse(state.isOpen)
    }

    /// On every screen: inside it, and clear of the four buttons.
    func testThePanelNeverCoversTheBandNorLeavesTheScreen() {
        let rows = (0..<7).map { row("\($0)") } + [row("reset", tone: .danger)]
        let screens: [(String, CGSize, CGRect, CockpitScale)] = [
            ("iPad", CGSize(width: 820, height: 1180), CGRect(x: 0, y: 1040, width: 820, height: 140), .kneeboard),
            ("iPad on its side", CGSize(width: 1180, height: 820), CGRect(x: 0, y: 680, width: 1180, height: 140), .kneeboard),
            ("iPhone", CGSize(width: 390, height: 760), CGRect(x: 0, y: 650, width: 390, height: 112), .phone),
            ("iPhone on its side", CGSize(width: 844, height: 370), CGRect(x: 480, y: 210, width: 364, height: 160), .phone),
        ]
        for (name, screen, band, scale) in screens {
            let content = CockpitMorePlace.height(of: rows, rowHeight: CockpitTarget.row(scale))
            let frame = CockpitMorePlace.frame(content: content, band: band, screen: screen, maxWidth: scale == .phone ? 340 : 420)
            XCTAssertFalse(frame.intersects(band), "\(name): \(frame)")
            XCTAssertTrue(CGRect(origin: .zero, size: screen).contains(frame), "\(name): \(frame)")
            XCTAssertGreaterThanOrEqual(frame.width, 300, name)
            XCTAssertGreaterThanOrEqual(frame.height, 3 * CockpitTarget.row(scale), "\(name): Divert and the two after it without scrolling")
        }
        // The kneeboard shows them all: nothing to scroll in turbulence.
        let all = CockpitMorePlace.height(of: rows, rowHeight: CockpitTarget.row(.kneeboard))
        for (name, screen, band, scale) in screens where scale == .kneeboard {
            XCTAssertEqual(CockpitMorePlace.frame(content: all, band: band, screen: screen, maxWidth: 420).height, all, name)
        }
    }
}
