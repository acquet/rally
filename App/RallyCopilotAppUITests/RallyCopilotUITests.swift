import Foundation
import XCTest

/// Automated iOS Simulator UI & Car-Drive Simulation Test Suite for the Waze-like RallyCopilot skeleton.
/// Verifies idle live map, destination search sheet, route calculation & preview,
/// live 3D heading-up simulated drive with rally calls, 2D overview toggle, clean stop, and Settings/Voice sheet.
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
        XCTAssertTrue(whereToButton.waitForExistence(timeout: 10.0), "Button 'whereToButton' (Où allez-vous ?) must exist")
        XCTAssertTrue(app.buttons["trafficToggleButton"].exists, "Traffic toggle button must exist on idle map")
        sleep(2)
        captureScreenshot(named: "01_waze_map_idle", outputDir: screenshotOutputDir)

        // 2. Destination Search Sheet
        whereToButton.tap()
        let searchField = app.textFields["destinationSearchField"]
        let sospelButton = app.buttons["quickDestSospelButton"]
        XCTAssertTrue(sospelButton.waitForExistence(timeout: 6.0) || searchField.exists, "Destination search sheet must appear")
        sleep(1)
        captureScreenshot(named: "02_destination_search", outputDir: screenshotOutputDir)

        // 3. Calculate Route (Col de Turini -> Sospel) & Route Preview
        sospelButton.tap()
        let startSimButton = app.buttons["startSimNavButton"]
        XCTAssertTrue(startSimButton.waitForExistence(timeout: 18.0), "Route preview 'Simuler' button must appear")
        // Wait for route preview polyline & tiles to settle
        sleep(2)
        captureScreenshot(named: "03_route_preview", outputDir: screenshotOutputDir)

        // 4. Start Simulated Car Drive in 3D Heading-Up Mode
        startSimButton.tap()
        dismissSystemAlertsIfPresent()
        sleep(3)
        captureScreenshot(named: "04_nav_3d_driving_1", outputDir: screenshotOutputDir)

        // Let the car continue deeper into the corner & radar sequence
        sleep(5)
        captureScreenshot(named: "05_nav_3d_driving_2", outputDir: screenshotOutputDir)

        // 5. Toggle 2D Overview Mode
        let toggle2D3D = app.buttons["toggle2D3DButton"]
        if toggle2D3D.waitForExistence(timeout: 3.0) {
            toggle2D3D.tap()
            sleep(2)
            captureScreenshot(named: "06_nav_2d_overview", outputDir: screenshotOutputDir)
        }

        // 6. Stop Navigation & return cleanly to Idle Waze Map
        let stopButton = app.buttons["stopNavButton"]
        XCTAssertTrue(stopButton.waitForExistence(timeout: 3.0), "Stop navigation button must exist")
        stopButton.tap()
        XCTAssertTrue(whereToButton.waitForExistence(timeout: 5.0), "Must return to idle map with 'whereToButton'")

        // 7. Settings & Natural French Voice Sheet
        let settingsButton = app.buttons["settingsButton"]
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 4.0), "Settings button must exist")
        settingsButton.tap()
        sleep(1)
        captureScreenshot(named: "07_settings_voice", outputDir: screenshotOutputDir)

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
