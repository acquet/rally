import CoreGeo
import Enrichment
import Foundation
import PaceNoteEngine
import XCTest

// MARK: - Thread-Safe Mock HTTP Client

final class MockHTTPClient: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: @Sendable (HTTPRequest) throws -> HTTPResponse
    private var recordedRequests: [HTTPRequest] = []

    init(handler: @escaping @Sendable (HTTPRequest) throws -> HTTPResponse) {
        self.handler = handler
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests.count
    }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        lock.lock()
        recordedRequests.append(request)
        let fn = handler
        lock.unlock()
        return try fn(request)
    }
}

struct MockVisionAnalyzer: StreetImageryAnalyzer, Sendable {
    var detections: [VisionDetection]

    func detectHazards(in frame: StreetLevelFrame) async throws -> [VisionDetection] {
        detections
    }
}

// MARK: - Provider, Visibility & Context Tests

final class ProvidersAndLineOfSightTests: XCTestCase {
    private func makeStraightTrack(lengthMeters: Double = 200.0, step: Double = 10.0) -> (coords: [GeoCoordinate], s: [Double]) {
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let proj = LocalENUProjection(origin: origin)
        var coords: [GeoCoordinate] = []
        var distances: [Double] = []
        var s = 0.0
        while s <= lengthMeters + 1e-6 {
            let g = proj.toGeodetic(ENUCoordinate(east: 0.0, north: s, up: 0.0))
            coords.append(GeoCoordinate(latitude: g.latitude, longitude: g.longitude, altitude: 1600.0))
            distances.append(s)
            s += step
        }
        return (coords, distances)
    }

    func testOverpassOSMProviderParsesAttributesHazardsAndCachesResponse() async {
        let (coords, distances) = makeStraightTrack(lengthMeters: 200.0, step: 20.0)
        let midCoord = coords[5]
        let startCoord = coords[0]
        let endCoord = coords[coords.count - 1]

        let json = """
        {
          "elements": [
            {
              "type": "way",
              "tags": { "highway": "secondary", "surface": "asphalt", "width": "6.2 m", "bridge": "yes" },
              "geometry": [
                { "lat": \(startCoord.latitude), "lon": \(startCoord.longitude) },
                { "lat": \(midCoord.latitude), "lon": \(midCoord.longitude) }
              ]
            },
            {
              "type": "way",
              "tags": { "highway": "unclassified", "surface": "gravel", "width": "3.8 m" },
              "geometry": [
                { "lat": \(midCoord.latitude), "lon": \(midCoord.longitude) },
                { "lat": \(endCoord.latitude), "lon": \(endCoord.longitude) }
              ]
            },
            {
              "type": "node",
              "lat": \(midCoord.latitude),
              "lon": \(midCoord.longitude),
              "tags": { "traffic_calming": "hump" }
            },
            {
              "type": "way",
              "tags": { "landuse": "forest" },
              "geometry": [
                { "lat": \(midCoord.latitude), "lon": \(midCoord.longitude) }
              ]
            }
          ]
        }
        """

        let mockHTTP = MockHTTPClient { _ in
            HTTPResponse(statusCode: 200, body: Data(json.utf8))
        }
        let cache = InMemoryEnrichmentCache()
        let provider = OverpassOSMProvider(httpClient: mockHTTP, cache: cache)

        let res1 = await provider.enrich(coordinates: coords, distancesS: distances)
        XCTAssertEqual(res1.status.state, .ok)
        XCTAssertEqual(res1.sampleAttributes.first?.surface, .asphalt)
        XCTAssertEqual(res1.sampleAttributes.last?.surface, .gravel)
        XCTAssertTrue(res1.hazards.contains(where: { $0.type == .speedBump }))
        XCTAssertTrue(res1.hazards.contains(where: { $0.type == .bridge }))
        XCTAssertTrue(res1.hazards.contains(where: { $0.type == .gravel }))
        XCTAssertTrue(res1.hazards.contains(where: { $0.type == .narrow }))
        XCTAssertTrue(res1.sampleAttributes[5].isForestShaded)
        XCTAssertEqual(mockHTTP.requestCount, 1)

        // Second call must hit cache without making any network call
        let res2 = await provider.enrich(coordinates: coords, distancesS: distances)
        XCTAssertEqual(res2.hazards.count, res1.hazards.count)
        XCTAssertEqual(mockHTTP.requestCount, 1)
    }

    func testCascadingElevationFallsBackCleanlyOnPartialIGNCoverage() async {
        let (coords, _) = makeStraightTrack(lengthMeters: 90.0, step: 10.0) // 10 points

        // IGN returns valid heights for first 6 points and -99999 (out-of-territory) for last 4 points
        let ignMock = MockHTTPClient { _ in
            let body = #"{"elevations":[1600,1602,1604,1606,1608,1610,-99999,-99999,-99999,-99999]}"#
            return HTTPResponse(statusCode: 200, body: Data(body.utf8))
        }
        // Copernicus fills the remaining 4 points cleanly
        let copernicusMock = MockHTTPClient { _ in
            let body = #"{"elevation":[1612,1614,1616,1618]}"#
            return HTTPResponse(statusCode: 200, body: Data(body.utf8))
        }

        let cascade = CascadingElevationProvider(providers: [
            IGNGeoplateformeElevationProvider(httpClient: ignMock),
            CopernicusOpenElevationProvider(httpClient: copernicusMock),
            GPXFallbackElevationProvider(),
        ])

        let res = await cascade.fetchElevations(for: coords)
        XCTAssertEqual(res.status.state, .partial)
        XCTAssertEqual(res.status.coverageRatio, 1.0, accuracy: 1e-6)
        XCTAssertEqual(res.groundElevations.compactMap { $0 }.count, 10)
        XCTAssertEqual(res.groundElevations[0] ?? 0, 1600.0, accuracy: 1e-6)
        XCTAssertEqual(res.groundElevations[9] ?? 0, 1618.0, accuracy: 1e-6)
        XCTAssertTrue(res.status.detail?.contains("fallback") == true)
    }

    func testLineOfSightDetectsBlindCrestBeforeCorner() {
        // 200 m straight parabolic crest (z'' = -0.008 m^-1) with a sharp corner right after the hilltop
        let samples: [RoadSample] = (0...100).map { i in
            let s = Double(i) * 2.0
            let z = 100.0 - 0.004 * pow(s - 100.0, 2.0)
            return RoadSample(s: s, latitude: 44.0, longitude: 7.0, east: 0.0, north: s, elevation: z)
        }
        let speedProfile = samples.map {
            SpeedProfilePoint(s: $0.s, vLatLimitMPS: 25.0, vTargetMPS: 25.0, axRecommendedMPS2: 0.0, ayExpectedMPS2: 0.0)
        }
        let cornerBehindCrest = PaceNote(
            distanceStart: 108.0,
            distanceApex: 130.0,
            distanceEnd: 155.0,
            direction: .right,
            severity: .grade2,
            notationValue: "2",
            minRadius: 25.0,
            effectiveRadius: 26.0,
            totalAngleDegrees: 85.0,
            arcLength: 47.0,
            targetSpeedMPS: 15.0,
            entrySpeedMPS: 25.0
        )

        let los = LineOfSightAnalyzer.analyze(
            samples: samples,
            paceNotes: [cornerBehindCrest],
            speedProfile: speedProfile
        )

        // Analytical sight distance over z'' = -0.008 is ~29 m (< 45 m approach!)
        let sightAtApproach = los.samples[32].sightDistanceMeters ?? 999.0
        XCTAssertLessThan(sightAtApproach, 35.0)
        XCTAssertTrue(los.paceNotes[0].blindFlags.contains(.blindCrest))
        XCTAssertTrue(los.paceNotes[0].blindFlags.contains(.blindEntry))
        XCTAssertFalse(los.blindHazards.isEmpty)
    }

    func testSolarGeometryAndWeatherContextDetectGlareAndIceRisk() async {
        // 1. Solar Noon Summer Solstice at Col de Turini (2026-06-21 11:30 UTC)
        let iso = ISO8601DateFormatter()
        let summerNoon = iso.date(from: "2026-06-21T11:30:00Z")!
        let posNoon = SolarGeometry.solarPosition(latitude: 43.9775, longitude: 7.3917, date: summerNoon)
        XCTAssertEqual(posNoon.azimuthDegrees, 180.0, accuracy: 4.0)
        XCTAssertEqual(posNoon.elevationDegrees, 69.5, accuracy: 1.5)

        // 2. Low Sunset West (2026-10-15 16:15 UTC -> az ~ 253°, elev ~ 5°)
        let sunset = iso.date(from: "2026-10-15T16:15:00Z")!
        let coldWeatherJSON = """
        {
          "current": { "temperature_2m": 0.5, "rain": 0.0, "precipitation": 0.0, "wind_speed_10m": 12.0 },
          "hourly": { "precipitation": [0.5, 0.8, 0.4, 0.0, 0.0, 0.0] }
        }
        """
        let mockHTTP = MockHTTPClient { _ in HTTPResponse(statusCode: 200, body: Data(coldWeatherJSON.utf8)) }
        let provider = OpenMeteoContextProvider(httpClient: mockHTTP)

        // Build route heading West-Southwest (255°) with half open sun, half forest shade
        let samples: [RoadSample] = (0..<20).map { i in
            RoadSample(
                s: Double(i) * 20.0,
                latitude: 43.9775,
                longitude: 7.3917,
                east: 0,
                north: Double(i) * 20.0,
                elevation: 1600.0,
                headingDegrees: 255.0
            )
        }
        let forestFlags = (0..<20).map { $0 >= 10 }

        let ctx = await provider.enrich(samples: samples, forestShadedFlags: forestFlags, plannedDriveDate: sunset)
        XCTAssertTrue(ctx.hazards.contains(where: { $0.type == .sunGlare }), "Expected sunGlare heading into low sunset")
        XCTAssertTrue(ctx.hazards.contains(where: { $0.type == .iceRisk }), "Expected iceRisk at 0.5°C with recent rain in forest shade")
    }

    func testVisionFreshnessPolicyDiscountsAndRejectsStalePhotos() async {
        let ref = Date(timeIntervalSince1970: 2_000_000_000)
        let policy = VisionFreshnessPolicy.default

        let freshWeight = policy.weight(forCapturedAt: ref.addingTimeInterval(-90 * 86_400), referenceDate: ref)
        let midWeight = policy.weight(forCapturedAt: ref.addingTimeInterval(-900 * 86_400), referenceDate: ref)
        let staleWeight = policy.weight(forCapturedAt: ref.addingTimeInterval(-1800 * 86_400), referenceDate: ref)

        XCTAssertEqual(freshWeight, 1.0, accuracy: 1e-6)
        XCTAssertGreaterThan(midWeight, 0.25)
        XCTAssertLessThan(midWeight, 1.0)
        XCTAssertEqual(staleWeight, 0.0, accuracy: 1e-6)

        // Test PanoramaxVisionProvider with 1 fresh frame and 1 stale 5-year frame
        let (coords, distances) = makeStraightTrack(lengthMeters: 60.0, step: 20.0)
        let iso = ISO8601DateFormatter()
        let freshISO = iso.string(from: ref.addingTimeInterval(-60 * 86_400))
        let staleISO = iso.string(from: ref.addingTimeInterval(-1900 * 86_400))

        let stacJSON = """
        {
          "features": [
            {
              "id": "fresh-1",
              "geometry": { "coordinates": [\(coords[1].longitude), \(coords[1].latitude)] },
              "properties": { "datetime": "\(freshISO)" },
              "assets": { "sd": { "href": "https://example.org/fresh.jpg" } }
            },
            {
              "id": "stale-1",
              "geometry": { "coordinates": [\(coords[2].longitude), \(coords[2].latitude)] },
              "properties": { "datetime": "\(staleISO)" },
              "assets": { "sd": { "href": "https://example.org/stale.jpg" } }
            }
          ]
        }
        """
        let mockHTTP = MockHTTPClient { _ in HTTPResponse(statusCode: 200, body: Data(stacJSON.utf8)) }
        let analyzer = MockVisionAnalyzer(detections: [
            VisionDetection(hazardType: .dontCut, severity: .high, rawConfidence: 0.85, note: "Rocher corde"),
        ])
        let vision = PanoramaxVisionProvider(httpClient: mockHTTP, analyzer: analyzer)

        let res = await vision.analyze(coordinates: coords, distancesS: distances, referenceDate: ref)
        XCTAssertEqual(res.framesAnalyzed, 1)
        XCTAssertEqual(res.staleFramesRejected, 1)
        XCTAssertEqual(res.hazards.count, 1)
        XCTAssertEqual(res.hazards.first?.type, .dontCut)
    }
}
