import CoreGeo
import Foundation
import XCTest

final class GeoProjectionTests: XCTestCase {
    func testWGS84ToENURoundTripAccuracy() {
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1607.0) // Col de Turini
        let projection = LocalENUProjection(origin: origin)

        let target = GeoCoordinate(latitude: 44.0775, longitude: 7.4917, altitude: 1200.0)
        let enu = projection.toENU(target)
        let roundTripped = projection.toGeodetic(enu)

        XCTAssertEqual(roundTripped.latitude, target.latitude, accuracy: 1e-9)
        XCTAssertEqual(roundTripped.longitude, target.longitude, accuracy: 1e-9)
        XCTAssertEqual(roundTripped.altitude ?? .nan, target.altitude ?? 0, accuracy: 1e-4)
    }

    func testENUCardinalDirectionsAndDistanceMatchHaversine() {
        let origin = GeoCoordinate(latitude: 45.0, longitude: 6.0, altitude: 500.0)
        let projection = LocalENUProjection(origin: origin)

        // ~1 km North and ~1 km East
        let northPt = GeoCoordinate(latitude: 45.009, longitude: 6.0, altitude: 500.0)
        let eastPt = GeoCoordinate(latitude: 45.0, longitude: 6.0127, altitude: 500.0)

        let enuN = projection.toENU(northPt)
        let enuE = projection.toENU(eastPt)

        XCTAssertGreaterThan(enuN.north, 990.0)
        XCTAssertEqual(enuN.east, 0.0, accuracy: 1e-3)

        XCTAssertGreaterThan(enuE.east, 990.0)
        XCTAssertEqual(enuE.north, 0.0, accuracy: 0.2)

        let haversineN = GeoMath.haversineDistance(from: origin, to: northPt)
        let enuDistN = hypot(enuN.east, enuN.north)
        XCTAssertEqual(enuDistN, haversineN, accuracy: 3.0) // ellipsoid vs sphere difference over 1 km
    }

    func testCompassHeadingAndAngleUnwrapping() {
        XCTAssertEqual(GeoMath.compassHeadingDegrees(eastDelta: 0, northDelta: 10), 0.0, accuracy: 1e-9)
        XCTAssertEqual(GeoMath.compassHeadingDegrees(eastDelta: 10, northDelta: 0), 90.0, accuracy: 1e-9)
        XCTAssertEqual(GeoMath.compassHeadingDegrees(eastDelta: 0, northDelta: -10), 180.0, accuracy: 1e-9)
        XCTAssertEqual(GeoMath.compassHeadingDegrees(eastDelta: -10, northDelta: 0), 270.0, accuracy: 1e-9)

        // Crossing +pi -> -pi boundary continuously
        let wrapped: [Double] = [2.9, 3.1, -3.0, -2.8]
        let unwrapped = GeoMath.unwrapAngles(wrapped)
        for i in 1..<unwrapped.count {
            XCTAssertGreaterThan(unwrapped[i], unwrapped[i - 1])
            XCTAssertLessThan(unwrapped[i] - unwrapped[i - 1], 0.5)
        }
    }

    func testPureSHA256MatchesStandardTestVectors() {
        XCTAssertEqual(
            PureSHA256.hexDigest(of: Data()),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
        XCTAssertEqual(
            PureSHA256.hexDigest(of: Data("abc".utf8)),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }
}
