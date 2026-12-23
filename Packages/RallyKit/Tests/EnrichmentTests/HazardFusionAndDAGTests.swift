import CoreGeo
import Enrichment
import Foundation
import PaceNoteEngine
import XCTest

// MARK: - Stub Providers for Full DAG Testing

private struct StubOSMProvider: OSMDataProvider, Sendable {
    var shouldFail: Bool = false

    func enrich(coordinates: [GeoCoordinate], distancesS: [Double]) async -> OSMEnrichmentResult {
        if shouldFail {
            return OSMEnrichmentResult(
                sampleAttributes: [SampleRoadAttributes](repeating: SampleRoadAttributes(), count: coordinates.count),
                hazards: [],
                status: SourceStatus(layer: "osm", primarySource: .osm, state: .unavailable, coverageRatio: 0.0)
            )
        }
        let attrs = [SampleRoadAttributes](repeating: SampleRoadAttributes(surface: .asphalt, widthMeters: 5.5), count: coordinates.count)
        let midIdx = coordinates.count / 2
        let bump = Hazard(
            type: .speedBump,
            severity: .medium,
            s: distancesS[midIdx],
            latitude: coordinates[midIdx].latitude,
            longitude: coordinates[midIdx].longitude,
            sources: [Provenance(source: .osm, confidence: 0.85)],
            confidence: 0.85
        )
        return OSMEnrichmentResult(
            sampleAttributes: attrs,
            hazards: [bump],
            status: SourceStatus(layer: "osm", primarySource: .osm, activeSource: .osm, state: .ok, coverageRatio: 1.0)
        )
    }
}

private struct StubFailingContextProvider: ContextDataProvider, Sendable {
    func enrich(samples: [RoadSample], forestShadedFlags: [Bool], plannedDriveDate: Date) async -> ContextEnrichmentResult {
        ContextEnrichmentResult(
            weather: nil,
            shadeFactors: [Double](repeating: 0.0, count: samples.count),
            hazards: [],
            statuses: [
                SourceStatus(layer: "weather", primarySource: .openMeteo, state: .unavailable, coverageRatio: 0.0, detail: "Timeout simulé"),
            ]
        )
    }
}

// MARK: - Fusion, DAG, Editor & Dry-Run Tests

final class HazardFusionAndDAGTests: XCTestCase {
    private func makeTestArcTrack() -> [RawTrackPoint] {
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)
        let proj = LocalENUProjection(origin: origin)
        var points: [RawTrackPoint] = []

        // 100 m lead-in + 90° left turn R=35m + 100 m lead-out
        var y = 0.0
        while y < 100.0 {
            let g = proj.toGeodetic(ENUCoordinate(east: 0.0, north: y, up: 0.0))
            points.append(RawTrackPoint(coordinate: GeoCoordinate(latitude: g.latitude, longitude: g.longitude, altitude: 1600.0)))
            y += 4.0
        }
        let r = 35.0
        for i in 0...15 {
            let theta = (Double(i) / 15.0) * (.pi / 2.0)
            let e = -r + r * cos(theta)
            let n = 100.0 + r * sin(theta)
            let g = proj.toGeodetic(ENUCoordinate(east: e, north: n, up: 0.0))
            points.append(RawTrackPoint(coordinate: GeoCoordinate(latitude: g.latitude, longitude: g.longitude, altitude: 1600.0)))
        }
        var x = -r - 4.0
        while x >= -r - 100.0 {
            let g = proj.toGeodetic(ENUCoordinate(east: x, north: 100.0 + r, up: 0.0))
            points.append(RawTrackPoint(coordinate: GeoCoordinate(latitude: g.latitude, longitude: g.longitude, altitude: 1600.0)))
            x -= 4.0
        }
        return points
    }

    func testHazardFusionDeduplicatesAndBoostsCorroboratedConfidence() {
        let osmBump = Hazard(
            type: .speedBump,
            severity: .medium,
            s: 120.0,
            latitude: 44.0,
            longitude: 7.0,
            sources: [Provenance(source: .osm, confidence: 0.80)],
            confidence: 0.80,
            verified: false
        )
        let recceBump = Hazard(
            type: .speedBump,
            severity: .high,
            s: 126.0, // within 12 m merge tolerance!
            latitude: 44.00005,
            longitude: 7.0,
            sources: [Provenance(source: .recceIMU, confidence: 0.88)],
            confidence: 0.88,
            verified: true
        )
        let farBump = Hazard(
            type: .speedBump,
            severity: .low,
            s: 210.0,
            latitude: 44.001,
            longitude: 7.0,
            sources: [Provenance(source: .osm, confidence: 0.75)],
            confidence: 0.75
        )

        let fused = HazardFusionEngine.fuse([osmBump, recceBump, farBump])
        XCTAssertEqual(fused.count, 2)

        let merged = fused[0]
        XCTAssertEqual(merged.severity, .high) // highest severity preserved
        XCTAssertTrue(merged.verified)
        XCTAssertEqual(merged.sources.count, 2)
        // Corroborated Noisy-OR confidence must exceed either single-source confidence!
        XCTAssertGreaterThan(merged.confidence, 0.92)
    }

    func testAsyncDAGOrchestratorCompilesWithFaultToleranceAndProgressEvents() async {
        let rawPoints = makeTestArcTrack()
        let midCoord = rawPoints[rawPoints.count / 2].coordinate

        // Recce bump at same location as OSM bump -> should fuse cleanly into 1 high-confidence hazard
        let recceBump = Hazard(
            type: .speedBump,
            severity: .high,
            s: 0.0,
            latitude: midCoord.latitude,
            longitude: midCoord.longitude,
            sources: [Provenance(source: .recceIMU, confidence: 0.90)],
            confidence: 0.90,
            verified: true
        )
        let customWp = CustomCallWaypoint(
            title: "Repère freinage",
            coordinate: rawPoints[15].coordinate,
            spokenText: "Frein au panneau bleu, attention gravier",
            priority: .critical
        )

        let orchestrator = EnrichmentDAGOrchestrator(
            osmProvider: StubOSMProvider(),
            elevationProvider: GPXFallbackElevationProvider(),
            contextProvider: StubFailingContextProvider(), // simulates weather API outage!
            visionProvider: NoOpVisionProvider(),
            recceProvider: StaticRecceHazardProvider(storedHazards: [recceBump])
        )

        final class ProgressCollector: @unchecked Sendable {
            private let lock = NSLock()
            var events: [EnrichmentProgressEvent] = []
            func append(_ e: EnrichmentProgressEvent) {
                lock.lock()
                events.append(e)
                lock.unlock()
            }
        }
        let collector = ProgressCollector()

        let output = await orchestrator.compileRoute(
            name: "Spéciale Enrichie Test",
            rawPoints: rawPoints,
            customWaypoints: [customWp],
            onProgress: { event in collector.append(event) }
        )

        // Pipeline succeeds despite weather timeout & NoOp vision!
        XCTAssertEqual(output.package.paceNotes.count, 1)
        XCTAssertEqual(output.package.customWaypoints.count, 1)
        XCTAssertNotNil(output.package.customWaypoints.first?.snappedRouteDistanceS)
        XCTAssertEqual(output.package.checksum, output.package.computeChecksum())

        // OSM + Recce speedBump should have fused into 1 corroborated hazard
        let speedBumps = output.package.hazards.filter { $0.type == .speedBump }
        XCTAssertEqual(speedBumps.count, 1)
        XCTAssertGreaterThan(speedBumps.first?.confidence ?? 0.0, 0.92)

        // Completeness report tracks every source transparently
        XCTAssertTrue(output.report.summaryLineFR.contains("OSM : OK"))
        XCTAssertTrue(output.report.summaryLineFR.contains("WEATHER : Indispo"))
        XCTAssertEqual(collector.events.first?.stage, .geometryPrep)
        XCTAssertEqual(collector.events.last?.stage, .packaging)
        XCTAssertEqual(collector.events.last?.overallProgress ?? 0.0, 1.0, accuracy: 1e-6)
    }

    func testPreFlightEditorLocksManualEditsAcrossRecompilation() async {
        let rawPoints = makeTestArcTrack()
        let orchestrator = EnrichmentDAGOrchestrator(
            osmProvider: StubOSMProvider(),
            elevationProvider: GPXFallbackElevationProvider(),
            contextProvider: StubFailingContextProvider()
        )

        let initial = await orchestrator.compileRoute(name: "Stage v1", rawPoints: rawPoints).package
        guard let originalNote = initial.paceNotes.first else {
            return XCTFail("Expected at least 1 corner")
        }

        // User edits note manually (adds "ne pas couper", tightens grade to 1, custom text)
        var edited = RoutePackageEditor.editPaceNote(
            id: originalNote.id,
            in: initial,
            patch: PaceNoteEditPatch(
                severity: .grade1,
                addModifiers: [.dontCut],
                customSpokenText: "Gauche 1 très piège, ne pas couper"
            )
        )
        // User also drops a custom waypoint on the map
        edited = RoutePackageEditor.addCustomWaypoint(
            CustomCallWaypoint(
                coordinate: rawPoints[10].coordinate,
                spokenText: "Attention sortie de ferme à droite"
            ),
            to: edited,
            autoSnapToRoute: true,
            inferRouteHeadingIfAnyDirection: true
        )

        XCTAssertTrue(edited.paceNotes[0].isManuallyEdited)
        XCTAssertEqual(edited.paceNotes[0].spokenText, "Gauche 1 très piège, ne pas couper")
        XCTAssertNotEqual(edited.checksum, initial.checksum)

        // Recompile route passing `previousPackage: edited` -> manual edits & custom waypoints MUST survive!
        let recompiled = await orchestrator.compileRoute(
            name: "Stage v2",
            rawPoints: rawPoints,
            previousPackage: edited
        )

        XCTAssertEqual(recompiled.report.preservedManualEditsCount, 1)
        XCTAssertTrue(recompiled.package.paceNotes[0].isManuallyEdited)
        XCTAssertEqual(recompiled.package.paceNotes[0].severity, .grade1)
        XCTAssertEqual(recompiled.package.paceNotes[0].spokenText, "Gauche 1 très piège, ne pas couper")
        XCTAssertEqual(recompiled.package.customWaypoints.count, 1)
    }

    func testDryRunSimulatorInterleavesPaceNotesAndCustomWaypoints() async {
        let rawPoints = makeTestArcTrack()
        let orchestrator = EnrichmentDAGOrchestrator(
            osmProvider: StubOSMProvider(),
            elevationProvider: GPXFallbackElevationProvider(),
            contextProvider: StubFailingContextProvider()
        )
        let customWp = CustomCallWaypoint(
            coordinate: rawPoints[8].coordinate,
            spokenText: "Mon repère de freinage personnel",
            priority: .critical,
            triggerMode: .fixedDistanceAhead(meters: 35.0)
        )

        let output = await orchestrator.compileRoute(
            name: "Dry Run Stage",
            rawPoints: rawPoints,
            customWaypoints: [customWp]
        )

        let timeline = RouteDryRunSimulator.buildTimeline(for: output.package, config: .default)
        XCTAssertGreaterThan(timeline.estimatedDriveDurationSeconds, 5.0)
        XCTAssertTrue(timeline.events.contains(where: { $0.kind == .paceNote }))
        XCTAssertTrue(timeline.events.contains(where: { $0.kind == .customWaypointCall && $0.spokenText == "Mon repère de freinage personnel" }))

        // Events must be sorted chronologically
        for i in 1..<timeline.events.count {
            XCTAssertLessThanOrEqual(timeline.events[i - 1].triggerTimeSeconds, timeline.events[i].triggerTimeSeconds)
        }

        // Verify live async playback stream runs fast at 16x and yields frames covering the route
        var fastCfg = DryRunConfig.default
        fastCfg.playbackSpeedMultiplier = 16.0
        var frameCount = 0
        for await _ in RouteDryRunSimulator.playbackStream(
            package: output.package,
            timeline: timeline,
            config: fastCfg,
            frameIntervalSimSeconds: 2.0
        ) {
            frameCount += 1
        }
        XCTAssertGreaterThanOrEqual(frameCount, 3)
    }
}
