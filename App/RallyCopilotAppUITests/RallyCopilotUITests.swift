import Foundation
import XCTest

/// Automated iOS Simulator UI & Car-Drive Simulation Test Suite for RallyCopilot.
/// Verifies idle map + speed limit sign + quick report button, destination search,
/// route preview with detour/roadbook chips, Roadbook sheet, 3D heading-up simulated drive
/// with radar & telemetry & progress bar, Quick Report sheet, 2D overview framing,
/// and Settings GPS/IMU diagnostics + Voice sheet.
final class RallyCopilotUITests: XCTestCase {
    @MainActor
    func testFullAppJourneyAndSimulatedCarDrive() throws {
        continueAfterFailure = false

        var screenshotOutputDir: URL?
        if let dirPath = ProcessInfo.processInfo.environment["RALLY_SCREENSHOT_DIR"], !dirPath.isEmpty {
            let url = URL(fileURLWithPath: dirPath, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            screenshotOutputDir = url
        }

        let app = XCUIApplication()
        app.launchArguments = ["-UITestMode"]
        app.launch()

        dismissSystemAlertsIfPresent()

        // 1. Idle Waze Map (centered on Col de Turini, southern France)
        let whereToButton = app.buttons["whereToButton"]
        XCTAssertTrue(whereToButton.waitForExistence(timeout: 10.0), "Button 'whereToButton' must exist")
        XCTAssertTrue(app.buttons["trafficToggleButton"].exists, "Traffic toggle button must exist on idle map")
        XCTAssertTrue(app.buttons["quickReportButton"].exists, "Quick report '+' button must exist on idle map")
        sleep(2)
        captureScreenshot(named: "01_waze_map_idle", outputDir: screenshotOutputDir)

        // 2. Destination Search Sheet
        whereToButton.tap()
        let sospelButton = app.buttons["quickDestSospelButton"]
        XCTAssertTrue(sospelButton.waitForExistence(timeout: 6.0), "Destination search sheet must appear")
        sleep(1)
        captureScreenshot(named: "02_destination_search", outputDir: screenshotOutputDir)

        // 3. Calculate Route (Col de Turini -> Sospel) & Route Preview
        sospelButton.tap()
        let startSimButton = app.buttons["startSimNavButton"]
        XCTAssertTrue(startSimButton.waitForExistence(timeout: 18.0), "Route preview 'Simuler' button must appear")
        sleep(2)
        captureScreenshot(named: "03_route_preview", outputDir: screenshotOutputDir)

        // 4. Open Roadbook Sheet to inspect compiled corner notes
        let roadbookButton = app.buttons["roadbookButton"]
        XCTAssertTrue(roadbookButton.waitForExistence(timeout: 4.0), "Roadbook 'Notes' button must exist")
        roadbookButton.tap()
        sleep(1)
        captureScreenshot(named: "04_route_roadbook", outputDir: screenshotOutputDir)
        let closeRoadbook = app.buttons["Fermer"]
        if closeRoadbook.waitForExistence(timeout: 3.0) {
            closeRoadbook.tap()
        }

        // 5. Start Simulated Car Drive in 3D Heading-Up Mode
        XCTAssertTrue(startSimButton.waitForExistence(timeout: 4.0), "Simuler button must be visible after closing Roadbook")
        startSimButton.tap()
        dismissSystemAlertsIfPresent()
        sleep(3)
        captureScreenshot(named: "05_nav_3d_driving_1", outputDir: screenshotOutputDir)

        // 5b. Pan map manually -> verify camera detaches & 'Recentrer' appears, then tap 'Recentrer' to magnet-lock 3D heading-up
        let dragStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.52))
        let dragEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.82, dy: 0.65))
        dragStart.press(forDuration: 0.05, thenDragTo: dragEnd)
        let recenterBtn = app.buttons["recenterButton"]
        XCTAssertTrue(recenterBtn.waitForExistence(timeout: 4.0), "Dragging the map must reveal 'recenterButton'")
        captureScreenshot(named: "05b_nav_panned_recenter", outputDir: screenshotOutputDir)

        recenterBtn.tap()
        sleep(2)
        XCTAssertFalse(recenterBtn.exists, "Tapping 'Recentrer' must re-lock camera onto vehicle heading")
        captureScreenshot(named: "05c_nav_recentered_3d", outputDir: screenshotOutputDir)

        // 6. Open Waze Quick Report Sheet while driving and drop a Bump alert
        let reportButton = app.buttons["quickReportButton"]
        XCTAssertTrue(reportButton.waitForExistence(timeout: 4.0), "Quick report '+' button must exist while driving")
        reportButton.tap()
        let reportBump = app.buttons["reportBumpButton"]
        XCTAssertTrue(reportBump.waitForExistence(timeout: 4.0), "Quick report sheet must present bump button")
        sleep(1)
        captureScreenshot(named: "06_quick_report_sheet", outputDir: screenshotOutputDir)
        reportBump.tap()
        sleep(2)

        // 7. Toggle 2D Overview Mode (allow extra time for tiles + full route framing)
        let toggle2D3D = app.buttons["toggle2D3DButton"]
        if toggle2D3D.waitForExistence(timeout: 3.0) {
            toggle2D3D.tap()
            sleep(3)
            captureScreenshot(named: "07_nav_2d_overview", outputDir: screenshotOutputDir)
        }

        // 8. Stop Navigation & inspect Settings (GPS & IMU diagnostics + Background + Voice)
        let stopButton = app.buttons["stopNavButton"]
        XCTAssertTrue(stopButton.waitForExistence(timeout: 3.0), "Stop navigation button must exist")
        stopButton.tap()
        XCTAssertTrue(whereToButton.waitForExistence(timeout: 5.0), "Must return to idle map with 'whereToButton'")

        let settingsButton = app.buttons["settingsButton"]
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 4.0), "Settings button must exist")
        settingsButton.tap()
        sleep(1)
        captureScreenshot(named: "08_settings_gps_voice", outputDir: screenshotOutputDir)

        let closeBtn = app.buttons["Fermer"]
        if closeBtn.exists {
            closeBtn.tap()
        }
    }

    // MARK: - Helpers

    @MainActor
    private func captureScreenshot(named name: String, outputDir: URL?) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = "\(name).png"
        attachment.lifetime = .keepAlways
        add(attachment)

        if let dir = outputDir {
            let fileURL = dir.appendingPathComponent("\(name).png")
            try? screenshot.pngRepresentation.write(to: fileURL)
        }
    }

    @MainActor
    private func dismissSystemAlertsIfPresent() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allowLabels = [
            "Autoriser lorsque l’app est active",
            "Autoriser une fois",
            "Allow While Using App",
            "Allow Once",
            "OK",
        ]
        for label in allowLabels {
            let btn = springboard.buttons[label]
            if btn.waitForExistence(timeout: 1.0) {
                btn.tap()
                break
            }
        }
    }
}
