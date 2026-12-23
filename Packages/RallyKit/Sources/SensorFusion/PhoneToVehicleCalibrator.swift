import Foundation

// MARK: - Phone-to-Vehicle Frame Calibration Status

public enum CalibrationState: String, Codable, Hashable, Sendable {
    case uncalibrated
    case gravityOnly
    case calibrated
    /// Triggered when gravity shifts significantly relative to calibrated Z-axis (phone moved/unmounted).
    case mountDisturbed
}

public struct CalibrationStatus: Codable, Hashable, Sendable {
    public var state: CalibrationState
    /// Quality score in [0, 1] combining gravity stability, longitudinal impulse count & mount steadiness.
    public var qualityScore: Double
    /// Estimated mount vibration/fixation quality score in [0, 1] (low = wobbly mount).
    public var mountStabilityScore: Double
    public var rotationMatrix: RotationMatrix3x3

    public init(
        state: CalibrationState,
        qualityScore: Double,
        mountStabilityScore: Double,
        rotationMatrix: RotationMatrix3x3
    ) {
        self.state = state
        self.qualityScore = min(1.0, max(0.0, qualityScore))
        self.mountStabilityScore = min(1.0, max(0.0, mountStabilityScore))
        self.rotationMatrix = rotationMatrix
    }
}

// MARK: - Automatic Phone -> Vehicle Rotation Estimator

/// Estimates `R_{phone -> car}` for any windshield/vent/portrait/landscape iPhone mount:
/// 1. Vehicle Up (+Z): opposite of low-pass filtered gravity vector (`-g / |g|`).
/// 2. Vehicle Forward (+X): accumulated from horizontal components of crisp acceleration/braking
///    events sign-aligned with GPS speed derivative `dv/dt`.
/// 3. Vehicle Left (+Y): exact orthonormal cross product `Z x X`.
/// Also monitors continuous gravity drift to detect mount detachment or accidental phone rotation.
public struct PhoneToVehicleCalibrator: Sendable {
    private var gravitySum: Vector3D = .zero
    private var gravityCount: Int = 0
    private var calibratedZ: Vector3D = Vector3D(x: 0, y: 0, z: 1)

    private var forwardSum: Vector3D = .zero
    private var forwardSamples: Int = 0
    private var calibratedX: Vector3D = Vector3D(x: 1, y: 0, z: 0)
    private var calibratedY: Vector3D = Vector3D(x: 0, y: 1, z: 0)

    private var lastGPSSpeedMPS: Double?
    private var lastGPSTimestamp: Date?
    private var highFreqAccelEnergy: Double = 0.0
    private var disturbanceFrames: Int = 0
    private var state: CalibrationState = .uncalibrated

    public init() {}

    /// Resets calibration (e.g. user tapped "Recalibrer" after adjusting phone mount).
    public mutating func reset() {
        gravitySum = .zero
        gravityCount = 0
        forwardSum = .zero
        forwardSamples = 0
        lastGPSSpeedMPS = nil
        lastGPSTimestamp = nil
        highFreqAccelEnergy = 0.0
        disturbanceFrames = 0
        state = .uncalibrated
    }

    public var status: CalibrationStatus {
        let zQuality = min(1.0, Double(gravityCount) / 40.0)
        let xQuality = min(1.0, Double(forwardSamples) / 15.0)
        let quality: Double
        switch state {
        case .uncalibrated: quality = 0.0
        case .gravityOnly: quality = 0.40 * zQuality
        case .calibrated: quality = 0.40 * zQuality + 0.60 * xQuality
        case .mountDisturbed: quality = 0.15
        }
        let stability = max(0.1, min(1.0, 1.0 - highFreqAccelEnergy * 0.08))
        return CalibrationStatus(
            state: state,
            qualityScore: quality,
            mountStabilityScore: stability,
            rotationMatrix: RotationMatrix3x3(rowX: calibratedX, rowY: calibratedY, rowZ: calibratedZ)
        )
    }

    /// Ingests an IMU sample (50–100 Hz) to refine Z-axis, monitor mount vibration, and detect phone rotation.
    public mutating func ingest(imu: IMUSample, isVehicleStationary: Bool = false) {
        let upCandidate = (-imu.gravityG).normalized()
        guard upCandidate.norm > 0.5 else { return }

        // Track high-frequency vibration energy when stationary to score mount fixation quality
        let accelMag = imu.userAccelerationMPS2.norm
        if isVehicleStationary {
            highFreqAccelEnergy = 0.95 * highFreqAccelEnergy + 0.05 * accelMag
        }

        // Before calibrated (or during early stationary window), accumulate gravity vector
        if state == .uncalibrated || state == .gravityOnly || (isVehicleStationary && gravityCount < 150) {
            gravitySum = gravitySum + upCandidate
            gravityCount += 1
            calibratedZ = gravitySum.normalized()
            if state == .uncalibrated && gravityCount >= 10 {
                state = .gravityOnly
                recomputeOrthonormalBasisFromZOnly()
            }
            return
        }

        // Once calibrated, watch for sudden persistent mount tilt > 16° (cos 16° ≈ 0.961)
        let cosTilt = upCandidate.dot(calibratedZ)
        if cosTilt < 0.961 {
            disturbanceFrames += 1
            if disturbanceFrames >= 25 { // ~0.5 s persistent tilt at 50 Hz
                state = .mountDisturbed
            }
        } else {
            disturbanceFrames = max(0, disturbanceFrames - 1)
            // Slowly adapt Z-axis for subtle thermal/mount creep
            calibratedZ = (calibratedZ * 0.998 + upCandidate * 0.002).normalized()
            reorthonormalizeFrame()
        }
    }

    /// Feeds a GPS fix paired with the contemporaneous IMU linear acceleration to identify
    /// the longitudinal forward axis (+X) from real acceleration & braking events.
    public mutating func ingestLongitudinalObservation(
        gpsSpeedMPS: Double,
        timestamp: Date,
        imuUserAccelMPS2: Vector3D
    ) {
        defer {
            lastGPSSpeedMPS = gpsSpeedMPS
            lastGPSTimestamp = timestamp
        }
        guard gravityCount >= 10,
              let prevSpeed = lastGPSSpeedMPS,
              let prevTime = lastGPSTimestamp else { return }

        let dt = timestamp.timeIntervalSince(prevTime)
        guard dt >= 0.15 && dt <= 2.5 else { return }

        let gpsAccel = (gpsSpeedMPS - prevSpeed) / dt
        // Require a clean longitudinal acceleration or braking event (>= 1.2 m/s²)
        guard abs(gpsAccel) >= 1.2, gpsSpeedMPS >= 2.0 else { return }

        // Project IMU linear acceleration onto the horizontal plane orthogonal to Z
        let verticalComp = calibratedZ * imuUserAccelMPS2.dot(calibratedZ)
        let horizontalAccel = imuUserAccelMPS2 - verticalComp
        guard horizontalAccel.norm >= 1.0 else { return }

        // Align sign with GPS acceleration (braking gpsAccel < 0 flips vector to point FORWARD!)
        let forwardCandidate = (gpsAccel > 0.0 ? horizontalAccel : -horizontalAccel).normalized()
        let weight = min(4.0, abs(gpsAccel))

        // Reject outlier opposite to established forward direction once converged
        if forwardSamples >= 6 && forwardCandidate.dot(calibratedX) < 0.25 {
            return
        }

        forwardSum = forwardSum + forwardCandidate * weight
        forwardSamples += 1
        calibratedX = forwardSum.normalized()
        reorthonormalizeFrame()

        if forwardSamples >= 3 && state != .mountDisturbed {
            state = .calibrated
        }
    }

    /// Transforms a phone-frame vector (acceleration or gyro rate) into vehicle `(Forward, Left, Up)`.
    public func toVehicleFrame(_ phoneVector: Vector3D) -> Vector3D {
        RotationMatrix3x3(rowX: calibratedX, rowY: calibratedY, rowZ: calibratedZ).apply(to: phoneVector)
    }

    // MARK: - Orthonormal Basis Helpers

    private mutating func recomputeOrthonormalBasisFromZOnly() {
        let ref = abs(calibratedZ.x) < 0.9 ? Vector3D(x: 1, y: 0, z: 0) : Vector3D(x: 0, y: 1, z: 0)
        calibratedX = (ref - calibratedZ * ref.dot(calibratedZ)).normalized()
        calibratedY = calibratedZ.cross(calibratedX).normalized()
    }

    private mutating func reorthonormalizeFrame() {
        // Gram-Schmidt keeping Z exact and projecting X orthogonal to Z
        let xOrtho = (calibratedX - calibratedZ * calibratedX.dot(calibratedZ)).normalized()
        guard xOrtho.norm > 0.5 else {
            recomputeOrthonormalBasisFromZOnly()
            return
        }
        calibratedX = xOrtho
        calibratedY = calibratedZ.cross(calibratedX).normalized()
    }
}
