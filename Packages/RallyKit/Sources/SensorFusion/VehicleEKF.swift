import CoreGeo
import Foundation

// MARK: - 6-State Extended Kalman Filter (EKF) for Vehicle Localization

/// Fuses 50–100 Hz calibrated IMU (`a_long`, `yaw_rate`) with 1–25 Hz GPS fixes (`CoreLocation` or BLE NMEA/UBX).
///
/// State vector (local ENU frame):
///   `x = [px (East), py (North), v (m/s), psi (math heading rad, 0=E, pi/2=N), b_omega (rad/s), b_a (m/s²)]^T`
///
/// Features:
/// - Full 6x6 covariance propagation with Joseph-form symmetric update (guaranteed PSD).
/// - Measurement noise weighted dynamically by `horizontalAccuracy`, `speedAccuracy`, `courseAccuracy`.
/// - Tunnel / canyon dead-reckoning mode with explicit uncertainty growth and clean GPS re-acquisition.
public struct VehicleEKF: Sendable {
    public private(set) var origin: GeoCoordinate?
    private var projection: LocalENUProjection?

    // 6-state vector [px, py, v, psi, b_omega, b_a]
    private var x: [Double] = [0, 0, 0, .pi / 2.0, 0, 0]
    // 6x6 covariance matrix stored row-major (36 doubles — stack-friendly, fast)
    private var P: [Double] = VehicleEKF.initialCovariance()

    private var lastIMUTimestamp: Date?
    private var lastGPSTimestamp: Date?
    private var lastVehicleAccel: Vector3D = .zero
    private var lastYawRateRadS: Double = 0.0
    public private(set) var isInitialized: Bool = false

    // Process noise spectral densities
    public var accelProcessNoiseStd: Double = 0.9      // m/s²
    public var yawRateProcessNoiseStd: Double = 0.06   // rad/s
    public var yawBiasRandomWalkStd: Double = 0.002    // rad/s/sqrt(s)
    public var accelBiasRandomWalkStd: Double = 0.03   // m/s²/sqrt(s)
    public var maxDeadReckoningSeconds: Double = 20.0

    public init() {}

    public mutating func reset() {
        origin = nil
        projection = nil
        x = [0, 0, 0, .pi / 2.0, 0, 0]
        P = Self.initialCovariance()
        lastIMUTimestamp = nil
        lastGPSTimestamp = nil
        lastVehicleAccel = .zero
        lastYawRateRadS = 0.0
        isInitialized = false
    }

    // MARK: - High-Rate IMU Prediction (50–100 Hz)

    /// Predicts state forward using calibrated vehicle-frame IMU (`aLong`, `aLat`, `aVert`, `yawRateZ`).
    public mutating func predict(
        vehicleAccelMPS2: Vector3D,
        vehicleYawRateRadS: Double,
        timestamp: Date
    ) {
        lastVehicleAccel = vehicleAccelMPS2
        lastYawRateRadS = vehicleYawRateRadS
        guard isInitialized else {
            lastIMUTimestamp = timestamp
            return
        }

        let dt: Double
        if let prev = lastIMUTimestamp {
            dt = timestamp.timeIntervalSince(prev)
        } else {
            dt = 0.02
        }
        lastIMUTimestamp = timestamp
        guard dt > 1e-4 && dt <= 1.0 else { return }

        let v = x[2]
        let psi = x[3]
        let bOmega = x[4]
        let bA = x[5]

        let omega = vehicleYawRateRadS - bOmega
        let aLong = vehicleAccelMPS2.x - bA

        // Midpoint integration of heading & velocity
        let psiMid = psi + 0.5 * omega * dt
        let vNew = max(0.0, v + aLong * dt)
        let vAvg = 0.5 * (v + vNew)

        x[0] += vAvg * cos(psiMid) * dt
        x[1] += vAvg * sin(psiMid) * dt
        x[2] = vNew
        x[3] = GeoMath.wrapRadians(psi + omega * dt)

        // State transition Jacobian F (6x6)
        var F = Self.identity6()
        F[0 * 6 + 2] = cos(psiMid) * dt
        F[0 * 6 + 3] = -vAvg * sin(psiMid) * dt
        F[0 * 6 + 5] = -0.5 * cos(psiMid) * dt * dt
        F[1 * 6 + 2] = sin(psiMid) * dt
        F[1 * 6 + 3] = vAvg * cos(psiMid) * dt
        F[1 * 6 + 5] = -0.5 * sin(psiMid) * dt * dt
        F[2 * 6 + 5] = -dt
        F[3 * 6 + 4] = -dt

        // Process noise covariance Q (diagonal scaled by dt)
        var Q = [Double](repeating: 0.0, count: 36)
        let qPos = 0.25 * accelProcessNoiseStd * accelProcessNoiseStd * pow(dt, 4.0) + 0.01 * dt
        let qVel = accelProcessNoiseStd * accelProcessNoiseStd * dt * dt
        let qPsi = yawRateProcessNoiseStd * yawRateProcessNoiseStd * dt * dt
        Q[0 * 6 + 0] = qPos
        Q[1 * 6 + 1] = qPos
        Q[2 * 6 + 2] = qVel
        Q[3 * 6 + 3] = qPsi
        Q[4 * 6 + 4] = yawBiasRandomWalkStd * yawBiasRandomWalkStd * dt
        Q[5 * 6 + 5] = accelBiasRandomWalkStd * accelBiasRandomWalkStd * dt

        // P = F * P * F^T + Q
        let fp = Self.matMul6(F, P)
        let fpft = Self.matMul6TransposeRight(fp, F)
        for i in 0..<36 {
            P[i] = fpft[i] + Q[i]
        }
        Self.symmetrize6(&P)
    }

    // MARK: - GPS Measurement Update (1–25 Hz)

    public mutating func update(gps: GPSFix) {
        guard gps.isPositionValid else { return }

        // Initialize local ENU origin on first valid GPS fix
        if !isInitialized {
            let orig = GeoCoordinate(
                latitude: gps.coordinate.latitude,
                longitude: gps.coordinate.longitude,
                altitude: gps.coordinate.altitude ?? 0.0
            )
            origin = orig
            projection = LocalENUProjection(origin: orig)
            x[0] = 0.0
            x[1] = 0.0
            x[2] = gps.isSpeedValid ? gps.speedMPS : 0.0
            if gps.isCourseValid {
                x[3] = compassToMathRadians(gps.courseDegrees)
            }
            let posVar = max(4.0, gps.horizontalAccuracyMeters * gps.horizontalAccuracyMeters)
            P = Self.initialCovariance()
            P[0 * 6 + 0] = posVar
            P[1 * 6 + 1] = posVar
            lastGPSTimestamp = gps.timestamp
            lastIMUTimestamp = gps.timestamp
            isInitialized = true
            return
        }

        guard let proj = projection else { return }
        let enu = proj.toENU(gps.coordinate)

        // Check if we are recovering from a long GPS blackout (> 5 s): relax innovation gating
        let gapSeconds = lastGPSTimestamp.map { gps.timestamp.timeIntervalSince($0) } ?? 0.0
        let posSigma = max(1.5, gps.horizontalAccuracyMeters)
        let posVar = posSigma * posSigma

        let dx = enu.east - x[0]
        let dy = enu.north - x[1]
        let disp = hypot(dx, dy)

        // Coarse-to-precise fast snap: when cold-started on a coarse cell/Wi-Fi fix (>22 m)
        // and a sharp GNSS lock (<=12 m) arrives, snap immediately instead of lagging behind.
        let currentPosStd = sqrt(max(0.0, 0.5 * (P[0 * 6 + 0] + P[1 * 6 + 1])))
        if currentPosStd > 22.0 && posSigma <= 12.0 {
            x[0] = enu.east
            x[1] = enu.north
            P[0 * 6 + 0] = posVar
            P[1 * 6 + 1] = posVar
            if gps.isSpeedValid {
                let spdSigma = gps.speedAccuracyMPS > 0.0 ? max(0.3, gps.speedAccuracyMPS) : 1.0
                scalarUpdate(stateIndex: 2, measurement: gps.speedMPS, variance: spdSigma * spdSigma)
                x[2] = max(0.0, x[2])
            }
            if gps.isCourseValid {
                let measPsi = compassToMathRadians(gps.courseDegrees)
                let crsDeg = gps.courseAccuracyDegrees > 0.0 ? max(3.0, gps.courseAccuracyDegrees) : 12.0
                let crsRad = crsDeg * .pi / 180.0
                scalarAngularUpdate(stateIndex: 3, measurementRad: measPsi, variance: crsRad * crsRad)
            }
            lastGPSTimestamp = gps.timestamp
            return
        }

        // Multipath velocity-jump rejection (e.g. urban canyon reflection > 288 km/h)
        if gapSeconds > 0.05 && gapSeconds < 4.0 && posSigma > 12.0 {
            let impliedSpeed = disp / gapSeconds
            if impliedSpeed > 80.0 {
                return
            }
        }

        // Outlier rejection on position (Mahalanobis check, bypassed during tunnel recovery)
        if gapSeconds < 5.0 {
            let innovVar = max(4.0, P[0 * 6 + 0] + P[1 * 6 + 1] + 2.0 * posVar)
            let mahalSq = (dx * dx + dy * dy) / innovVar
            if mahalSq > 36.0 { // > 6 sigma impossible jump -> ignore glitch fix
                return
            }
        }

        // Zero-Velocity Update (ZUPT): damp stationary bounce & accelerometer bias drift
        let isStationaryFix = gps.isSpeedValid && gps.speedMPS < 0.45 && gps.horizontalAccuracyMeters <= 25.0
        let effectivePosVar: Double
        if isStationaryFix && disp < max(6.0, posSigma * 1.2) {
            effectivePosVar = posVar * 9.0
            scalarUpdate(stateIndex: 2, measurement: 0.0, variance: 0.04)
            x[2] = 0.0
            x[5] *= 0.85
        } else {
            effectivePosVar = posVar
        }

        // 1. Scalar sequential updates for East (idx 0) and North (idx 1)
        scalarUpdate(stateIndex: 0, measurement: enu.east, variance: effectivePosVar)
        scalarUpdate(stateIndex: 1, measurement: enu.north, variance: effectivePosVar)

        // 2. Speed update (idx 2)
        if gps.isSpeedValid && !isStationaryFix {
            let spdSigma = gps.speedAccuracyMPS > 0.0 ? max(0.3, gps.speedAccuracyMPS) : 1.0
            scalarUpdate(stateIndex: 2, measurement: gps.speedMPS, variance: spdSigma * spdSigma)
            x[2] = max(0.0, x[2])
        }

        // 3. Heading update (idx 3) with speed-adaptive covariance so slow-speed GPS course jitter
        // never twists heading at hairpins/stops while crisp highway fixes stay tightly locked.
        if gps.isCourseValid {
            let measPsi = compassToMathRadians(gps.courseDegrees)
            var crsDeg = gps.courseAccuracyDegrees > 0.0 ? gps.courseAccuracyDegrees : 12.0
            if gps.speedMPS < 4.0 {
                crsDeg = max(crsDeg, 35.0 - gps.speedMPS * 5.0)
            } else if gps.speedMPS >= 8.0 && gps.horizontalAccuracyMeters <= 10.0 {
                crsDeg = max(2.5, crsDeg)
            } else {
                crsDeg = max(3.0, crsDeg)
            }
            let crsRad = crsDeg * .pi / 180.0
            scalarAngularUpdate(stateIndex: 3, measurementRad: measPsi, variance: crsRad * crsRad)
        }

        // Clamp biases within physically sane bounds
        x[4] = min(0.15, max(-0.15, x[4]))
        x[5] = min(2.0, max(-2.0, x[5]))
        lastGPSTimestamp = gps.timestamp
    }

    /// Fuses high-precision OBD-II wheel speed into the EKF velocity state (with ZUPT when stopped).
    public mutating func updateOBDSpeed(speedMPS: Double, timestamp: Date) {
        guard isInitialized, speedMPS >= 0.0 && speedMPS <= 110.0 else { return }
        if speedMPS < 0.2 {
            scalarUpdate(stateIndex: 2, measurement: 0.0, variance: 0.02)
            x[2] = 0.0
            x[5] *= 0.85
        } else {
            let sigma = 0.25
            scalarUpdate(stateIndex: 2, measurement: speedMPS, variance: sigma * sigma)
            x[2] = max(0.0, x[2])
        }
        x[5] = min(2.0, max(-2.0, x[5]))
        _ = timestamp
    }

    /// Returns the current fused vehicle state snapshot with dead-reckoning health status.
    public func currentState(at now: Date = Date(), matchedRouteS: Double? = nil) -> FusedVehicleState? {
        guard isInitialized, let proj = projection else { return nil }
        let geo = proj.toGeodetic(ENUCoordinate(east: x[0], north: x[1], up: 0.0))
        let posStd = sqrt(max(0.0, 0.5 * (P[0 * 6 + 0] + P[1 * 6 + 1])))

        let secondsWithoutGPS = lastGPSTimestamp.map { max(0.0, now.timeIntervalSince($0)) } ?? 0.0
        let health: TrackingHealth
        if secondsWithoutGPS > maxDeadReckoningSeconds {
            health = .lost
        } else if secondsWithoutGPS > 2.5 {
            health = .deadReckoning(secondsWithoutGPS: secondsWithoutGPS)
        } else if posStd > 15.0 {
            health = .degradedAccuracy(horizontalMeters: posStd)
        } else {
            health = .nominal
        }

        return FusedVehicleState(
            coordinate: geo,
            east: x[0],
            north: x[1],
            speedMPS: x[2],
            headingDegrees: mathRadiansToCompass(x[3]),
            yawRateRadS: lastYawRateRadS - x[4],
            aLongMPS2: lastVehicleAccel.x - x[5],
            aLatMPS2: lastVehicleAccel.y,
            aVertMPS2: lastVehicleAccel.z,
            positionStdDevMeters: posStd,
            health: health,
            matchedRouteDistanceS: matchedRouteS,
            timestamp: now
        )
    }

    /// Returns a latency-compensated pose projected forward along the estimated velocity & heading
    /// to counter CoreLocation/GNSS delivery latency (typically 0.15–0.40 s) at driving speeds.
    public func latencyCompensatedState(
        at now: Date = Date(),
        maxLeadSeconds: Double = 0.45,
        matchedRouteS: Double? = nil
    ) -> FusedVehicleState? {
        guard var state = currentState(at: now, matchedRouteS: matchedRouteS),
              let proj = projection else {
            return nil
        }
        let refTime = max(lastIMUTimestamp ?? .distantPast, lastGPSTimestamp ?? .distantPast)
        guard refTime != .distantPast else { return state }

        let lead = min(max(0.0, maxLeadSeconds), max(0.0, now.timeIntervalSince(refTime)))
        if lead > 0.01 && state.speedMPS >= 2.0 {
            let dist = state.speedMPS * lead
            let omega = min(1.2, max(-1.2, lastYawRateRadS - x[4]))
            let psiMid = x[3] + 0.5 * omega * lead
            let newEast = state.east + dist * cos(psiMid)
            let newNorth = state.north + dist * sin(psiMid)
            state.east = newEast
            state.north = newNorth
            state.headingDegrees = mathRadiansToCompass(GeoMath.wrapRadians(x[3] + omega * lead))
            state.coordinate = proj.toGeodetic(ENUCoordinate(east: newEast, north: newNorth, up: 0.0))
        }
        return state
    }

    // MARK: - Scalar Joseph-Form EKF Updates (Exact & Numerically Stable)

    private mutating func scalarUpdate(stateIndex hIdx: Int, measurement z: Double, variance r: Double) {
        let innov = z - x[hIdx]
        let s = P[hIdx * 6 + hIdx] + r
        guard s > 1e-12 else { return }

        var K = [Double](repeating: 0.0, count: 6)
        for i in 0..<6 {
            K[i] = P[i * 6 + hIdx] / s
            x[i] += K[i] * innov
        }

        // Joseph form: P = (I - K H) P (I - K H)^T + K R K^T
        var IKH = Self.identity6()
        for i in 0..<6 {
            IKH[i * 6 + hIdx] -= K[i]
        }
        let temp = Self.matMul6(IKH, P)
        var newP = Self.matMul6TransposeRight(temp, IKH)
        for i in 0..<6 {
            for j in 0..<6 {
                newP[i * 6 + j] += K[i] * r * K[j]
            }
        }
        Self.symmetrize6(&newP)
        P = newP
    }

    private mutating func scalarAngularUpdate(stateIndex hIdx: Int, measurementRad z: Double, variance r: Double) {
        let innov = GeoMath.wrapRadians(z - x[hIdx])
        let s = P[hIdx * 6 + hIdx] + r
        guard s > 1e-12 else { return }

        var K = [Double](repeating: 0.0, count: 6)
        for i in 0..<6 {
            K[i] = P[i * 6 + hIdx] / s
            x[i] += K[i] * innov
        }
        x[hIdx] = GeoMath.wrapRadians(x[hIdx])

        var IKH = Self.identity6()
        for i in 0..<6 {
            IKH[i * 6 + hIdx] -= K[i]
        }
        let temp = Self.matMul6(IKH, P)
        var newP = Self.matMul6TransposeRight(temp, IKH)
        for i in 0..<6 {
            for j in 0..<6 {
                newP[i * 6 + j] += K[i] * r * K[j]
            }
        }
        Self.symmetrize6(&newP)
        P = newP
    }

    // MARK: - 6x6 Matrix Math Helpers

    private static func initialCovariance() -> [Double] {
        var m = [Double](repeating: 0.0, count: 36)
        m[0 * 6 + 0] = 25.0   // px var
        m[1 * 6 + 1] = 25.0   // py var
        m[2 * 6 + 2] = 4.0    // v var
        m[3 * 6 + 3] = 0.25   // psi var
        m[4 * 6 + 4] = 0.0025 // b_omega var
        m[5 * 6 + 5] = 0.16   // b_a var
        return m
    }

    private static func identity6() -> [Double] {
        var m = [Double](repeating: 0.0, count: 36)
        for i in 0..<6 { m[i * 6 + i] = 1.0 }
        return m
    }

    private static func matMul6(_ a: [Double], _ b: [Double]) -> [Double] {
        var c = [Double](repeating: 0.0, count: 36)
        for i in 0..<6 {
            for k in 0..<6 {
                let aik = a[i * 6 + k]
                if aik == 0.0 { continue }
                for j in 0..<6 {
                    c[i * 6 + j] += aik * b[k * 6 + j]
                }
            }
        }
        return c
    }

    private static func matMul6TransposeRight(_ a: [Double], _ b: [Double]) -> [Double] {
        var c = [Double](repeating: 0.0, count: 36)
        for i in 0..<6 {
            for j in 0..<6 {
                var sum = 0.0
                for k in 0..<6 {
                    sum += a[i * 6 + k] * b[j * 6 + k]
                }
                c[i * 6 + j] = sum
            }
        }
        return c
    }

    private static func symmetrize6(_ m: inout [Double]) {
        for i in 0..<6 {
            for j in (i + 1)..<6 {
                let avg = 0.5 * (m[i * 6 + j] + m[j * 6 + i])
                m[i * 6 + j] = avg
                m[j * 6 + i] = avg
            }
            m[i * 6 + i] = max(1e-9, m[i * 6 + i])
        }
    }

    private func compassToMathRadians(_ compassDeg: Double) -> Double {
        GeoMath.wrapRadians((90.0 - compassDeg) * .pi / 180.0)
    }

    private func mathRadiansToCompass(_ mathRad: Double) -> Double {
        let deg = (90.0 - mathRad * 180.0 / .pi).truncatingRemainder(dividingBy: 360.0)
        return deg >= 0.0 ? deg : deg + 360.0
    }
}
