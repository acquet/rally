import Foundation
import XCTest

/// Automated iOS Simulator UI & Car-Drive Simulation Test Suite for RallyCopilot.
/// Verifies idle map + weather micro-pill + map template picker, route preview,
/// 3D heading-up simulated drive, pan detach & recenter magnet-lock,
/// Itinéraires tab (offline enriched route), Chrono tab (segment live simulation),
/// and full HUD Customizer sheet.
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

        // 1. Idle Waze Map + Weather micro-pill
        let whereToButton = app.buttons["whereToButton"]
        XCTAssertTrue(whereToButton.waitForExistence(timeout: 10.0), "Button 'whereToButton' must exist")
        XCTAssertTrue(app.buttons["mapTemplateButton"].exists, "Map template button must exist")
        sleep(2)
        captureScreenshot(named: "01_waze_map_idle", outputDir: screenshotOutputDir)

        // 2. Map Template Picker Sheet
        app.buttons["mapTemplateButton"].tap()
        let hybridBtn = app.buttons["mapTemplate_hybridSatellite"]
        XCTAssertTrue(hybridBtn.waitForExistence(timeout: 4.0), "Map template picker must appear")
        sleep(1)
        captureScreenshot(named: "02_map_template_picker", outputDir: screenshotOutputDir)
        let okBtn = app.buttons["OK"]
        if okBtn.exists { okBtn.tap() }

        // 3. Search Destination & Preview Route (with Enregistrer chip)
        whereToButton.tap()
        let sospelButton = app.buttons["quickDestSospelButton"]
        XCTAssertTrue(sospelButton.waitForExistence(timeout: 6.0), "Destination search sheet must appear")
        sospelButton.tap()
        let startSimButton = app.buttons["startSimNavButton"]
        XCTAssertTrue(startSimButton.waitForExistence(timeout: 18.0), "Route preview 'Simuler' button must appear")
        sleep(2)
        captureScreenshot(named: "03_route_preview", outputDir: screenshotOutputDir)

        // 4. Start Simulated Car Drive in 3D Heading-Up Mode with Weather HUD
        startSimButton.tap()
        dismissSystemAlertsIfPresent()
        sleep(3)
        captureScreenshot(named: "04_nav_3d_driving_weather_hud", outputDir: screenshotOutputDir)

        // 5. Pan map manually -> verify 'Recentrer' appears, then tap 'Recentrer' to magnet-lock
        let dragStart = app.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.52))
        let dragEnd = app.coordinate(withNormalizedOffset: CGVector(dx: 0.82, dy: 0.65))
        dragStart.press(forDuration: 0.05, thenDragTo: dragEnd)
        let recenterBtn = app.buttons["recenterButton"]
        XCTAssertTrue(recenterBtn.waitForExistence(timeout: 4.0), "Dragging the map must reveal 'recenterButton'")
        recenterBtn.tap()
        sleep(2)
        XCTAssertFalse(recenterBtn.exists, "Tapping 'Recentrer' must re-lock camera onto vehicle heading")
        captureScreenshot(named: "05_nav_panned_and_recentered", outputDir: screenshotOutputDir)

        // Stop Navigation back to idle
        let stopButton = app.buttons["stopNavButton"]
        XCTAssertTrue(stopButton.waitForExistence(timeout: 3.0), "Stop navigation button must exist")
        stopButton.tap()
        XCTAssertTrue(whereToButton.waitForExistence(timeout: 5.0), "Must return to idle map")

        // 6. Itinéraires Tab (Predefined & Offline-Enriched Route)
        let routesTab = app.tabBars.buttons["Itinéraires"]
        XCTAssertTrue(routesTab.waitForExistence(timeout: 4.0), "'Itinéraires' tab must exist")
        routesTab.tap()
        sleep(1)
        captureScreenshot(named: "06_saved_routes_tab", outputDir: screenshotOutputDir)

        // 7. Chrono Tab (Timed Course Segments)
        let chronoTab = app.tabBars.buttons["Chrono"]
        XCTAssertTrue(chronoTab.waitForExistence(timeout: 4.0), "'Chrono' tab must exist")
        chronoTab.tap()
        sleep(1)
        captureScreenshot(named: "07_chrono_segments_tab", outputDir: screenshotOutputDir)

        // 8. Simulate Timed Segment -> Live Auto-Start Chrono Strip on 3D Map
        let simSegBtn = app.buttons["simulateSegmentButton_Col de Turini — Chrono Démo"]
        if simSegBtn.waitForExistence(timeout: 4.0) {
            simSegBtn.tap()
            dismissSystemAlertsIfPresent()
            sleep(5)
            captureScreenshot(named: "08_chrono_live_running", outputDir: screenshotOutputDir)
            if stopButton.waitForExistence(timeout: 3.0) {
                stopButton.tap()
            }
        } else {
            app.tabBars.buttons["Navigation"].tap()
        }

        // 9. Settings -> HUD Customizer Sheet
        let settingsButton = app.buttons["settingsButton"]
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 5.0), "Settings button must exist")
        settingsButton.tap()
        let openHUD = app.buttons["openHUDCustomizerButton"]
        XCTAssertTrue(openHUD.waitForExistence(timeout: 4.0), "'openHUDCustomizerButton' must exist")
        openHUD.tap()
        XCTAssertTrue(app.buttons["hudPresetRallyProButton"].waitForExistence(timeout: 4.0), "HUD customizer sheet must appear")
        sleep(1)
        captureScreenshot(named: "09_hud_customizer", outputDir: screenshotOutputDir)

        let closeBtn = app.buttons["Fermer"]
        if closeBtn.exists { closeBtn.tap() }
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
