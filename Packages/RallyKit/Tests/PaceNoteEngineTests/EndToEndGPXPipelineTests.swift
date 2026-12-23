import CoreGeo
import Foundation
import PaceNoteEngine
import XCTest

final class EndToEndGPXPipelineTests: XCTestCase {
    private func loadTuriniGPX() throws -> Data {
        guard let url = Bundle.module.url(
            forResource: "col_du_turini_sample",
            withExtension: "gpx",
            subdirectory: "Fixtures"
        ) else {
            throw NSError(domain: "FixtureError", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Missing Fixtures/col_du_turini_sample.gpx in test bundle",
            ])
        }
        return try Data(contentsOf: url)
    }

    func testColDeTuriniEnrichedPipelineRecoversFullStageFeatures() throws {
        let gpxData = try loadTuriniGPX()
        let pipeline = PaceNotePipeline()

        var config = PaceNoteEngineConfig.enrichedRoute
        config.elevationQuality = .mediumDEM // Realistic DEM mode for GPX fixture

        let package = try pipeline.compile(
            gpxData: gpxData,
            vehicle: .sportRoadCar,
            grip: .dryAsphalt,
            config: config
        )

        XCTAssertEqual(package.name, "Col de Turini - Spéciale Test")
        XCTAssertEqual(package.schemaVersion, EnrichedRoutePackage.currentSchemaVersion)
        XCTAssertEqual(package.totalLengthMeters, 1550.0, accuracy: 40.0)
        XCTAssertEqual(package.checksum.count, 64)
        XCTAssertEqual(package.checksum, package.computeChecksum())

        // Verify expected rally corner sequence (7 distinct features along the 1.55 km pass)
        XCTAssertGreaterThanOrEqual(package.paceNotes.count, 6)
        XCTAssertLessThanOrEqual(package.paceNotes.count, 8)

        // 1. Hairpin Left around s = 630..685 m with hard braking
        let hairpin = package.paceNotes.first { $0.severity == .hairpin }
        XCTAssertNotNil(hairpin, "Expected 180° hairpin on Col de Turini stage")
        if let hp = hairpin {
            XCTAssertEqual(hp.direction, .left)
            XCTAssertEqual(hp.distanceApex, 658.0, accuracy: 25.0)
            XCTAssertEqual(hp.brakingLevel, .hardBrake)
            XCTAssertTrue(hp.spokenText.contains("Épingle gauche"))
        }

        // 2. Tightening right clothoid around s = 380..515 m
        let tightening = package.paceNotes.first { note in
            note.direction == .right && note.modifiers.contains(where: {
                if case .tightens = $0 { return true }
                return false
            })
        }
        XCTAssertNotNil(tightening, "Expected tightening clothoid right corner")

        // 3. Chicane / S-bend linked by `.into` ("sur") around s = 760..880 m
        let chicane = package.paceNotes.first { $0.modifiers.contains(.chicane) && $0.connector == .into }
        XCTAssertNotNil(chicane, "Expected tight S-bend with .chicane and .into ('sur') connector")

        // 4. Double-apex left around s = 1060..1200 m
        let doubleApex = package.paceNotes.first { $0.modifiers.contains(.doubleApex) }
        XCTAssertNotNil(doubleApex, "Expected double-apex corner around s=1130m")

        // 5. Elevation hazards: crest/jump near s = 295 m and dip near s = 970 m
        let crest = package.hazards.first { ($0.type == .crest || $0.type == .jump) && abs($0.s - 295.0) < 25.0 }
        let dip = package.hazards.first { $0.type == .dip && abs($0.s - 970.0) < 25.0 }
        XCTAssertNotNil(crest, "Expected crest/jump near s=295 m")
        XCTAssertNotNil(dip, "Expected compression dip near s=970 m")

        // Every pace note must have non-empty French spoken text and strictly positive target speed
        for note in package.paceNotes {
            XCTAssertFalse(note.spokenText.isEmpty)
            XCTAssertGreaterThan(note.targetSpeedMPS, 5.0)
        }
    }

    func testColDeTuriniFreeRideFastModeProducesValidPackage() throws {
        let gpxData = try loadTuriniGPX()
        let pipeline = PaceNotePipeline()

        let package = try pipeline.compile(
            gpxData: gpxData,
            vehicle: .sportRoadCar,
            grip: .dryAsphalt,
            config: .freeRide
        )

        XCTAssertFalse(package.paceNotes.isEmpty)
        XCTAssertTrue(package.paceNotes.contains(where: { $0.severity == .hairpin }))
        XCTAssertEqual(package.samples.count, package.speedProfile.count)
    }
}
