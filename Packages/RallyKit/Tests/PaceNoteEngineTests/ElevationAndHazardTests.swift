import CoreGeo
import PaceNoteEngine
import XCTest

final class ElevationAndHazardTests: XCTestCase {
    private let pipeline = PaceNotePipeline()

    func testParabolicCrestAndSteepDropDetection() {
        let pts = SyntheticCurveGenerator.parabolicCrest(
            totalLength: 320.0,
            crestCenter: 160.0,
            uphillSlope: 0.08,
            downhillSlope: -0.09,
            transitionHalfWidth: 12.0
        )
        var config = PaceNoteEngineConfig.enrichedRoute
        config.elevationQuality = .synthetic

        let pkg = pipeline.compileENU(name: "Parabolic Crest", enuPoints: pts, config: config)

        let crests = pkg.hazards.filter { $0.type == .crest || $0.type == .jump }
        XCTAssertFalse(crests.isEmpty, "Expected crest/jump detection on parabolic hilltop")
        if let crest = crests.first {
            XCTAssertEqual(crest.s, 160.0, accuracy: 8.0)
        }

        let drops = pkg.hazards.filter { $0.type == .steepDrop }
        XCTAssertFalse(drops.isEmpty, "Expected steepDrop ('plonge') into -9% downhill")

        // Critical regression check: pure parabolic crest must NOT trigger a false micro speed bump!
        let falseBumps = pkg.hazards.filter { $0.type == .speedBump }
        XCTAssertTrue(falseBumps.isEmpty, "Smooth parabolic crest must produce zero false speed bumps")
    }

    func testCompressionDipDetection() {
        let pts = SyntheticCurveGenerator.compressionDip(totalLength: 320.0, dipCenter: 160.0)
        var config = PaceNoteEngineConfig.enrichedRoute
        config.elevationQuality = .synthetic

        let pkg = pipeline.compileENU(name: "Dip", enuPoints: pts, config: config)
        let dips = pkg.hazards.filter { $0.type == .dip }
        XCTAssertFalse(dips.isEmpty, "Expected dip/compression hazard at valley bottom")
        if let dip = dips.first {
            XCTAssertEqual(dip.s, 160.0, accuracy: 8.0)
        }
    }

    func testMicroSpeedBumpDetectionOnSlopedRoadAndQualityGating() {
        let pts = SyntheticCurveGenerator.speedBumpOnSlope(
            bumpCenter: 100.0,
            bumpHeight: 0.12,
            bumpHalfWidth: 3.5,
            roadSlope: 0.05
        )

        // With high-res / synthetic elevation, speed bump MUST be detected cleanly despite +5% slope
        var highResCfg = PaceNoteEngineConfig.enrichedRoute
        highResCfg.elevationQuality = .synthetic
        let pkgHigh = pipeline.compileENU(name: "Speed Bump", enuPoints: pts, config: highResCfg)
        let bumpsHigh = pkgHigh.hazards.filter { $0.type == .speedBump }
        XCTAssertEqual(bumpsHigh.count, 1, "Expected exactly 1 speedBump hazard")
        if let bump = bumpsHigh.first {
            XCTAssertEqual(bump.s, 100.0, accuracy: 4.0)
            XCTAssertGreaterThanOrEqual(bump.severity, .medium)
        }

        // With coarse 30 m SRTM DEM, micro bump detection MUST stay disabled to avoid noise false positives
        var coarseCfg = PaceNoteEngineConfig.enrichedRoute
        coarseCfg.elevationQuality = .coarseDEM
        let pkgCoarse = pipeline.compileENU(name: "Speed Bump Coarse", enuPoints: pts, config: coarseCfg)
        XCTAssertTrue(pkgCoarse.hazards.filter { $0.type == .speedBump }.isEmpty)
    }
}
