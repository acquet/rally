import CoreGeo
import Foundation

// MARK: - 3D Vector (Pure Swift Sendable, zero SIMD/Accelerate platform coupling)

public struct Vector3D: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var z: Double

    public init(x: Double, y: Double, z: Double) {
        self.x = x
        self.y = y
        self.z = z
    }

    public static let zero = Vector3D(x: 0, y: 0, z: 0)

    public var norm: Double {
        sqrt(x * x + y * y + z * z)
    }

    public func normalized() -> Vector3D {
        let n = norm
        guard n > 1e-12 else { return .zero }
        return Vector3D(x: x / n, y: y / n, z: z / n)
    }

    public func dot(_ other: Vector3D) -> Double {
        x * other.x + y * other.y + z * other.z
    }

    public func cross(_ other: Vector3D) -> Vector3D {
        Vector3D(
            x: y * other.z - z * other.y,
            y: z * other.x - x * other.z,
            z: x * other.y - y * other.x
        )
    }

    public static func + (lhs: Vector3D, rhs: Vector3D) -> Vector3D {
        Vector3D(x: lhs.x + rhs.x, y: lhs.y + rhs.y, z: lhs.z + rhs.z)
    }

    public static func - (lhs: Vector3D, rhs: Vector3D) -> Vector3D {
        Vector3D(x: lhs.x - rhs.x, y: lhs.y - rhs.y, z: lhs.z - rhs.z)
    }

    public static func * (lhs: Vector3D, rhs: Double) -> Vector3D {
        Vector3D(x: lhs.x * rhs, y: lhs.y * rhs, z: lhs.z * rhs)
    }

    public static prefix func - (v: Vector3D) -> Vector3D {
        Vector3D(x: -v.x, y: -v.y, z: -v.z)
    }
}

/// 3x3 rotation matrix transforming phone-frame vectors into vehicle frame:
///   X = vehicle forward, Y = vehicle left, Z = vehicle up.
public struct RotationMatrix3x3: Codable, Hashable, Sendable {
    /// Row 0 (projects phone vector onto vehicle Forward X axis).
    public var rowX: Vector3D
    /// Row 1 (projects phone vector onto vehicle Left Y axis).
    public var rowY: Vector3D
    /// Row 2 (projects phone vector onto vehicle Up Z axis).
    public var rowZ: Vector3D

    public init(rowX: Vector3D, rowY: Vector3D, rowZ: Vector3D) {
        self.rowX = rowX
        self.rowY = rowY
        self.rowZ = rowZ
    }

    public static let identity = RotationMatrix3x3(
        rowX: Vector3D(x: 1, y: 0, z: 0),
        rowY: Vector3D(x: 0, y: 1, z: 0),
        rowZ: Vector3D(x: 0, y: 0, z: 1)
    )

    public func apply(to v: Vector3D) -> Vector3D {
        Vector3D(x: rowX.dot(v), y: rowY.dot(v), z: rowZ.dot(v))
    }
}

// MARK: - Sensor Inputs & Abstractions

public enum PositionSourceKind: String, Codable, Hashable, Sendable {
    case internalCoreLocation
    case externalBLE_NMEA
    case externalBLE_UBX
    case simulated
}

public struct GPSFix: Codable, Hashable, Sendable {
    public var coordinate: GeoCoordinate
    /// 1-sigma horizontal accuracy radius in meters (negative = invalid).
    public var horizontalAccuracyMeters: Double
    /// Ground speed in m/s (negative = invalid).
    public var speedMPS: Double
    /// Speed accuracy in m/s (negative = invalid).
    public var speedAccuracyMPS: Double
    /// Compass course in degrees [0, 360), 0° = North, 90° = East (negative = invalid).
    public var courseDegrees: Double
    /// Course accuracy in degrees (negative = invalid).
    public var courseAccuracyDegrees: Double
    public var timestamp: Date
    public var source: PositionSourceKind

    public init(
        coordinate: GeoCoordinate,
        horizontalAccuracyMeters: Double = 5.0,
        speedMPS: Double = 0.0,
        speedAccuracyMPS: Double = 0.5,
        courseDegrees: Double = -1.0,
        courseAccuracyDegrees: Double = 10.0,
        timestamp: Date = Date(),
        source: PositionSourceKind = .internalCoreLocation
    ) {
        self.coordinate = coordinate
        self.horizontalAccuracyMeters = horizontalAccuracyMeters
        self.speedMPS = speedMPS
        self.speedAccuracyMPS = speedAccuracyMPS
        self.courseDegrees = courseDegrees
        self.courseAccuracyDegrees = courseAccuracyDegrees
        self.timestamp = timestamp
        self.source = source
    }

    public var isPositionValid: Bool { horizontalAccuracyMeters > 0.0 && horizontalAccuracyMeters < 150.0 }
    public var isSpeedValid: Bool { speedMPS >= 0.0 }
    public var isCourseValid: Bool { courseDegrees >= 0.0 && courseDegrees <= 360.0 && speedMPS >= 1.5 }
}

/// Sample from `CMDeviceMotion` at 50–100 Hz (or simulated IMU).
public struct IMUSample: Codable, Hashable, Sendable {
    public var timestamp: Date
    /// Gravity vector in phone coordinates (in g units, pointing toward Earth center).
    public var gravityG: Vector3D
    /// User linear acceleration (gravity removed) in phone coordinates (in m/s²).
    public var userAccelerationMPS2: Vector3D
    /// Angular velocity in phone coordinates (rad/s).
    public var rotationRateRadS: Vector3D

    public init(
        timestamp: Date = Date(),
        gravityG: Vector3D = Vector3D(x: 0, y: 0, z: -1),
        userAccelerationMPS2: Vector3D = .zero,
        rotationRateRadS: Vector3D = .zero
    ) {
        self.timestamp = timestamp
        self.gravityG = gravityG
        self.userAccelerationMPS2 = userAccelerationMPS2
        self.rotationRateRadS = rotationRateRadS
    }
}

public protocol PositionSource: Sendable {
    var sourceKind: PositionSourceKind { get }
    func startUpdates() -> AsyncStream<GPSFix>
    func stopUpdates()
}

public protocol IMUSource: Sendable {
    var sampleRateHz: Double { get }
    func startUpdates() -> AsyncStream<IMUSample>
    func stopUpdates()
}

// MARK: - Fused Vehicle State & Health

public enum TrackingHealth: Codable, Hashable, Sendable {
    case nominal
    case degradedAccuracy(horizontalMeters: Double)
    case deadReckoning(secondsWithoutGPS: Double)
    case lost
}

public struct FusedVehicleState: Codable, Hashable, Sendable {
    public var coordinate: GeoCoordinate
    public var east: Double
    public var north: Double
    public var speedMPS: Double
    /// Compass heading in degrees [0, 360), 0° = North, 90° = East.
    public var headingDegrees: Double
    /// Yaw rate in rad/s (+ = turning left / CCW).
    public var yawRateRadS: Double
    /// Calibrated vehicle-frame accelerations (m/s²).
    public var aLongMPS2: Double
    public var aLatMPS2: Double
    public var aVertMPS2: Double
    /// Estimated 1-sigma horizontal position uncertainty from EKF covariance (m).
    public var positionStdDevMeters: Double
    public var health: TrackingHealth
    /// Optional matched curvilinear distance along active route (m).
    public var matchedRouteDistanceS: Double?
    public var timestamp: Date

    public init(
        coordinate: GeoCoordinate,
        east: Double,
        north: Double,
        speedMPS: Double,
        headingDegrees: Double,
        yawRateRadS: Double = 0.0,
        aLongMPS2: Double = 0.0,
        aLatMPS2: Double = 0.0,
        aVertMPS2: Double = 0.0,
        positionStdDevMeters: Double = 5.0,
        health: TrackingHealth = .nominal,
        matchedRouteDistanceS: Double? = nil,
        timestamp: Date = Date()
    ) {
        self.coordinate = coordinate
        self.east = east
        self.north = north
        self.speedMPS = speedMPS
        self.headingDegrees = headingDegrees
        self.yawRateRadS = yawRateRadS
        self.aLongMPS2 = aLongMPS2
        self.aLatMPS2 = aLatMPS2
        self.aVertMPS2 = aVertMPS2
        self.positionStdDevMeters = positionStdDevMeters
        self.health = health
        self.matchedRouteDistanceS = matchedRouteDistanceS
        self.timestamp = timestamp
    }
}
