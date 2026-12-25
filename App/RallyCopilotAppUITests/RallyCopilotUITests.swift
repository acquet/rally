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

        // 1. Idle Waze Map + Weather micro-pill
        let whereToButton = app.buttons["whereToButton"]
        XCTAssertTrue(whereToButton.waitForExistence(timeout: 10.0), "Button 'whereToButton' must exist")
        sleep(2)
        captureScreenshot(named: "01_waze_map_idle", outputDir: screenshotOutputDir)

        // 2. Search Destination & Preview Route
        whereToButton.tap()
        let sospelButton = app.buttons["quickDestSospelButton"]
        XCTAssertTrue(sospelButton.waitForExistence(timeout: 6.0), "Destination search sheet must appear")
        sospelButton.tap()
        let startSimButton = app.buttons["startSimNavButton"]
        XCTAssertTrue(startSimButton.waitForExistence(timeout: 18.0), "Route preview 'Simuler' button must appear")
        sleep(2)
        captureScreenshot(named: "03_route_preview", outputDir: screenshotOutputDir)

        // 3. Start Simulated Car Drive in 3D Heading-Up Mode (verify colored curves hug real road!)
        startSimButton.tap()
        dismissSystemAlertsIfPresent()
        sleep(4)
        captureScreenshot(named: "04_nav_3d_driving_weather_hud", outputDir: screenshotOutputDir)

        // 4. Open Quick Report Sheet (verify new Police reporting tile)
        let reportBtn = app.buttons["quickReportButton"]
        XCTAssertTrue(reportBtn.waitForExistence(timeout: 4.0))
        reportBtn.tap()
        XCTAssertTrue(app.buttons["reportPoliceButton"].waitForExistence(timeout: 4.0), "Police report button must exist")
        sleep(1)
        captureScreenshot(named: "05_quick_report_police", outputDir: screenshotOutputDir)
        let closeReport = app.buttons["Fermer"]
        if closeReport.exists { closeReport.tap() }

        // Stop Navigation back to idle
        let stopButton = app.buttons["stopNavButton"]
        XCTAssertTrue(stopButton.waitForExistence(timeout: 4.0), "Stop navigation button must exist")
        stopButton.tap()
        XCTAssertTrue(whereToButton.waitForExistence(timeout: 5.0))

        // 5. Itinéraires Tab
        let routesTab = app.tabBars.buttons["Itinéraires"]
        XCTAssertTrue(routesTab.waitForExistence(timeout: 4.0))
        routesTab.tap()
        sleep(1)
        captureScreenshot(named: "06_saved_routes_tab", outputDir: screenshotOutputDir)

        // 5b. Open Interactive Map Route Builder (+ -> Nouvel itinéraire)
        let addBtn = app.buttons["savedRoutesAddButton"]
        if addBtn.waitForExistence(timeout: 3.0) {
            addBtn.tap()
            let newItem = app.buttons["Nouvel itinéraire A → B"]
            if newItem.waitForExistence(timeout: 3.0) {
                newItem.tap()
                XCTAssertTrue(app.buttons["routeBuilderPlacePinButton"].waitForExistence(timeout: 4.0), "Route builder map must open")
                sleep(2)
                captureScreenshot(named: "06b_route_builder_map", outputDir: screenshotOutputDir)
                let cancelBtn = app.buttons["Annuler"]
                if cancelBtn.exists { cancelBtn.tap() }
            }
        }

        // 5c. Open Custom Route Calls Editor
        let editCallsBtn = app.buttons["editRouteCallsButton"]
        if editCallsBtn.waitForExistence(timeout: 4.0) {
            editCallsBtn.tap()
            XCTAssertTrue(app.buttons["addCustomCallOnMapButton"].waitForExistence(timeout: 4.0), "Calls editor map must open")
            sleep(2)
            captureScreenshot(named: "06c_route_calls_editor", outputDir: screenshotOutputDir)
            let closeEditor = app.buttons["Fermer"]
            if closeEditor.exists { closeEditor.tap() }
        }

        // 6. Chrono Tab
        let chronoTab = app.tabBars.buttons["Chrono"]
        XCTAssertTrue(chronoTab.waitForExistence(timeout: 4.0))
        chronoTab.tap()
        sleep(1)
        captureScreenshot(named: "07_chrono_segments_tab", outputDir: screenshotOutputDir)

        // 6b. Open Interactive Map Segment Builder ("Créer")
        let createSegBtn = app.buttons["createSegmentMapButton"]
        if createSegBtn.waitForExistence(timeout: 4.0) {
            createSegBtn.tap()
            XCTAssertTrue(app.buttons["segmentBuilderPlacePinButton"].waitForExistence(timeout: 4.0), "Segment builder map must open")
            sleep(2)
            captureScreenshot(named: "07b_segment_builder_map", outputDir: screenshotOutputDir)
            let cancelSeg = app.buttons["Annuler"]
            if cancelSeg.exists { cancelSeg.tap() }
        }

        // 7. Simulate Timed Segment -> Live Auto-Start Chrono Strip on 3D Map
        let simSegBtn = app.buttons["simulateSegmentButton_Col de Turini — Chrono Démo"]
        if simSegBtn.waitForExistence(timeout: 4.0) {
            simSegBtn.tap()
            dismissSystemAlertsIfPresent()
            sleep(5)
            captureScreenshot(named: "08_chrono_live_running", outputDir: screenshotOutputDir)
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
