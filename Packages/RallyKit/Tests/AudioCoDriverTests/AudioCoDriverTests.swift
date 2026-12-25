import AudioCoDriver
import CoreGeo
import Foundation
import PaceNoteEngine
import XCTest

actor RecordingSpeechOutput: CoDriverSpeechOutput {
    private(set) var spoken: [(announcement: SpokenAnnouncement, interrupted: Bool)] = []
    private(set) var stopCount: Int = 0

    func speak(_ announcement: SpokenAnnouncement, interruptCurrent: Bool) async {
        spoken.append((announcement, interruptCurrent))
    }

    func stopAll() async {
        stopCount += 1
    }
}

final class AudioCoDriverTests: XCTestCase {
    func testDynamicAnticipationScalesWithSpeedAndBluetoothLatency() {
        let lowLatency = CoDriverAudioConfig(reactionTimeSeconds: 2.5, bluetoothLatencySeconds: 0.05)
        let btLatency = CoDriverAudioConfig(reactionTimeSeconds: 2.5, bluetoothLatencySeconds: 0.35)

        let dSlow = lowLatency.callDistanceMeters(currentSpeedMPS: 15.0, targetSpeedMPS: 12.0, speechDurationSeconds: 1.5)
        let dFast = lowLatency.callDistanceMeters(currentSpeedMPS: 32.0, targetSpeedMPS: 12.0, speechDurationSeconds: 1.5)
        let dFastBT = btLatency.callDistanceMeters(currentSpeedMPS: 32.0, targetSpeedMPS: 12.0, speechDurationSeconds: 1.5)

        XCTAssertGreaterThan(dFast, dSlow * 2.0)
        // +0.30 s BT latency at 32 m/s adds exactly ~9.6 m lead distance
        XCTAssertEqual(dFastBT - dFast, 9.6, accuracy: 0.5)
    }

    func testChunkerGroupsTightlyLinkedCornersIntoSinglePhrase() {
        let note1 = PaceNote(
            distanceStart: 100, distanceApex: 120, distanceEnd: 145,
            direction: .right, severity: .grade3, notationValue: "3",
            modifiers: [.tightens(to: .grade2)],
            distanceToNext: 10, connector: .into,
            minRadius: 34, effectiveRadius: 35, totalAngleDegrees: 70, arcLength: 45,
            targetSpeedMPS: 16.0, entrySpeedMPS: 24.0, brakingLevel: .brake
        )
        let note2 = PaceNote(
            distanceStart: 155, distanceApex: 180, distanceEnd: 210,
            direction: .left, severity: .grade4, notationValue: "4",
            modifiers: [.long],
            distanceToNext: 120, connector: .distance(meters: 120),
            minRadius: 65, effectiveRadius: 68, totalAngleDegrees: 60, arcLength: 55,
            targetSpeedMPS: 22.0, entrySpeedMPS: 22.0
        )

        let chunks = PaceNoteChunker.buildChunks(from: [note1, note2], config: .default)
        XCTAssertEqual(chunks.count, 1, "Corners joined by .into ('sur') must group into 1 fluent phrase")
        XCTAssertTrue(chunks[0].fullText.contains("sur"))
        XCTAssertTrue(chunks[0].fullText.contains("Gauche 4"))
        XCTAssertEqual(chunks[0].urgentShortText, "DROITE 3 !")
    }

    func testTooLateGuardCompressesLateCallAndP0CustomWaypointPreempts() async {
        let sink = RecordingSpeechOutput()
        let scheduler = CoDriverScheduler(config: .default, output: sink)
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)

        let longDescriptionNote = PaceNote(
            distanceStart: 120, distanceApex: 140, distanceEnd: 165,
            direction: .right, severity: .grade2, notationValue: "2",
            modifiers: [.tightens(to: .grade1), .lateApex, .long, .overCrest],
            minRadius: 24, effectiveRadius: 26, totalAngleDegrees: 95, arcLength: 45,
            targetSpeedMPS: 14.0, entrySpeedMPS: 28.0, brakingLevel: .hardBrake,
            spokenText: "Droite 2, referme 1, tard, long, sur crête, gros frein"
        )
        let criticalWaypoint = CustomCallWaypoint(
            coordinate: origin,
            spokenText: "DANGER GRAVIER SORTIE",
            category: .danger,
            priority: .critical,
            triggerMode: .fixedDistanceAhead(meters: 40.0),
            snappedRouteDistanceS: 135.0
        )

        let pkg = EnrichedRoutePackage(
            name: "Urgency Test",
            origin: origin,
            totalLengthMeters: 300.0,
            vehicleProfileId: VehicleProfile.sportRoadCar.id,
            gripProfileId: GripProfile.dryAsphalt.id,
            samples: [],
            paceNotes: [longDescriptionNote],
            hazards: [],
            customWaypoints: [criticalWaypoint],
            speedProfile: [],
            sourceStatuses: []
        )

        await scheduler.loadRoute(pkg)
        let t0 = Date(timeIntervalSince1970: 3_000_000)

        // Car suddenly arrives only 28 m before corner at 25 m/s (~1.1 s remaining < full speech duration!)
        // -> Too Late Guard MUST compress to "DROITE 2 !"
        let latePose = VehiclePoseSnapshot(
            coordinate: origin,
            headingDegrees: 0,
            speedMPS: 25.0,
            matchedRouteDistanceS: 92.0,
            timestamp: t0
        )
        let fired1 = await scheduler.tick(pose: latePose)
        XCTAssertNotNil(fired1)
        XCTAssertEqual(fired1?.wasCompressedForUrgency, true)
        XCTAssertEqual(fired1?.text, "DROITE 2 !")

        // 0.2 s later at s = 97 m (38 m before pin <= 40 m threshold, while P1 call is still speaking!):
        // P0 critical custom waypoint MUST PREEMPT immediately (interruptCurrent == true)!
        let wpPose = VehiclePoseSnapshot(
            coordinate: origin,
            headingDegrees: 0,
            speedMPS: 25.0,
            matchedRouteDistanceS: 97.0,
            timestamp: t0.addingTimeInterval(0.2)
        )
        let fired2 = await scheduler.tick(pose: wpPose)
        XCTAssertNotNil(fired2)
        XCTAssertEqual(fired2?.isCustomWaypointCall, true)
        XCTAssertEqual(fired2?.priority, .p0Critical)

        let history = await sink.spoken
        XCTAssertEqual(history.count, 2)
        guard history.count == 2 else { return }
        XCTAssertTrue(history[1].interrupted)
    }

    func testSchedulerSuppressesPaceNotesCollidingWithTurnByTurnIntersection() async {
        let sink = RecordingSpeechOutput()
        let scheduler = CoDriverScheduler(
            config: CoDriverAudioConfig(speakTurnByTurnInstructions: true),
            output: sink
        )
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)

        let collidingNote = PaceNote(
            distanceStart: 120, distanceApex: 132, distanceEnd: 145,
            direction: .left, severity: .grade1, notationValue: "1",
            minRadius: 15, effectiveRadius: 16, totalAngleDegrees: 90, arcLength: 25,
            targetSpeedMPS: 10.0, entrySpeedMPS: 18.0, brakingLevel: .hardBrake,
            spokenText: "Gauche 1, gros frein"
        )
        let turnStep = NavigationStep(
            distanceS: 122.0,
            maneuver: .turnLeft,
            instructionText: "Tournez à gauche sur Avenue du Port",
            lengthMeters: 200.0,
            coordinate: origin
        )
        let pkg = EnrichedRoutePackage(
            name: "Intersection Test",
            origin: origin,
            totalLengthMeters: 300.0,
            vehicleProfileId: VehicleProfile.sportRoadCar.id,
            gripProfileId: GripProfile.dryAsphalt.id,
            samples: [],
            paceNotes: [collidingNote],
            hazards: [],
            navigationSteps: [turnStep],
            speedProfile: [],
            sourceStatuses: []
        )

        await scheduler.loadRoute(pkg)
        let t0 = Date(timeIntervalSince1970: 4_000_000)
        // At s = 76 m (distAhead = 46 m <= actionDist 49 m at 14 m/s), action turn-by-turn fires
        // and the colliding Grade 1 pace note at s = 120 m MUST be suppressed!
        let fired = await scheduler.tick(pose: VehiclePoseSnapshot(
            coordinate: origin,
            headingDegrees: 0,
            speedMPS: 14.0,
            matchedRouteDistanceS: 76.0,
            timestamp: t0
        ))
        XCTAssertNotNil(fired)
        XCTAssertTrue(fired?.text.contains("Tournez à gauche") == true, "Expected turn-by-turn instruction, got: \(fired?.text ?? "nil")")
    }

    func testPaceNoteChunkerAddsFlatOutOnCleanGrade6AndCapsModifiers() {
        let flat6 = PaceNote(
            distanceStart: 100, distanceApex: 130, distanceEnd: 160,
            direction: .right, severity: .grade6, notationValue: "6",
            minRadius: 170, effectiveRadius: 175, totalAngleDegrees: 25, arcLength: 60,
            targetSpeedMPS: 36.0, entrySpeedMPS: 36.0, brakingLevel: .none
        )
        let crowded = PaceNote(
            distanceStart: 300, distanceApex: 340, distanceEnd: 390,
            direction: .left, severity: .grade3, notationValue: "3",
            modifiers: [.tightens(to: .grade2), .lateApex, .overCrest, .veryLong, .dontCut],
            distanceToNext: 240, connector: .distance(meters: 240),
            minRadius: 40, effectiveRadius: 42, totalAngleDegrees: 80, arcLength: 90,
            targetSpeedMPS: 16.0, entrySpeedMPS: 24.0, brakingLevel: .brake
        )

        let chunks = PaceNoteChunker.buildChunks(from: [flat6, crowded], config: .default)
        XCTAssertEqual(chunks.count, 2)
        XCTAssertTrue(chunks[0].fullText.contains("à fond"), "Clean Grade 6 should say 'à fond': \(chunks[0].fullText)")
        XCTAssertTrue(chunks[1].fullText.contains("referme 2"), "Highest-priority modifier must stay: \(chunks[1].fullText)")
        XCTAssertTrue(chunks[1].fullText.contains("tard"), "2nd highest-priority modifier must stay: \(chunks[1].fullText)")
        XCTAssertFalse(chunks[1].fullText.contains("ne pas couper"), "Lower-priority 5th modifier should be capped out: \(chunks[1].fullText)")
        XCTAssertFalse(chunks[1].fullText.contains("240 mètres"), "Trailing distances > 200 m should be suppressed: \(chunks[1].fullText)")
    }

    func testDefaultSchedulerSilencesTurnByTurnStreetNamesAndSpeaksOnlyRallyCalls() async {
        let sink = RecordingSpeechOutput()
        let scheduler = CoDriverScheduler(config: .default, output: sink)
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)

        let stayStep = NavigationStep(
            distanceS: 100.0,
            maneuver: .keepRight,
            instructionText: "Restez sur la D337 pour aller sur la route de Spinoza",
            lengthMeters: 400.0,
            coordinate: origin
        )
        let turnStep = NavigationStep(
            distanceS: 120.0,
            maneuver: .turnLeft,
            instructionText: "Tournez à gauche sur Avenue du Port",
            lengthMeters: 200.0,
            coordinate: origin
        )
        let cornerNote = PaceNote(
            distanceStart: 122, distanceApex: 135, distanceEnd: 150,
            direction: .left, severity: .grade3, notationValue: "3",
            minRadius: 42, effectiveRadius: 45, totalAngleDegrees: 75, arcLength: 28,
            targetSpeedMPS: 16.0, entrySpeedMPS: 22.0, brakingLevel: .brake
        )
        let pkg = EnrichedRoutePackage(
            name: "Pure Rally Test",
            origin: origin,
            totalLengthMeters: 300.0,
            vehicleProfileId: VehicleProfile.sportRoadCar.id,
            gripProfileId: GripProfile.dryAsphalt.id,
            samples: [],
            paceNotes: [cornerNote],
            hazards: [],
            navigationSteps: [stayStep, turnStep],
            speedProfile: [],
            sourceStatuses: []
        )

        await scheduler.loadRoute(pkg)
        let t0 = Date(timeIntervalSince1970: 5_000_000)
        let fired = await scheduler.tick(pose: VehiclePoseSnapshot(
            coordinate: origin,
            headingDegrees: 0,
            speedMPS: 16.0,
            matchedRouteDistanceS: 75.0,
            timestamp: t0
        ))
        XCTAssertNotNil(fired)
        XCTAssertTrue(fired?.text.contains("Gauche 3") == true, "Expected pure rally call, got: \(fired?.text ?? "nil")")
        XCTAssertFalse(fired?.text.contains("Spinoza") == true)
        XCTAssertFalse(fired?.text.contains("Tournez") == true)
    }

    func testSchedulerNeverDropsPendingCallWhileBusySpeaking() async {
        let sink = RecordingSpeechOutput()
        let scheduler = CoDriverScheduler(config: .default, output: sink)
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)

        let note1 = PaceNote(
            distanceStart: 80, distanceApex: 95, distanceEnd: 110,
            direction: .right, severity: .grade3, notationValue: "3",
            minRadius: 42, effectiveRadius: 44, totalAngleDegrees: 70, arcLength: 30,
            targetSpeedMPS: 16.0, entrySpeedMPS: 20.0, brakingLevel: .brake
        )
        let note2 = PaceNote(
            distanceStart: 160, distanceApex: 175, distanceEnd: 190,
            direction: .left, severity: .grade3, notationValue: "3",
            minRadius: 42, effectiveRadius: 44, totalAngleDegrees: 70, arcLength: 30,
            targetSpeedMPS: 16.0, entrySpeedMPS: 20.0, brakingLevel: .brake
        )
        let pkg = EnrichedRoutePackage(
            name: "No Drop Test",
            origin: origin,
            totalLengthMeters: 300.0,
            vehicleProfileId: VehicleProfile.sportRoadCar.id,
            gripProfileId: GripProfile.dryAsphalt.id,
            samples: [],
            paceNotes: [note1, note2],
            hazards: [],
            speedProfile: [],
            sourceStatuses: []
        )

        await scheduler.loadRoute(pkg)
        let t0 = Date(timeIntervalSince1970: 6_000_000)

        // Call #1 fires at s = 50 m
        let first = await scheduler.tick(pose: VehiclePoseSnapshot(
            coordinate: origin, headingDegrees: 0, speedMPS: 16.0, matchedRouteDistanceS: 50.0, timestamp: t0
        ))
        XCTAssertNotNil(first)
        XCTAssertTrue(first?.text.contains("Droite 3") == true)

        // 0.4 s later, Call #2 enters range while Call #1 is still playing (same priority) -> deferred, NOT dropped
        let deferred = await scheduler.tick(pose: VehiclePoseSnapshot(
            coordinate: origin, headingDegrees: 0, speedMPS: 16.0, matchedRouteDistanceS: 120.0, timestamp: t0.addingTimeInterval(0.4)
        ))
        XCTAssertNil(deferred)

        // After Call #1 finishes (t0 + 4.0 s), Call #2 MUST fire cleanly!
        let second = await scheduler.tick(pose: VehiclePoseSnapshot(
            coordinate: origin, headingDegrees: 0, speedMPS: 16.0, matchedRouteDistanceS: 130.0, timestamp: t0.addingTimeInterval(4.0)
        ))
        XCTAssertNotNil(second, "Deferred call must NOT be dropped while speaker was busy")
        XCTAssertTrue(second?.text.contains("Gauche 3") == true)
    }

    func testChunkerEmitsCompleteFrenchStudioClipTokens() {
        let note1 = PaceNote(
            distanceStart: 100, distanceApex: 130, distanceEnd: 160,
            direction: .right, severity: .grade4, notationValue: "4",
            modifiers: [.long],
            distanceToNext: 10, connector: .into,
            minRadius: 65, effectiveRadius: 68, totalAngleDegrees: 65, arcLength: 60,
            targetSpeedMPS: 22.0, entrySpeedMPS: 22.0
        )
        let note2 = PaceNote(
            distanceStart: 170, distanceApex: 195, distanceEnd: 220,
            direction: .left, severity: .grade3, notationValue: "3",
            modifiers: [.tightens(to: .grade2)],
            minRadius: 42, effectiveRadius: 44, totalAngleDegrees: 80, arcLength: 50,
            targetSpeedMPS: 15.0, entrySpeedMPS: 24.0, brakingLevel: .hardBrake
        )
        let flat6 = PaceNote(
            distanceStart: 300, distanceApex: 330, distanceEnd: 360,
            direction: .right, severity: .grade6, notationValue: "6",
            minRadius: 170, effectiveRadius: 175, totalAngleDegrees: 25, arcLength: 60,
            targetSpeedMPS: 36.0, entrySpeedMPS: 36.0, brakingLevel: .none
        )

        let chunks = PaceNoteChunker.buildChunks(from: [note1, note2, flat6], config: .default)
        XCTAssertEqual(chunks.count, 2)
        XCTAssertEqual(chunks[0].clipTokens, ["droite_4", "long", "sur", "gauche_3", "referme_2", "gros_frein"])
        XCTAssertEqual(chunks[0].urgentClipTokens, ["droite_4"])
        XCTAssertEqual(chunks[1].clipTokens, ["droite_6", "a_fond"])
    }

    func testStandaloneHazardsUseStudioClipsAndDeduplicateWithin45Meters() async {
        let sink = RecordingSpeechOutput()
        let scheduler = CoDriverScheduler(config: .default, output: sink)
        let origin = GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1600.0)

        let crest1 = Hazard(type: .crest, severity: .high, s: 120, latitude: origin.latitude, longitude: origin.longitude)
        let crestDup = Hazard(type: .crest, severity: .high, s: 145, latitude: origin.latitude, longitude: origin.longitude)
        let dip = Hazard(type: .dip, severity: .medium, s: 250, latitude: origin.latitude, longitude: origin.longitude)

        let pkg = EnrichedRoutePackage(
            name: "Hazards Studio Test",
            origin: origin,
            totalLengthMeters: 400.0,
            vehicleProfileId: VehicleProfile.sportRoadCar.id,
            gripProfileId: GripProfile.dryAsphalt.id,
            samples: [],
            paceNotes: [],
            hazards: [crest1, crestDup, dip],
            customWaypoints: [],
            speedProfile: [],
            sourceStatuses: []
        )

        await scheduler.loadRoute(pkg)
        let t0 = Date(timeIntervalSince1970: 5_000_000)

        let first = await scheduler.tick(pose: VehiclePoseSnapshot(
            coordinate: origin, headingDegrees: 0, speedMPS: 18.0, matchedRouteDistanceS: 95.0, timestamp: t0
        ))
        XCTAssertEqual(first?.clipTokens, ["sur_crete"])

        // Duplicate crest at 145 m must be suppressed (within 45 m of 120 m)
        let dupCheck = await scheduler.tick(pose: VehiclePoseSnapshot(
            coordinate: origin, headingDegrees: 0, speedMPS: 18.0, matchedRouteDistanceS: 125.0, timestamp: t0.addingTimeInterval(2.5)
        ))
        XCTAssertNil(dupCheck)

        // Dip at 250 m must fire with studio compression clip
        let dipCall = await scheduler.tick(pose: VehiclePoseSnapshot(
            coordinate: origin, headingDegrees: 0, speedMPS: 18.0, matchedRouteDistanceS: 215.0, timestamp: t0.addingTimeInterval(7.0)
        ))
        XCTAssertEqual(dipCall?.clipTokens, ["compression"])
    }
}
