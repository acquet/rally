import CoreGeo
import Foundation
import XCTest

final class ResamplerAndGPXTests: XCTestCase {
    func testUniformResamplingAndDeduplication() {
        let raw: [ENUTrackSample] = [
            ENUTrackSample(s: 0, east: 0, north: 0, up: 100),
            ENUTrackSample(s: 0, east: 0.02, north: 0.02, up: 100), // near-duplicate
            ENUTrackSample(s: 0, east: 0, north: 10, up: 101),
            ENUTrackSample(s: 0, east: 0, north: 50, up: 105),
            ENUTrackSample(s: 0, east: 0, north: 100, up: 110),
        ]

        let resampled = PolylineResampler.resampleENU(raw, stepMeters: 2.0)
        XCTAssertEqual(resampled.count, 51)
        XCTAssertEqual(resampled.first?.s ?? -1, 0.0, accuracy: 1e-6)
        XCTAssertEqual(resampled.last?.s ?? -1, 100.0, accuracy: 1e-6)

        for i in 1..<resampled.count {
            let ds = resampled[i].s - resampled[i - 1].s
            XCTAssertEqual(ds, 2.0, accuracy: 1e-6)
        }
        // Check linear elevation interpolation at midpoint (s = 50 m -> z = 105 m)
        XCTAssertEqual(resampled[25].up, 105.0, accuracy: 1e-6)
    }

    func testIsolatedFoldbackSpikeIsRejected() {
        let raw: [ENUTrackSample] = [
            ENUTrackSample(s: 0, east: 0, north: 0, up: 100),
            ENUTrackSample(s: 0, east: 0, north: 20, up: 100),
            ENUTrackSample(s: 0, east: 0, north: 18, up: 100), // 2 m backward glitch!
            ENUTrackSample(s: 0, east: 0, north: 40, up: 100),
        ]

        let resampled = PolylineResampler.resampleENU(raw, stepMeters: 2.0)
        XCTAssertEqual(resampled.last?.s ?? 0, 40.0, accuracy: 0.5)
    }

    func testGPXParserSupportsTrackAndRoutePoints() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1">
          <trk>
            <name>Test Route</name>
            <trkseg>
              <trkpt lat="43.9775" lon="7.3917"><ele>1607.5</ele></trkpt>
              <trkpt lat="43.9780" lon="7.3920"><ele>1610.0</ele></trkpt>
            </trkseg>
          </trk>
        </gpx>
        """
        let track = try GPXParser.parse(xml: xml)
        XCTAssertEqual(track.name, "Test Route")
        XCTAssertEqual(track.points.count, 2)
        XCTAssertEqual(track.points[0].coordinate.latitude, 43.9775, accuracy: 1e-6)
        XCTAssertEqual(track.points[0].coordinate.altitude ?? 0, 1607.5, accuracy: 1e-6)

        XCTAssertThrowsError(try GPXParser.parse(xml: "<gpx></gpx>")) { error in
            XCTAssertEqual(error as? GPXParserError, .noTrackPointsFound)
        }
    }

    func testEnrichedRoutePackageCodableRoundTripAndChecksum() throws {
        var pkg = EnrichedRoutePackage(
            name: "Col Test",
            origin: GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600),
            totalLengthMeters: 1200.0,
            vehicleProfileId: VehicleProfile.sportRoadCar.id,
            gripProfileId: GripProfile.dryAsphalt.id,
            samples: [
                RoadSample(s: 0, latitude: 43.9775, longitude: 7.3917, east: 0, north: 0, elevation: 1600),
            ],
            paceNotes: [
                PaceNote(
                    distanceStart: 100,
                    distanceApex: 130,
                    distanceEnd: 160,
                    direction: .right,
                    severity: .grade3,
                    notationValue: "3",
                    modifiers: [.tightens(to: .grade2), .long],
                    distanceToNext: 12,
                    connector: .into,
                    minRadius: 36,
                    effectiveRadius: 38,
                    totalAngleDegrees: 82,
                    arcLength: 60,
                    targetSpeedMPS: 17.5,
                    entrySpeedMPS: 28.0,
                    brakingLevel: .hardBrake,
                    brakingDistanceMeters: 55,
                    spokenText: "Droite 3, referme 2, long, gros frein, sur"
                ),
            ],
            hazards: [],
            speedProfile: [],
            sourceStatuses: [
                SourceStatus(layer: "osm", primarySource: .osm, activeSource: .osm, state: .ok, coverageRatio: 1.0),
            ]
        )
        pkg.checksum = pkg.computeChecksum()
        XCTAssertEqual(pkg.checksum.count, 64)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(pkg)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(EnrichedRoutePackage.self, from: data)

        XCTAssertEqual(decoded.schemaVersion, EnrichedRoutePackage.currentSchemaVersion)
        XCTAssertEqual(decoded.checksum, pkg.checksum)
        XCTAssertEqual(decoded.computeChecksum(), pkg.checksum)
        XCTAssertEqual(decoded.paceNotes.first?.spokenText, pkg.paceNotes.first?.spokenText)
    }
}
