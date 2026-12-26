import XCTest

/// Films with both cameras, on a real iPhone or in the simulator. The two videos go to Photos, which the app needs access to.
final class DualDemo: XCTestCase {
    @MainActor func testBothCameras() async throws {
        let app = XCUIApplication()
        app.launch()
        let record = app.buttons["Record"], both = app.buttons["Both cameras"]
        XCTAssertTrue(record.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["Show front camera"].exists)
        both.tap()
        let showFront = app.buttons["Show front camera"], showBack = app.buttons["Show back camera"]
        XCTAssertTrue(showFront.waitForExistence(timeout: 5))
        XCTAssertEqual(both.value as? String, "On")
        try await Task.sleep(for: .seconds(3))
        attach(app, "back")
        showFront.tap()
        XCTAssertTrue(showBack.waitForExistence(timeout: 3))
        try await Task.sleep(for: .seconds(1))
        attach(app, "front")
        showBack.tap()
        XCTAssertTrue(showFront.waitForExistence(timeout: 3))

        record.tap()
        XCTAssertTrue(app.buttons["Stop recording"].waitForExistence(timeout: 5))
        try await Task.sleep(for: .seconds(3))
        showFront.tap()
        XCTAssertTrue(showBack.waitForExistence(timeout: 3), "swaps while recording")
        try await Task.sleep(for: .seconds(2))
        attach(app, "recording")
        app.buttons["Stop recording"].tap()
        try await Task.sleep(for: .seconds(4))
        XCTAssertFalse(app.alerts.firstMatch.exists)

        both.tap()
        try await Task.sleep(for: .seconds(3))
        XCTAssertFalse(showBack.exists)
        XCTAssertFalse(showFront.exists)
        attach(app, "one camera again")
        app.buttons["Rides and history"].tap()
        try await Task.sleep(for: .seconds(2))
        let rides = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Ride 20'"))
        XCTAssertTrue(rides.element(boundBy: 0).label.hasSuffix("front"))
        XCTAssertTrue(rides.element(boundBy: 1).label.hasSuffix("back"))
        attach(app, "rides")
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
