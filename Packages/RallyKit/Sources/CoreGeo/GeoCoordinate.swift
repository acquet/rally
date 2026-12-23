import Foundation

// MARK: - Geodetic & Local Metric Coordinates

/// Geographic coordinate on the WGS84 reference ellipsoid.
public struct GeoCoordinate: Codable, Hashable, Sendable {
    /// Geodetic latitude in decimal degrees [-90, 90].
    public var latitude: Double
    /// Geodetic longitude in decimal degrees [-180, 180].
    public var longitude: Double
    /// Altitude in meters above ellipsoid / MSL (optional).
    public var altitude: Double?

    public init(latitude: Double, longitude: Double, altitude: Double? = nil) {
        self.latitude = latitude
        self.longitude = longitude
        self.altitude = altitude
    }
}

/// Local tangent-plane metric coordinate in meters (East-North-Up).
public struct ENUCoordinate: Codable, Hashable, Sendable {
    public var east: Double
    public var north: Double
    public var up: Double

    public init(east: Double, north: Double, up: Double = 0.0) {
        self.east = east
        self.north = north
        self.up = up
    }

    /// 2D horizontal Euclidean distance to another ENU point.
    public func horizontalDistance(to other: ENUCoordinate) -> Double {
        hypot(other.east - east, other.north - north)
    }

    /// 3D Euclidean distance to another ENU point.
    public func distance3D(to other: ENUCoordinate) -> Double {
        let de = other.east - east
        let dn = other.north - north
        let du = other.up - up
        return sqrt(de * de + dn * dn + du * du)
    }
}

/// Earth-Centered, Earth-Fixed Cartesian coordinate in meters.
public struct ECEFCoordinate: Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var z: Double

    public init(x: Double, y: Double, z: Double) {
        self.x = x
        self.y = y
        self.z = z
    }
}

// MARK: - Local ENU Projection (Exact WGS84 Ellipsoid)

/// Projects WGS84 geodetic coordinates into a local East-North-Up (ENU) metric frame
/// centered on a route or sliding window origin, and vice versa.
///
/// Accuracy: sub-millimeter round-trip over 50+ km; horizontal length distortion < 0.005%
/// within a 50 km radius of the origin, without requiring UTM zone boundary handling.
public struct LocalENUProjection: Sendable, Hashable {
    public static let wgs84SemiMajorAxis: Double = 6_378_137.0
    public static let wgs84Flattening: Double = 1.0 / 298.257223563
    public static let wgs84EccentricitySquared: Double = wgs84Flattening * (2.0 - wgs84Flattening)

    public let origin: GeoCoordinate
    private let originECEF: ECEFCoordinate
    private let sinLat: Double
    private let cosLat: Double
    private let sinLon: Double
    private let cosLon: Double

    public init(origin: GeoCoordinate) {
        let normalizedOrigin = GeoCoordinate(
            latitude: origin.latitude,
            longitude: origin.longitude,
            altitude: origin.altitude ?? 0.0
        )
        self.origin = normalizedOrigin
        self.originECEF = Self.geodeticToECEF(normalizedOrigin)

        let latRad = normalizedOrigin.latitude * .pi / 180.0
        let lonRad = normalizedOrigin.longitude * .pi / 180.0
        self.sinLat = sin(latRad)
        self.cosLat = cos(latRad)
        self.sinLon = sin(lonRad)
        self.cosLon = cos(lonRad)
    }

    /// Converts WGS84 geodetic coordinates to ECEF (meters).
    public static func geodeticToECEF(_ coord: GeoCoordinate) -> ECEFCoordinate {
        let lat = coord.latitude * .pi / 180.0
        let lon = coord.longitude * .pi / 180.0
        let alt = coord.altitude ?? 0.0

        let sLat = sin(lat)
        let cLat = cos(lat)
        let sLon = sin(lon)
        let cLon = cos(lon)

        let n = wgs84SemiMajorAxis / sqrt(1.0 - wgs84EccentricitySquared * sLat * sLat)
        let x = (n + alt) * cLat * cLon
        let y = (n + alt) * cLat * sLon
        let z = (n * (1.0 - wgs84EccentricitySquared) + alt) * sLat
        return ECEFCoordinate(x: x, y: y, z: z)
    }

    /// Converts ECEF (meters) to WGS84 geodetic coordinates via Bowring iterative solver.
    public static func ecefToGeodetic(_ ecef: ECEFCoordinate) -> GeoCoordinate {
        let a = wgs84SemiMajorAxis
        let e2 = wgs84EccentricitySquared
        let p = hypot(ecef.x, ecef.y)
        let lon = atan2(ecef.y, ecef.x)

        var lat = atan2(ecef.z, p * (1.0 - e2))
        for _ in 0..<5 {
            let sLat = sin(lat)
            let n = a / sqrt(1.0 - e2 * sLat * sLat)
            lat = atan2(ecef.z + e2 * n * sLat, p)
        }

        let sLat = sin(lat)
        let cLat = cos(lat)
        let n = a / sqrt(1.0 - e2 * sLat * sLat)
        let alt: Double
        if abs(cLat) > 1e-10 {
            alt = p / cLat - n
        } else {
            alt = abs(ecef.z) / max(abs(sLat), 1e-10) - n * (1.0 - e2)
        }

        return GeoCoordinate(
            latitude: lat * 180.0 / .pi,
            longitude: lon * 180.0 / .pi,
            altitude: alt
        )
    }

    /// Projects a geodetic coordinate into the local ENU frame (meters).
    public func toENU(_ coord: GeoCoordinate) -> ENUCoordinate {
        let p = Self.geodeticToECEF(coord)
        let dx = p.x - originECEF.x
        let dy = p.y - originECEF.y
        let dz = p.z - originECEF.z

        let east = -sinLon * dx + cosLon * dy
        let north = -sinLat * cosLon * dx - sinLat * sinLon * dy + cosLat * dz
        let up = cosLat * cosLon * dx + cosLat * sinLon * dy + sinLat * dz
        return ENUCoordinate(east: east, north: north, up: up)
    }

    /// Converts a local ENU coordinate back to WGS84 geodetic coordinates.
    public func toGeodetic(_ enu: ENUCoordinate) -> GeoCoordinate {
        let dx = -sinLon * enu.east - sinLat * cosLon * enu.north + cosLat * cosLon * enu.up
        let dy = cosLon * enu.east - sinLat * sinLon * enu.north + cosLat * sinLon * enu.up
        let dz = cosLat * enu.north + sinLat * enu.up

        let ecef = ECEFCoordinate(
            x: originECEF.x + dx,
            y: originECEF.y + dy,
            z: originECEF.z + dz
        )
        return Self.ecefToGeodetic(ecef)
    }
}

// MARK: - Geodesic & Angular Helpers

public enum GeoMath {
    public static let meanEarthRadiusMeters: Double = 6_371_008.8

    /// Great-circle Haversine distance in meters between two WGS84 coordinates.
    public static func haversineDistance(from a: GeoCoordinate, to b: GeoCoordinate) -> Double {
        let lat1 = a.latitude * .pi / 180.0
        let lat2 = b.latitude * .pi / 180.0
        let dLat = (b.latitude - a.latitude) * .pi / 180.0
        let dLon = (b.longitude - a.longitude) * .pi / 180.0

        let sinDLat = sin(dLat * 0.5)
        let sinDLon = sin(dLon * 0.5)
        let h = sinDLat * sinDLat + cos(lat1) * cos(lat2) * sinDLon * sinDLon
        let c = 2.0 * atan2(sqrt(h), sqrt(max(0.0, 1.0 - h)))
        return meanEarthRadiusMeters * c
    }

    /// Compass heading in degrees [0, 360) where 0° = North, 90° = East.
    public static func compassHeadingDegrees(eastDelta: Double, northDelta: Double) -> Double {
        let rad = atan2(eastDelta, northDelta)
        let deg = rad * 180.0 / .pi
        return deg >= 0.0 ? deg : deg + 360.0
    }

    /// Wraps an angle in radians to (-pi, pi].
    public static func wrapRadians(_ angle: Double) -> Double {
        var a = angle.truncatingRemainder(dividingBy: 2.0 * .pi)
        if a > .pi { a -= 2.0 * .pi }
        if a <= -.pi { a += 2.0 * .pi }
        return a
    }

    /// Unwraps a sequence of angles in radians to remove 2*pi discontinuities.
    public static func unwrapAngles(_ angles: [Double]) -> [Double] {
        guard !angles.isEmpty else { return [] }
        var out = angles
        for i in 1..<out.count {
            let delta = wrapRadians(angles[i] - angles[i - 1])
            out[i] = out[i - 1] + delta
        }
        return out
    }
}
