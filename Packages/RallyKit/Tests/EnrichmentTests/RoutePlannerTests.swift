import CoreGeo
import Enrichment
import Foundation
import XCTest

final class RoutePlannerTests: XCTestCase {
    func testPolyline6CodecDecodesExactCoordinates() {
        // Known Valhalla precision-6 polyline for [(43.977500, 7.391700), (43.978500, 7.392700)]
        // Encode helper inside test to verify round-trip fidelity
        func encode(_ coords: [(Double, Double)], precision: Int = 6) -> String {
            let factor = pow(10.0, Double(precision))
            var prevLat = 0, prevLon = 0
            var out = ""
            func encVal(_ v: Int) {
                var val = v < 0 ? ~(v << 1) : (v << 1)
                while val >= 0x20 {
                    out.append(Character(UnicodeScalar((0x20 | (val & 0x1F)) + 63)!))
                    val >>= 5
                }
                out.append(Character(UnicodeScalar(val + 63)!))
            }
            for (lat, lon) in coords {
                let ilat = Int((lat * factor).rounded())
                let ilon = Int((lon * factor).rounded())
                encVal(ilat - prevLat)
                encVal(ilon - prevLon)
                prevLat = ilat
                prevLon = ilon
            }
            return out
        }

        let input = [(43.977500, 7.391700), (43.978500, 7.392700), (43.980123, 7.395432)]
        let decoded = PolylineCodec.decode(encode(input, precision: 6), precision: 6)
        XCTAssertEqual(decoded.count, 3)
        XCTAssertEqual(decoded[2].latitude, 43.980123, accuracy: 1e-6)
        XCTAssertEqual(decoded[2].longitude, 7.395432, accuracy: 1e-6)
    }

    func testPetitesRoutesPicksWindingBackroadWithinDetourCapAndRejectsExcessiveDetour() {
        let service = RoutePlannerService()
        let direct = PlannedRouteCandidate(
            label: "Autoroute directe",
            sourceRouter: "Valhalla",
            points: [],
            navigationSteps: [],
            distanceMeters: 20_000,
            durationSeconds: 1000, // 16.6 min
            sinuosityDegPerKm: 18.0,
            isSmallRoadsChoice: false
        )
        let reasonableBackroad = PlannedRouteCandidate(
            label: "Petites routes (col)",
            sourceRouter: "Valhalla",
            points: [],
            navigationSteps: [],
            distanceMeters: 23_000,
            durationSeconds: 1220, // +22% <= +30% reasonable cap!
            sinuosityDegPerKm: 165.0,
            isSmallRoadsChoice: true
        )
        let excessiveDetour = PlannedRouteCandidate(
            label: "Détour énorme",
            sourceRouter: "Valhalla",
            points: [],
            navigationSteps: [],
            distanceMeters: 42_000,
            durationSeconds: 2100, // +110% > +30% cap -> MUST NOT win!
            sinuosityDegPerKm: 280.0,
            isSmallRoadsChoice: true
        )

        // With Petites Routes ON -> reasonableBackroad wins #1, excessiveDetour ranked last!
        let rankedSmall = service.rankCandidates(
            [direct, reasonableBackroad, excessiveDetour],
            options: .petitesRoutes
        )
        XCTAssertEqual(rankedSmall.first?.label, "Petites routes (col)")
        XCTAssertEqual(rankedSmall.last?.label, "Détour énorme")

        // With Standard mode -> fastest direct route wins #1!
        let rankedFast = service.rankCandidates(
            [direct, reasonableBackroad, excessiveDetour],
            options: .standard
        )
        XCTAssertEqual(rankedFast.first?.label, "Autoroute directe")
    }
}
