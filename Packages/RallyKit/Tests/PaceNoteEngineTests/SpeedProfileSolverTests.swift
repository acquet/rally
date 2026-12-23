import CoreGeo
import PaceNoteEngine
import XCTest

final class SpeedProfileSolverTests: XCTestCase {
    private func makeBrakingApproachSamples(slope: Double, verticalCurvature: Double = 0.0) -> [RoadSample] {
        // 180 m straight leading into a sharp R = 12.5 m (kappa = 0.08) hairpin
        return (0...100).map { i in
            let s = Double(i) * 2.0
            let k = i >= 90 ? 0.08 : 0.0
            return RoadSample(
                s: s,
                latitude: 44.0,
                longitude: 7.0,
                east: 0.0,
                north: s,
                elevation: 100.0 + slope * s,
                slope: slope,
                verticalCurvature: verticalCurvature,
                curvature: k
            )
        }
    }

    func testDownhillRequiresLongerBrakingThanFlatWhichRequiresLongerThanUphill() {
        let uphill = makeBrakingApproachSamples(slope: 0.10)
        let flat = makeBrakingApproachSamples(slope: 0.00)
        let downhill = makeBrakingApproachSamples(slope: -0.10)

        let profUp = SpeedProfileSolver.solve(samples: uphill, vehicle: .rallyTarmac, grip: .dryAsphalt)
        let profFlat = SpeedProfileSolver.solve(samples: flat, vehicle: .rallyTarmac, grip: .dryAsphalt)
        let profDown = SpeedProfileSolver.solve(samples: downhill, vehicle: .rallyTarmac, grip: .dryAsphalt)

        let brakeUp = SpeedProfileSolver.analyzeCornerBraking(startIndex: 90, apexIndex: 95, endIndex: 100, speedProfile: profUp)
        let brakeFlat = SpeedProfileSolver.analyzeCornerBraking(startIndex: 90, apexIndex: 95, endIndex: 100, speedProfile: profFlat)
        let brakeDown = SpeedProfileSolver.analyzeCornerBraking(startIndex: 90, apexIndex: 95, endIndex: 100, speedProfile: profDown)

        // Physics invariant: downhill braking starts earlier (longer distance) than flat, and uphill is shortest!
        XCTAssertGreaterThan(brakeDown.brakingDistanceMeters, brakeFlat.brakingDistanceMeters)
        XCTAssertGreaterThan(brakeFlat.brakingDistanceMeters, brakeUp.brakingDistanceMeters)
        // Also at 40 m before the hairpin (index 70), downhill target speed must be strictly lower than uphill
        XCTAssertLessThan(profDown[70].vTargetMPS, profFlat[70].vTargetMPS)
        XCTAssertLessThan(profFlat[70].vTargetMPS, profUp[70].vTargetMPS)
    }

    func testCrestUnloadingReducesCornerTargetSpeed() {
        let flatCorner = (0...40).map { i in
            RoadSample(s: Double(i) * 2.0, latitude: 44, longitude: 7, east: 0, north: Double(i) * 2.0, elevation: 100, verticalCurvature: 0.0, curvature: 0.02)
        }
        let crestCorner = (0...40).map { i in
            RoadSample(s: Double(i) * 2.0, latitude: 44, longitude: 7, east: 0, north: Double(i) * 2.0, elevation: 100, verticalCurvature: -0.006, curvature: 0.02)
        }

        let vFlat = SpeedProfileSolver.solve(samples: flatCorner, vehicle: .sportRoadCar, grip: .dryAsphalt)[20].vTargetMPS
        let vCrest = SpeedProfileSolver.solve(samples: crestCorner, vehicle: .sportRoadCar, grip: .dryAsphalt)[20].vTargetMPS

        XCTAssertLessThan(vCrest, vFlat * 0.90, "Crest unloading must significantly reduce corner speed")
    }

    func testKammFrictionEllipseAndGripProfilesAreRespected() {
        let samples = makeBrakingApproachSamples(slope: 0.0)
        let dry = SpeedProfileSolver.solve(samples: samples, vehicle: .sportRoadCar, grip: .dryAsphalt)
        let wet = SpeedProfileSolver.solve(samples: samples, vehicle: .sportRoadCar, grip: .wetColdAsphalt)

        // Wet apex speed must be strictly slower than dry
        XCTAssertLessThan(wet[95].vTargetMPS, dry[95].vTargetMPS)

        // Verify Kamm ellipse across every sample on dry asphalt
        let maxAy = min(
            GripProfile.dryAsphalt.baseMuLateral * GripProfile.dryAsphalt.safetyMarginFactor,
            VehicleProfile.sportRoadCar.lateralComfortG ?? 2.0
        ) * SpeedProfileSolver.gravity
        let maxAx = min(
            VehicleProfile.sportRoadCar.maxBrakeDecelMPS2,
            GripProfile.dryAsphalt.baseMuLongitudinal * GripProfile.dryAsphalt.safetyMarginFactor * SpeedProfileSolver.gravity
        )

        for pt in dry {
            let normY = pt.ayExpectedMPS2 / maxAy
            let normX = max(0.0, -pt.axRecommendedMPS2) / (maxAx + 0.5) // allow minor aero drag contribution
            let ellipse = normX * normX + normY * normY
            XCTAssertLessThanOrEqual(ellipse, 1.10, "Kamm friction ellipse exceeded at s=\(pt.s): \(ellipse)")
        }
    }

    func testCrossSlopeBankingVsOffCamber() {
        // Left turn (curvature > 0): positive crossSlope = banked, negative = off-camber
        let banked = (0...30).map { i in
            RoadSample(s: Double(i) * 2.0, latitude: 44, longitude: 7, east: 0, north: Double(i) * 2.0, elevation: 100, crossSlope: 0.08, curvature: 0.022)
        }
        let flat = (0...30).map { i in
            RoadSample(s: Double(i) * 2.0, latitude: 44, longitude: 7, east: 0, north: Double(i) * 2.0, elevation: 100, crossSlope: 0.0, curvature: 0.022)
        }
        let offCamber = (0...30).map { i in
            RoadSample(s: Double(i) * 2.0, latitude: 44, longitude: 7, east: 0, north: Double(i) * 2.0, elevation: 100, crossSlope: -0.08, curvature: 0.022)
        }

        let vBank = SpeedProfileSolver.solve(samples: banked, vehicle: .rallyTarmac, grip: .dryAsphalt)[15].vTargetMPS
        let vFlat = SpeedProfileSolver.solve(samples: flat, vehicle: .rallyTarmac, grip: .dryAsphalt)[15].vTargetMPS
        let vOff = SpeedProfileSolver.solve(samples: offCamber, vehicle: .rallyTarmac, grip: .dryAsphalt)[15].vTargetMPS

        XCTAssertGreaterThan(vBank, vFlat)
        XCTAssertLessThan(vOff, vFlat)
    }
}
