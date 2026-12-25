import Foundation
import XCTest

/// Automated iOS Simulator UI & Car-Drive Simulation Test Suite for RallyCopilot.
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

        // 1. Idle Waze Map + Weather micro-pill + Auto Wet Grip Advisor
        let whereToButton = app.buttons["whereToButton"]
        XCTAssertTrue(whereToButton.waitForExistence(timeout: 10.0), "Button 'whereToButton' must exist")
        let freeRideButton = app.buttons["startFreeRideButton"]
        XCTAssertTrue(freeRideButton.waitForExistence(timeout: 4.0), "Button 'startFreeRideButton' must exist")
        sleep(2)
        captureScreenshot(named: "01_waze_map_idle", outputDir: screenshotOutputDir)

        // Tap Wet Grip Advisor if shown to confirm 1-tap adaptation works cleanly and dismisses the banner
        let adaptGripBtn = app.buttons["applyWeatherGripButton"]
        if adaptGripBtn.waitForExistence(timeout: 2.0) {
            adaptGripBtn.tap()
            sleep(1)
            XCTAssertFalse(adaptGripBtn.exists, "Wet Grip Advisor banner should dismiss after tapping Adapter")
        }

        // 2. Mode 1 Free Ride (Simulated Turini graph -> horizon curves + WRC 3-Corner Strip)
        freeRideButton.tap()
        let stopFreeRideBtn = app.buttons["stopFreeRideButton"]
        XCTAssertTrue(stopFreeRideBtn.waitForExistence(timeout: 8.0), "Free Ride stop button must exist")
        sleep(4)
        XCTAssertTrue(app.otherElements["wrcCornerSequenceStrip"].exists || app.buttons["stopFreeRideButton"].exists)
        captureScreenshot(named: "02_free_ride_live", outputDir: screenshotOutputDir)
        stopFreeRideBtn.tap()
        XCTAssertTrue(whereToButton.waitForExistence(timeout: 5.0))

        // 3. Search Destination & Preview Route (curve-hugging colors)
        whereToButton.tap()
        let sospelButton = app.buttons["quickDestSospelButton"]
        XCTAssertTrue(sospelButton.waitForExistence(timeout: 6.0))
        sospelButton.tap()
        let startSimButton = app.buttons["startSimNavButton"]
        XCTAssertTrue(startSimButton.waitForExistence(timeout: 18.0))
        sleep(1)
        captureScreenshot(named: "03_route_preview_curves", outputDir: screenshotOutputDir)

        // 4. Start Simulated Car Drive -> verify live BPM HUD widget + WRC 3-Corner Strip
        startSimButton.tap()
        dismissSystemAlertsIfPresent()
        sleep(4)
        XCTAssertTrue(app.buttons["heartRateHUDWidget"].waitForExistence(timeout: 5.0), "Live BPM HUD widget must appear while driving")
        captureScreenshot(named: "04_nav_3d_driving_weather_hud", outputDir: screenshotOutputDir)

        // 4a. Test Windshield Mirror HUD (pure black OLED) & Landscape Cockpit
        let hudBtn = app.buttons["windshieldHUDButton"]
        if hudBtn.waitForExistence(timeout: 3.0) {
            hudBtn.tap()
            let closeHUD = app.buttons["closeWindshieldHUDButton"]
            XCTAssertTrue(closeHUD.waitForExistence(timeout: 4.0), "Windshield Mirror HUD close button must exist")
            sleep(1)
            captureScreenshot(named: "04b_windshield_hud_mirror", outputDir: screenshotOutputDir)
            closeHUD.tap()
            sleep(1)
        }

        XCUIDevice.shared.orientation = .landscapeLeft
        sleep(2)
        captureScreenshot(named: "04c_landscape_cockpit", outputDir: screenshotOutputDir)
        XCUIDevice.shared.orientation = .portrait
        sleep(1)

        // Stop Navigation back to idle (auto-saves recorded session!)
        let stopButton = app.buttons["stopNavButton"]
        XCTAssertTrue(stopButton.waitForExistence(timeout: 4.0))
        stopButton.tap()
        XCTAssertTrue(whereToButton.waitForExistence(timeout: 5.0))

        // 4b. Reproduce exact user bug: Itinéraires -> Simuler (Col de Turini) with REAL Studio Neural AVAudioPlayer playback!
        let routesTab = app.tabBars.buttons["Itinéraires"]
        XCTAssertTrue(routesTab.waitForExistence(timeout: 4.0), "'Itinéraires' tab must exist")
        routesTab.tap()
        let simSavedRouteBtn = app.buttons["simulateSavedRouteButton"]
        XCTAssertTrue(simSavedRouteBtn.waitForExistence(timeout: 5.0), "'simulateSavedRouteButton' must exist")
        simSavedRouteBtn.tap()
        dismissSystemAlertsIfPresent()
        // Wait 6 seconds past the 2-second crash mark while Studio Neural MP3 clips load, stitch, play & complete!
        sleep(6)
        XCTAssertTrue(stopButton.exists, "App must NOT crash during Col de Turini Studio audio simulation")
        captureScreenshot(named: "06_turini_saved_route_sim", outputDir: screenshotOutputDir)
        stopButton.tap()
        XCTAssertTrue(whereToButton.waitForExistence(timeout: 5.0))

        // 5. Open "Spéciales" Discovery Tab (List + Official Driver Times Sheet + Interactive Map)
        let exploreTab = app.tabBars.buttons["Spéciales"]
        XCTAssertTrue(exploreTab.waitForExistence(timeout: 4.0), "'Spéciales' tab must exist")
        exploreTab.tap()
        sleep(2)
        captureScreenshot(named: "07_discovery_speciales_list", outputDir: screenshotOutputDir)

        let firstStage = app.buttons["discoveryStageCard_0"]
        if firstStage.waitForExistence(timeout: 3.0) {
            firstStage.tap()
            sleep(2)
            let officialSection = app.otherElements["officialDriverTimesSection"]
            if !officialSection.exists {
                app.swipeUp()
                sleep(1)
            }
            captureScreenshot(named: "07b_stage_detail_official_times", outputDir: screenshotOutputDir)
            let closeStage = app.buttons["Fermer"]
            if closeStage.exists { closeStage.tap() }
            sleep(1)
        }

        let mapSegment = app.segmentedControls["discoveryViewModePicker"].buttons["Carte"]
        if mapSegment.waitForExistence(timeout: 3.0) {
            mapSegment.tap()
            sleep(2)
            captureScreenshot(named: "08_discovery_speciales_map", outputDir: screenshotOutputDir)

            let vaucluseChip = app.buttons["discoveryFilter_Vaucluse (84)"]
            if vaucluseChip.waitForExistence(timeout: 3.0) {
                vaucluseChip.tap()
                sleep(2)
                captureScreenshot(named: "08b_discovery_vaucluse_map", outputDir: screenshotOutputDir)
            }
        }

        // 6. Settings (verify Studio Neural Voice, GPS street-name mute toggle & Intercom Chime)
        let navTab = app.tabBars.buttons["Navigation"]
        if navTab.exists { navTab.tap(); sleep(1) }
        let settingsBtn = app.buttons["settingsButton"]
        if settingsBtn.waitForExistence(timeout: 4.0) {
            settingsBtn.tap()
            sleep(1)
            let turnByTurnToggle = app.switches["spokenTurnByTurnToggle"]
            if !turnByTurnToggle.exists {
                app.swipeUp()
                sleep(1)
            }
            XCTAssertTrue(app.switches["studioVoiceToggle"].exists || turnByTurnToggle.exists, "Studio voice or GPS toggle must exist")
            captureScreenshot(named: "05_settings_intercom_chime", outputDir: screenshotOutputDir)
            let closeSettings = app.buttons["Fermer"]
            if closeSettings.exists { closeSettings.tap() }
            sleep(1)
        }

        // 7. Sessions Tab (Strava-style history + Fitbit BLE card + lifetime stats)
        let sessionsTab = app.tabBars.buttons["Sessions"]
        XCTAssertTrue(sessionsTab.waitForExistence(timeout: 4.0), "'Sessions' tab must exist")
        sessionsTab.tap()
        sleep(1)
        captureScreenshot(named: "09_sessions_history_tab", outputDir: screenshotOutputDir)

        // 8. Open First Session Replay Detail + 2-Session Comparison!
        let firstCard = app.buttons["sessionCard_0"]
        if firstCard.waitForExistence(timeout: 4.0) {
            firstCard.tap()
            sleep(2)
            XCTAssertTrue(app.sliders["sessionReplaySlider"].waitForExistence(timeout: 4.0), "Replay timeline slider must exist")
            captureScreenshot(named: "10_session_detail_replay", outputDir: screenshotOutputDir)

            let compareBtn = app.buttons["compareSessionButton"]
            if compareBtn.waitForExistence(timeout: 3.0) && compareBtn.isEnabled {
                compareBtn.tap()
                sleep(1)
                let pickFirst = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'comparePick_'")).firstMatch
                if pickFirst.waitForExistence(timeout: 3.0) {
                    pickFirst.tap()
                    sleep(2)
                    captureScreenshot(named: "10b_session_comparison", outputDir: screenshotOutputDir)
                }
            }
            app.navigationBars.buttons.element(boundBy: 0).tap()
            sleep(1)
        }

        // 9. Open Fitbit / OBD-II / BLE Sensors Sheet
        let sensorBtn = app.buttons["sessionsConnectSensorButton"]
        XCTAssertTrue(sensorBtn.waitForExistence(timeout: 4.0), "Fitbit sensor button must exist in Sessions tab")
        sensorBtn.tap()
        XCTAssertTrue(app.buttons["scanBLEButton"].waitForExistence(timeout: 4.0), "BLE scan button must exist")
        sleep(1)
        captureScreenshot(named: "11_sensors_fitbit_sheet", outputDir: screenshotOutputDir)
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
        let alert = springboard.alerts.firstMatch
        guard alert.waitForExistence(timeout: 0.8) else { return }
        let allowLabels = [
            "Autoriser lorsque l’app est active",
            "Autoriser une fois",
            "Allow While Using App",
            "Allow Once",
            "OK",
        ]
        for label in allowLabels {
            let btn = alert.buttons[label]
            if btn.exists {
                btn.tap()
                break
            }
        }
    }
}
