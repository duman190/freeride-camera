import CoreLocation
import XCTest

/// Fakes rides on a real iPhone, to check the HUD away from the mountain.
/// Add `-only-testing:RideDemo/RideDemo/testMottCanyon` to pick one.
///
///     xcodebuild test -project FreerideCamera.xcodeproj -scheme RideDemo -destination 'platform=iOS,name=<your iPhone>'
final class RideDemo: XCTestCase {
    @MainActor func testHellsDelight() async throws {
        try await ride([(38.666026, -120.057083, 2733), (38.666592, -120.057658, 2743), (38.668245, -120.058188, 2636)], course: 340, resort: "Kirkwood", trail: "Hell's Delight")
    }

    /// Hully Gully, down to the Mott Canyon lift at Heavenly.
    @MainActor func testMottCanyon() async throws {
        try await ride([(38.931519, -119.895023, 2749), (38.932067, -119.892956, 2649), (38.93283, -119.891431, 2581), (38.933028, -119.889145, 2532), (38.932929, -119.888163, 2524)], course: 70, resort: "Heavenly", trail: "Hully Gully")
    }

    /// `route` holds latitude, longitude and altitude in metres.
    @MainActor private func ride(_ route: [(Double, Double, Double)], course: Double, resort: String, trail: String) async throws {
        let app = XCUIApplication()
        defer { XCUIDevice.shared.location = nil }
        XCUIDevice.shared.location = location(route[0], course)
        app.launchEnvironment["DEMO_HISTORY"] = "1"  // keeps fake rides out of the real history
        app.launch()
        XCTAssertTrue(app.buttons["Record"].waitForExistence(timeout: 15))

        let steps = 25
        for step in 0...steps {
            let along = Double(step) / Double(steps) * Double(route.count - 1)
            let index = min(Int(along), route.count - 2), part = along - Double(index)
            let from = route[index], to = route[index + 1]
            XCUIDevice.shared.location = location(
                (from.0 + (to.0 - from.0) * part, from.1 + (to.1 - from.1) * part, from.2 + (to.2 - from.2) * part), course)
            try await Task.sleep(for: .seconds(1))
            if step == 12 {
                let shot = XCTAttachment(screenshot: app.screenshot())
                shot.name = "ride"
                shot.lifetime = .keepAlways
                add(shot)
            }
        }
        // The ride shows up in the history while it is still going on.
        app.buttons["Rides and history"].tap()
        app.tabBars.buttons["History"].tap()
        XCTAssertTrue(app.staticTexts[resort].waitForExistence(timeout: 5), "\(resort) is missing from the history")
        app.staticTexts[resort].firstMatch.tap()
        XCTAssertTrue(app.staticTexts[trail].waitForExistence(timeout: 5), "\(trail) is missing from the history")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "history"
        shot.lifetime = .keepAlways
        add(shot)
    }

    private func location(_ point: (Double, Double, Double), _ course: Double) -> XCUILocation {
        XCUILocation(location: CLLocation(
            coordinate: .init(latitude: point.0, longitude: point.1), altitude: point.2,
            horizontalAccuracy: 5, verticalAccuracy: 5, course: course, courseAccuracy: 5, speed: 17, speedAccuracy: 0.5, timestamp: .now))
    }
}
