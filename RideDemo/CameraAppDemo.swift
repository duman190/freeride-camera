import XCTest

/// Films the same view with Apple's Camera app and with ours, to compare the videos.
/// Leaves the Camera app's settings as they are and goes back to its photo mode.
final class CameraAppDemo: XCTestCase {
    private let seconds = 12.0

    @MainActor func testFilmWithBoth() async throws {
        let camera = XCUIApplication(bundleIdentifier: "com.apple.camera")
        camera.launch()
        let video = camera.buttons["VideoModeButton"]
        XCTAssertTrue(video.waitForExistence(timeout: 10))
        video.tap()
        try await Task.sleep(for: .seconds(2))
        print("TREE-START\n\(camera.debugDescription)\nTREE-END")
        attach(camera, "camera-video-mode")
        let record = camera.buttons["VideoCapture"]
        XCTAssertTrue(record.waitForExistence(timeout: 5))
        record.tap()
        try await Task.sleep(for: .seconds(seconds))
        record.tap()
        try await Task.sleep(for: .seconds(2))
        attach(camera, "camera-after")
        camera.buttons["PhotoModeButton"].tap()
        camera.terminate()

        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.buttons["Record"].waitForExistence(timeout: 15))
        try await Task.sleep(for: .seconds(2))
        if app.buttons["Resolution"].value as? String != "4K" { app.buttons["Resolution"].tap() }
        if app.buttons["Frames per second"].value as? String != "60" { app.buttons["Frames per second"].tap() }
        try await Task.sleep(for: .seconds(2))
        attach(app, "ours")
        app.buttons["Record"].tap()
        XCTAssertTrue(app.buttons["Stop recording"].waitForExistence(timeout: 5))
        try await Task.sleep(for: .seconds(seconds))
        app.buttons["Stop recording"].tap()
        let progress = app.staticTexts["Adding overlay…"]
        _ = progress.waitForExistence(timeout: 5)
        XCTAssertTrue(progress.waitForNonExistence(timeout: 90), "the overlay never finished")
        XCTAssertFalse(app.alerts.firstMatch.exists)
        attach(app, "ours-after")
    }

    /// 4K 60 with HDR off and on, then a selfie. The overlay is added to all three.
    @MainActor func testHDRSwitch() async throws {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.buttons["Record"].waitForExistence(timeout: 15))
        try await Task.sleep(for: .seconds(2))
        for (hdr, selfie) in [("Off", false), ("On", false), ("On", true)] {
            if app.buttons["HDR"].value as? String != hdr { app.buttons["HDR"].tap() }
            if selfie { app.buttons["Switch camera"].tap() }
            try await Task.sleep(for: .seconds(3))
            XCTAssertEqual(app.buttons["HDR"].value as? String, hdr)
            attach(app, "hdr-\(hdr)-\(selfie)")
            app.buttons["Record"].tap()
            try await Task.sleep(for: .seconds(6))
            app.buttons["Stop recording"].tap()
            let progress = app.staticTexts["Adding overlay…"], started = Date.now
            _ = progress.waitForExistence(timeout: 3)
            XCTAssertTrue(progress.waitForNonExistence(timeout: 90), "the overlay never finished")
            print("OVERLAY hdr \(hdr) selfie \(selfie) took \(Date.now.timeIntervalSince(started)) s")
            XCTAssertFalse(app.alerts.firstMatch.exists)
        }
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
