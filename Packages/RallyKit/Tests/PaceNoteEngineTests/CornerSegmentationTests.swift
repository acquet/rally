import CoreGeo
import PaceNoteEngine
import XCTest

final class CornerSegmentationTests: XCTestCase {
    private let pipeline = PaceNotePipeline()

    func testPureCircularArcGradesSixThroughOneAndDirections() {
        let cases: [(radius: Double, angle: Double, left: Bool, expected: CornerSeverity)] = [
            (165.0, 40.0, true, .grade6),
            (115.0, 50.0, false, .grade5),
            (70.0, 65.0, true, .grade4),
            (45.0, 75.0, false, .grade3),
            (28.0, 85.0, true, .grade2),
            (16.0, 90.0, false, .grade1),
        ]

        var config = PaceNoteEngineConfig.enrichedRoute
        config.segmentation.laneMarginMeters = 0.0 // pure centerline radius test

        for c in cases {
            let pts = SyntheticCurveGenerator.pureArc(radius: c.radius, angleDegrees: c.angle, left: c.left)
            let pkg = pipeline.compileENU(name: "Arc R=\(c.radius)", enuPoints: pts, config: config)

            XCTAssertEqual(pkg.paceNotes.count, 1, "Expected 1 corner for R=\(c.radius)")
            guard let note = pkg.paceNotes.first else { continue }
            XCTAssertEqual(note.severity, c.expected, "Wrong grade for R=\(c.radius) (effR=\(note.effectiveRadius))")
            XCTAssertEqual(note.direction, c.left ? .left : .right)
            XCTAssertFalse(note.modifiers.contains(where: {
                if case .tightens = $0 { return true }
                if case .opens = $0 { return true }
                return false
            }), "Pure circular arc R=\(c.radius) must not spuriously trigger tightens/opens")
        }
    }

    func test180DegreeHairpinDetectionAndFrenchPhrase() {
        let pts = SyntheticCurveGenerator.pureArc(radius: 10.0, angleDegrees: 180.0, left: false)
        let pkg = pipeline.compileENU(name: "Hairpin", enuPoints: pts, config: .enrichedRoute)

        XCTAssertEqual(pkg.paceNotes.count, 1)
        guard let note = pkg.paceNotes.first else { return XCTFail("Missing hairpin note") }
        XCTAssertEqual(note.severity, .hairpin)
        XCTAssertEqual(note.direction, .right)
        XCTAssertGreaterThan(note.totalAngleDegrees, 155.0)
        XCTAssertLessThan(note.minRadius, 14.0)
        XCTAssertTrue(note.spokenText.hasPrefix("Épingle droite"))
        XCTAssertEqual(note.brakingLevel, .hardBrake)
    }

    func testClothoidTighteningCornerAndLateApex() {
        let pts = SyntheticCurveGenerator.clothoidTightening(startRadius: 85.0, endRadius: 22.0, left: false)
        let pkg = pipeline.compileENU(name: "Clothoid Tightening", enuPoints: pts, config: .enrichedRoute)

        XCTAssertEqual(pkg.paceNotes.count, 1)
        guard let note = pkg.paceNotes.first else { return XCTFail("Missing tightening note") }
        XCTAssertEqual(note.direction, .right)
        XCTAssertTrue(note.modifiers.contains(where: {
            if case .tightens(let target) = $0 {
                return target != nil && target! <= .grade2
            }
            return false
        }), "Expected tightens(to: <= grade2), got \(note.modifiers)")
        XCTAssertTrue(note.modifiers.contains(.lateApex), "Expected lateApex on tightening clothoid")
        XCTAssertTrue(note.spokenText.contains("referme"), "French text should say 'referme': \(note.spokenText)")
    }

    func testClothoidOpeningCorner() {
        let pts = SyntheticCurveGenerator.clothoidOpening(startRadius: 22.0, endRadius: 85.0, left: true)
        let pkg = pipeline.compileENU(name: "Clothoid Opening", enuPoints: pts, config: .enrichedRoute)

        XCTAssertEqual(pkg.paceNotes.count, 1)
        guard let note = pkg.paceNotes.first else { return XCTFail("Missing opening note") }
        XCTAssertEqual(note.direction, .left)
        XCTAssertTrue(note.modifiers.contains(where: {
            if case .opens = $0 { return true }
            return false
        }), "Expected opens modifier, got \(note.modifiers)")
        XCTAssertTrue(note.spokenText.contains("ouvre"))
    }

    func testDoubleApexDetectionWithoutSpuriousLateApex() {
        let pts = SyntheticCurveGenerator.doubleApex(left: true)
        let pkg = pipeline.compileENU(name: "Double Apex", enuPoints: pts, config: .enrichedRoute)

        XCTAssertEqual(pkg.paceNotes.count, 1)
        guard let note = pkg.paceNotes.first else { return XCTFail("Missing double apex note") }
        XCTAssertTrue(note.modifiers.contains(.doubleApex), "Expected .doubleApex, got \(note.modifiers)")
        XCTAssertFalse(note.modifiers.contains(.lateApex), "Symmetric double apex should not also tag lateApex")
        XCTAssertTrue(note.spokenText.contains("double"))
    }

    func testTightSBendChicaneAndIntoConnector() {
        let pts = SyntheticCurveGenerator.tightSBend(radius: 35.0, gap: 8.0)
        let pkg = pipeline.compileENU(name: "S-Bend", enuPoints: pts, config: .enrichedRoute)

        XCTAssertEqual(pkg.paceNotes.count, 2, "Expected 2 corners in S-bend")
        guard pkg.paceNotes.count == 2 else { return }

        let first = pkg.paceNotes[0]
        let second = pkg.paceNotes[1]
        XCTAssertEqual(first.direction, .left)
        XCTAssertEqual(second.direction, .right)
        XCTAssertEqual(first.connector, .into, "Tight S-bend gap should produce .into ('sur') connector")
        XCTAssertTrue(first.modifiers.contains(.chicane), "Expected .chicane modifier on rapid S-bend")
        XCTAssertTrue(first.spokenText.contains("sur"))
    }

    func testGentleKinkIsDowngradedByLaneMarginAndSuppressible() {
        // R = 45 m but only 14 deg deflection -> easily straight-lined inside a lane
        let pts = SyntheticCurveGenerator.pureArc(radius: 45.0, angleDegrees: 14.0, left: true)

        let defaultPkg = pipeline.compileENU(name: "Kink", enuPoints: pts, config: .enrichedRoute)
        XCTAssertEqual(defaultPkg.paceNotes.first?.severity, .grade6, "14° kink should be rated grade 6, not grade 3")

        var suppressCfg = PaceNoteEngineConfig.enrichedRoute
        suppressCfg.segmentation.suppressGentleKinks = true
        let filteredPkg = pipeline.compileENU(name: "Kink Suppressed", enuPoints: pts, config: suppressCfg)
        XCTAssertTrue(filteredPkg.paceNotes.isEmpty, "Gentle kink should be suppressed when suppressGentleKinks=true")
    }

    func testAlternativeNotationSystemsAndEnglishI18n() {
        let pts = SyntheticCurveGenerator.pureArc(radius: 45.0, angleDegrees: 80.0, left: true)

        var invertedCfg = PaceNoteEngineConfig.enrichedRoute
        invertedCfg.notationSystem = .oneToSixInverted
        let invPkg = pipeline.compileENU(name: "Inv", enuPoints: pts, config: invertedCfg)
        XCTAssertEqual(invPkg.paceNotes.first?.notationValue, "4") // grade 3 inverted = 7 - 3 = 4

        var gearCfg = PaceNoteEngineConfig.enrichedRoute
        gearCfg.notationSystem = .suggestedGear
        let gearPkg = pipeline.compileENU(name: "Gear", enuPoints: pts, config: gearCfg)
        XCTAssertTrue(gearPkg.paceNotes.first?.notationValue.hasSuffix("e") == true
            || gearPkg.paceNotes.first?.notationValue == "1re")

        var enCfg = PaceNoteEngineConfig.enrichedRoute
        enCfg.languageCode = "en"
        let enPkg = pipeline.compileENU(name: "EN", enuPoints: pts, config: enCfg)
        XCTAssertTrue(enPkg.paceNotes.first?.spokenText.hasPrefix("Left 3") == true)
    }

    func testCompiledRoadSamplesStayAlignedOnTightBend() {
        // Sharp L-shaped 90° bend where strong Whittaker smoothing would normally cut the corner by > 5 m.
        var pts: [ENUTrackSample] = []
        for i in 0...40 {
            pts.append(ENUTrackSample(s: Double(i) * 2.0, east: 0.0, north: Double(i) * 2.0, up: 100.0))
        }
        for i in 1...40 {
            pts.append(ENUTrackSample(s: 80.0 + Double(i) * 2.0, east: Double(i) * 2.0, north: 80.0, up: 100.0))
        }
        let pkg = pipeline.compileENU(name: "Tight Bend", enuPoints: pts, config: .enrichedRoute)
        XCTAssertFalse(pkg.samples.isEmpty)

        var maxDist = 0.0
        for sample in pkg.samples {
            var best = Double.greatestFiniteMagnitude
            for seg in 0..<(pts.count - 1) {
                let a = pts[seg]
                let b = pts[seg + 1]
                let vx = b.east - a.east
                let vy = b.north - a.north
                let lenSq = vx * vx + vy * vy
                let t = lenSq > 1e-12 ? max(0.0, min(1.0, ((sample.east - a.east) * vx + (sample.north - a.north) * vy) / lenSq)) : 0.0
                let d = hypot(sample.east - (a.east + t * vx), sample.north - (a.north + t * vy))
                best = min(best, d)
            }
            maxDist = max(maxDist, best)
        }
        XCTAssertLessThanOrEqual(maxDist, 1.5, "Compiled RoadSamples must stay snapped within 1.5 m of the real road centerline")
    }
}
