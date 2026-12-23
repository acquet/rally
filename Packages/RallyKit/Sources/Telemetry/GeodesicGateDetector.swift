import CoreGeo
import Foundation

// MARK: - Geodesic Oriented Virtual Gate Crossing Detector (Sub-Second Interpolation)

public struct GateCrossingEvent: Hashable, Sendable {
    public var gateId: UUID
    public var gateLabel: String
    /// Sub-second linearly interpolated crossing timestamp: `t0 + u * (t1 - t0)`.
    public var crossingTimestamp: Date
    /// Exact fraction `u` in [0, 1] along segment `(prevPose -> currPose)`.
    public var interpolationFraction: Double
    /// Crossing speed interpolated at the gate line (m/s).
    public var crossingSpeedMPS: Double
    /// Crossing heading in degrees [0, 360).
    public var crossingHeadingDegrees: Double

    public init(
        gateId: UUID,
        gateLabel: String,
        crossingTimestamp: Date,
        interpolationFraction: Double,
        crossingSpeedMPS: Double,
        crossingHeadingDegrees: Double
    ) {
        self.gateId = gateId
        self.gateLabel = gateLabel
        self.crossingTimestamp = crossingTimestamp
        self.interpolationFraction = interpolationFraction
        self.crossingSpeedMPS = crossingSpeedMPS
        self.crossingHeadingDegrees = crossingHeadingDegrees
    }
}

public struct TimedTrackSample: Hashable, Sendable {
    public var timestamp: Date
    public var coordinate: GeoCoordinate
    public var speedMPS: Double
    public var headingDegrees: Double
    public var aLongMPS2: Double
    public var aLatMPS2: Double
    public var aVertMPS2: Double

    public init(
        timestamp: Date,
        coordinate: GeoCoordinate,
        speedMPS: Double,
        headingDegrees: Double,
        aLongMPS2: Double = 0.0,
        aLatMPS2: Double = 0.0,
        aVertMPS2: Double = 0.0
    ) {
        self.timestamp = timestamp
        self.coordinate = coordinate
        self.speedMPS = speedMPS
        self.headingDegrees = headingDegrees
        self.aLongMPS2 = aLongMPS2
        self.aLatMPS2 = aLatMPS2
        self.aVertMPS2 = aVertMPS2
    }
}

/// Pure-geometry directional gate helper: builds perpendicular gates across a road axis and
/// detects exact line-segment intersection between `(X_{k-1}, X_k)` and `(P1, P2)` with
/// heading cone verification and sub-second temporal interpolation.
public enum GeodesicGateDetector {
    /// Builds an oriented virtual gate segment `P1 P2` perpendicular to `headingDegrees`
    /// centered on `center` with total width `widthMeters` (typically 14–20 m).
    public static func makePerpendicularGate(
        label: String,
        center: GeoCoordinate,
        headingDegrees: Double,
        widthMeters: Double = 16.0,
        headingToleranceDegrees: Double = 55.0,
        directionMode: GateDirectionMode = .oneWay
    ) -> SegmentGate {
        let proj = LocalENUProjection(origin: center)
        let hdgRad = headingDegrees * .pi / 180.0
        // Forward vector = (sin(hdg), cos(hdg)); right perpendicular = (cos(hdg), -sin(hdg))
        let halfW = max(4.0, widthMeters * 0.5)
        let perpE = cos(hdgRad) * halfW
        let perpN = -sin(hdgRad) * halfW

        let p1 = proj.toGeodetic(ENUCoordinate(east: -perpE, north: -perpN, up: 0.0))
        let p2 = proj.toGeodetic(ENUCoordinate(east: perpE, north: perpN, up: 0.0))
        return SegmentGate(
            label: label,
            p1: p1,
            p2: p2,
            expectedHeadingDegrees: headingDegrees,
            headingToleranceDegrees: headingToleranceDegrees,
            directionMode: directionMode
        )
    }

    /// Tests whether the motion segment `from -> to` crosses `gate` within its heading cone,
    /// returning the sub-second interpolated crossing event if crossed.
    public static func detectCrossing(
        from prev: TimedTrackSample,
        to curr: TimedTrackSample,
        gate: SegmentGate
    ) -> GateCrossingEvent? {
        let proj = LocalENUProjection(origin: gate.p1)
        let a = proj.toENU(prev.coordinate)
        let b = proj.toENU(curr.coordinate)
        let p1 = ENUCoordinate(east: 0.0, north: 0.0, up: 0.0)
        let p2 = proj.toENU(gate.p2)

        // Motion vector r = B - A, gate vector s = P2 - P1
        let rx = b.east - a.east
        let ry = b.north - a.north
        let sx = p2.east - p1.east
        let sy = p2.north - p1.north

        let denom = rx * sy - ry * sx
        guard abs(denom) > 1e-9 else { return nil } // parallel / collinear

        let qpx = p1.east - a.east
        let qpy = p1.north - a.north

        // u = parameter along vehicle displacement [0, 1]
        // t = parameter along gate segment [0, 1]
        let u = (qpx * sy - qpy * sx) / denom
        let t = (qpx * ry - qpy * rx) / denom

        guard u >= 0.0 && u <= 1.0 && t >= 0.0 && t <= 1.0 else { return nil }

        // Compute true displacement heading and verify directional cone
        let dispHeading = GeoMath.compassHeadingDegrees(eastDelta: rx, northDelta: ry)
        let angleDiff = smallestAngularDiffDegrees(dispHeading, gate.expectedHeadingDegrees)

        switch gate.directionMode {
        case .oneWay:
            guard angleDiff <= gate.headingToleranceDegrees else { return nil }
        case .bidirectional:
            let revDiff = smallestAngularDiffDegrees(dispHeading, (gate.expectedHeadingDegrees + 180.0).truncatingRemainder(dividingBy: 360.0))
            guard min(angleDiff, revDiff) <= gate.headingToleranceDegrees else { return nil }
        }

        let dt = curr.timestamp.timeIntervalSince(prev.timestamp)
        let crossTime = prev.timestamp.addingTimeInterval(u * dt)
        let crossSpeed = prev.speedMPS + u * (curr.speedMPS - prev.speedMPS)

        return GateCrossingEvent(
            gateId: gate.id,
            gateLabel: gate.label,
            crossingTimestamp: crossTime,
            interpolationFraction: u,
            crossingSpeedMPS: crossSpeed,
            crossingHeadingDegrees: dispHeading
        )
    }

    private static func smallestAngularDiffDegrees(_ a: Double, _ b: Double) -> Double {
        var d = (a - b).truncatingRemainder(dividingBy: 360.0)
        if d > 180.0 { d -= 360.0 }
        if d < -180.0 { d += 360.0 }
        return abs(d)
    }
}
