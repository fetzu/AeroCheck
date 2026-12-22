import CoreLocation
import SwiftUI
import XCTest
@testable import AeroCheck

/// Tests for the import coordinate-validation helpers (SEC-08).
/// Part of the minimal Phase 2 app test foundation.
final class GeoValidationTests: XCTestCase {

    func testValidCoordinatesAccepted() {
        XCTAssertTrue(GeoValidation.isValidLatLon(47.0, 8.0))
        XCTAssertTrue(GeoValidation.isValidLatLon(-90.0, -180.0))
        XCTAssertTrue(GeoValidation.isValidLatLon(90.0, 180.0))
    }

    func testNonFiniteRejected() {
        XCTAssertFalse(GeoValidation.isValidLatLon(.nan, 8.0))
        XCTAssertFalse(GeoValidation.isValidLatLon(47.0, .infinity))
        XCTAssertFalse(GeoValidation.isValidLatLon(.infinity, .nan))
    }

    func testOutOfRangeRejected() {
        XCTAssertFalse(GeoValidation.isValidLatLon(90.1, 8.0))
        XCTAssertFalse(GeoValidation.isValidLatLon(-90.1, 8.0))
        XCTAssertFalse(GeoValidation.isValidLatLon(47.0, 180.1))
        XCTAssertFalse(GeoValidation.isValidLatLon(47.0, -180.1))
    }

    func testValidLatitudeHelper() {
        XCTAssertEqual(GeoValidation.validLatitude(47.0), 47.0)
        XCTAssertNil(GeoValidation.validLatitude(.nan))
        XCTAssertNil(GeoValidation.validLatitude(91.0))
        XCTAssertNil(GeoValidation.validLatitude(nil))
    }

    func testValidLongitudeHelper() {
        XCTAssertEqual(GeoValidation.validLongitude(8.0), 8.0)
        XCTAssertNil(GeoValidation.validLongitude(.infinity))
        XCTAssertNil(GeoValidation.validLongitude(181.0))
    }

    func testFiniteHelper() {
        XCTAssertEqual(GeoValidation.finite(123.0), 123.0)
        XCTAssertNil(GeoValidation.finite(.nan))
        XCTAssertNil(GeoValidation.finite(.infinity))
        XCTAssertNil(GeoValidation.finite(nil))
    }

    /// The waypoint editor reads a decimal comma, the only separator a French-region decimal pad has: "46,5" read as
    /// nothing and Done refused "invalid coordinates". (review ST11-40)
    func testTheWaypointEditorReadsADecimalComma() {
        XCTAssertEqual(CoordinateEntry.degrees("46,5"), 46.5)
        XCTAssertEqual(CoordinateEntry.degrees(" 7.0283 "), 7.0283)
        XCTAssertEqual(CoordinateEntry.degrees("-0,25"), -0.25)
        XCTAssertNil(CoordinateEntry.degrees(""))
        XCTAssertNil(CoordinateEntry.degrees("46,5,1"))
        XCTAssertNil(CoordinateEntry.degrees("inf"))
        XCTAssertNil(CoordinateEntry.degrees("nan"))
    }

    /// A tap in a coordinate's box selects its figure, not the minus in front of it: a
    /// longitude west of Greenwich typed over would jump east. (device check of 6.11.2, w2-2)
    @MainActor
    func testTappingACoordinateSelectsItsFigureAndKeepsItsSign() throws {
        for (text, figure) in [("46.5000", "46.5000"), ("-1.5521", "1.5521"), ("", "")] {
            let box = UITextField()
            box.text = text
            box.selectFigureAfterSign()
            XCTAssertEqual(box.text(in: try XCTUnwrap(box.selectedTextRange)) ?? "", figure, text)
        }
        XCTAssertEqual(CoordinateEntry.withOneSign("--1.55"), "-1.55")
        XCTAssertEqual(CoordinateEntry.withOneSign("-1.55"), "-1.55")
        XCTAssertEqual(CoordinateEntry.withOneSign("46,5"), "46,5")
    }

    /// The boxes' keyboard has a minus. The number pad has none on an iPhone, so a longitude west of Greenwich could
    /// only be typed over one that was already negative. (walk of 6.11.2)
    @MainActor
    func testTheCoordinateBoxesKeyboardHasAMinus() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let waypoint = FlightPlanWaypoint(name: "WEST", coordinate: CLLocationCoordinate2D(latitude: -12.25, longitude: -1.75))
        window.rootViewController = UIHostingController(rootView: WaypointEditorSheet(
            waypoint: waypoint, aircraftType: "WT9", onSave: { _ in }, onDelete: {})
            .environmentObject(AirportDataService())
            .environmentObject(OpenAIPDataService())
            .environmentObject(OfflineMapManager()))
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        func boxes(in view: UIView) -> [UITextField] {
            (view as? UITextField).map { [$0] } ?? view.subviews.flatMap(boxes)
        }
        let coordinates = boxes(in: window).filter { ($0.text ?? "").hasPrefix("-") }
        XCTAssertEqual(coordinates.count, 2)
        for box in coordinates { XCTAssertEqual(box.keyboardType, .numbersAndPunctuation, box.text ?? "") }
    }

    /// Whatever dash the keyboard or a paste gives in front of a coordinate is its minus, once: two typed in a row can
    /// come as one long dash.
    func testADashInFrontOfACoordinateIsItsMinus() {
        for typed in ["-1.55", "--1.55", "\u{2212}1.55", "\u{2013}1.55", "\u{2014}1.55"] {
            XCTAssertEqual(CoordinateEntry.withOneSign(typed), "-1.55", typed)
        }
        XCTAssertEqual(CoordinateEntry.withOneSign("-"), "-")
        XCTAssertEqual(CoordinateEntry.withOneSign(""), "")
    }
}
