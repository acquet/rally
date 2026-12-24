import Foundation
import XCTest

/// Automated iOS Simulator UI & Car-Drive Simulation Test Suite.
/// Navigates through every screen of RallyCopilot, drives a simulated rally stage in 3D Map mode,
/// verifies zero crashes/freezes, and exports PNG screenshots for automated visual AI inspection.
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

        // 1. Safety Disclaimer Sheet (first launch)
        let acceptButton = app.buttons["J'ai compris — Continuer"]
        if acceptButton.waitForExistence(timeout: 5.0) {
            captureScreenshot(named: "01_safety_disclaimer", outputDir: screenshotOutputDir)
            acceptButton.tap()
        }

        // Dismiss iOS system location permission alert if presented
        dismissSystemAlertsIfPresent()

        // 2. Projects Tab (verify demo Col de Turini project loaded)
        let projectsTab = app.tabBars.buttons["Projets"]
        XCTAssertTrue(projectsTab.waitForExistence(timeout: 8.0), "TabBar 'Projets' must exist")
        projectsTab.tap()
        sleep(1)
        captureScreenshot(named: "02_projects", outputDir: screenshotOutputDir)

        // 3. GPS / Route Planner Tab (Départ / Détours / Arrivée / Petites Routes)
        let gpsTab = app.tabBars.buttons["GPS / Trajet"]
        XCTAssertTrue(gpsTab.waitForExistence(timeout: 5.0), "TabBar 'GPS / Trajet' must exist")
        gpsTab.tap()
        sleep(1)
        captureScreenshot(named: "03_gps_route_planner", outputDir: screenshotOutputDir)

        // 4. Map & Custom Calls Tab
        let mapTab = app.tabBars.buttons["Carte & Calls"]
        XCTAssertTrue(mapTab.waitForExistence(timeout: 5.0), "TabBar 'Carte & Calls' must exist")
        mapTab.tap()
        sleep(2)
        captureScreenshot(named: "04_map_and_calls", outputDir: screenshotOutputDir)

        // 5. Live Driving Tab -> Start Simulated Car Drive on 3D Map!
        let driveTab = app.tabBars.buttons["Conduite"]
        XCTAssertTrue(driveTab.waitForExistence(timeout: 5.0), "TabBar 'Conduite' must exist")
        driveTab.tap()
        sleep(2)
        captureScreenshot(named: "05_drive_ready", outputDir: screenshotOutputDir)

        // Tap "DÉMARRER LE COPILOTE" to start the simulated car moving along Col de Turini
        let startButton = app.buttons["DÉMARRER LE COPILOTE"]
        XCTAssertTrue(startButton.waitForExistence(timeout: 5.0), "Start Co-Driver button must exist")
        startButton.tap()
        dismissSystemAlertsIfPresent()

        // Let the simulated car drive for 4 seconds into the first corner sequence
        sleep(4)
        captureScreenshot(named: "06_drive_3d_car_moving_1", outputDir: screenshotOutputDir)

        // Let the car continue another 5 seconds deeper into the stage
        sleep(5)
        captureScreenshot(named: "07_drive_3d_car_moving_2", outputDir: screenshotOutputDir)

        // Toggle to Pure OLED HUD mode to verify both driving layouts
        let toggleHUDButton = app.buttons["Vue HUD OLED"]
        if toggleHUDButton.exists {
            toggleHUDButton.tap()
            sleep(1)
            captureScreenshot(named: "08_drive_oled_hud", outputDir: screenshotOutputDir)
        }

        // Stop the co-driver cleanly
        let stopButton = app.buttons["ARRÊTER LE COPILOTE"]
        if stopButton.waitForExistence(timeout: 3.0) {
            stopButton.tap()
            sleep(1)
        }

        // 6. Briefing & Telemetry Tab (Speed/Altitude Charts + Editable PaceNotes)
        let briefingTab = app.tabBars.buttons["Briefing"]
        XCTAssertTrue(briefingTab.waitForExistence(timeout: 5.0), "TabBar 'Briefing' must exist")
        briefingTab.tap()
        sleep(1)
        captureScreenshot(named: "09_briefing_charts", outputDir: screenshotOutputDir)

        // 7. Settings & Natural French Voice Sheet (via top-right toolbar button)
        let settingsButton = app.navigationBars.buttons.element(boundBy: app.navigationBars.buttons.count - 1)
        if settingsButton.exists {
            settingsButton.tap()
            sleep(1)
            captureScreenshot(named: "10_settings_voice", outputDir: screenshotOutputDir)

            let closeBtn = app.buttons["Fermer"]
            if closeBtn.exists {
                closeBtn.tap()
            }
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
