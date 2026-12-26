import XCTest

/// Records short clips with both cameras of a real iPhone. The clips stay in the app and in Photos.
final class RecordingDemo: XCTestCase {
    @MainActor func testBothCamerasRecord() async throws {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.buttons["Record"].waitForExistence(timeout: 15))
        try await Task.sleep(for: .seconds(2))
        // Ends on 60, the smoother one.
        for fps in ["30", "60"] {
            try await setFrameRate(app, fps)
            let rear = zooms(app)
            XCTAssertGreaterThan(rear.count, 1)
            try await record(app, zooms: rear)

            app.buttons["Switch camera"].tap()
            try await Task.sleep(for: .seconds(3))
            let front = zooms(app)
            XCTAssertNotEqual(front, rear, "the front camera has its own lenses")
            try await record(app, zooms: front)
            print("ZOOMS \(fps) fps, rear \(rear) front \(front)")
            app.buttons["Switch camera"].tap()
            try await Task.sleep(for: .seconds(3))
        }
    }

    /// HD takes another path through the app than 4K, so switch there and back.
    @MainActor func testHDBothCameras() async throws {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.buttons["Record"].waitForExistence(timeout: 15))
        try await Task.sleep(for: .seconds(2))
        app.buttons["Resolution"].tap()
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(app.buttons["Resolution"].value as? String, "HD")
        XCTAssertFalse(app.buttons["HDR"].exists)
        try await record(app, zooms: ["1x zoom"])
        app.buttons["Switch camera"].tap()
        try await Task.sleep(for: .seconds(3))
        try await record(app, zooms: ["1x zoom"])
        app.buttons["Resolution"].tap()
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(app.buttons["Resolution"].value as? String, "4K")
    }

    @MainActor private func setFrameRate(_ app: XCUIApplication, _ fps: String) async throws {
        let button = app.buttons["Frames per second"]
        if button.value as? String != fps { button.tap() }
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(button.value as? String, fps)
    }

    @MainActor private func zooms(_ app: XCUIApplication) -> [String] {
        app.buttons.matching(NSPredicate(format: "label ENDSWITH 'x zoom'")).allElementsBoundByIndex.map(\.label)
    }

    @MainActor private func record(_ app: XCUIApplication, zooms: [String]) async throws {
        app.buttons["Record"].tap()
        XCTAssertTrue(app.buttons["Stop recording"].waitForExistence(timeout: 5))
        for zoom in zooms {
            app.buttons[zoom].tap()
            try await Task.sleep(for: .seconds(1.5))
            XCTAssertTrue(app.buttons[zoom].isSelected, zoom)
        }
        app.buttons["Stop recording"].tap()
        let ready = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: app.buttons["Record"])
        await fulfillment(of: [ready], timeout: 30)
        // In 4K the overlay is added now, then the video goes to Photos.
        let progress = app.staticTexts["Adding overlay…"]
        _ = progress.waitForExistence(timeout: 3)
        let started = Date.now
        XCTAssertTrue(progress.waitForNonExistence(timeout: 60), "the overlay never finished")
        print("OVERLAY took \(Date.now.timeIntervalSince(started)) s")
        XCTAssertFalse(app.alerts.firstMatch.exists, "saving reported a problem")
    }
}
