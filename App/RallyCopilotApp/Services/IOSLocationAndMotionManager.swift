import CoreGeo
import CoreLocation
import CoreMotion
import Foundation
import SensorFusion

// MARK: - Non-Isolated CoreMotion Pump (Zero Swift 6 @MainActor Queue Crash)

private final class CoreMotionPump: @unchecked Sendable {
    private let motionManager = CMMotionManager()
    private let motionQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.rallycopilot.imu"
        q.qualityOfService = .userInteractive
        q.maxConcurrentOperationCount = 1
        return q
    }()

    func start(onSample: @escaping @Sendable (IMUSample) -> Void) {
        guard motionManager.isDeviceMotionAvailable else { return }
        if motionManager.isDeviceMotionActive {
            motionManager.stopDeviceMotionUpdates()
        }
        motionManager.deviceMotionUpdateInterval = 1.0 / 50.0 // 50 Hz
        motionManager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: motionQueue) { motion, _ in
            guard let motion else { return }
            let g = 9.80665
            let sample = IMUSample(
                timestamp: Date(),
                gravityG: Vector3D(x: motion.gravity.x, y: motion.gravity.y, z: motion.gravity.z),
                userAccelerationMPS2: Vector3D(
                    x: motion.userAcceleration.x * g,
                    y: motion.userAcceleration.y * g,
                    z: motion.userAcceleration.z * g
                ),
                rotationRateRadS: Vector3D(
                    x: motion.rotationRate.x,
                    y: motion.rotationRate.y,
                    z: motion.rotationRate.z
                )
            )
            onSample(sample)
        }
    }

    func stop() {
        if motionManager.isDeviceMotionActive {
            motionManager.stopDeviceMotionUpdates()
        }
    }
}

// MARK: - High-Precision iOS Location + Heading + 50 Hz IMU EKF Manager

/// Bridges iOS `CLLocationManager` (`BestForNavigation`, magnetometer heading when slow,
/// stale-fix & cell-tower outlier rejection, Full Accuracy request) and 50 Hz `CoreMotionPump`
/// into `PhoneToVehicleCalibrator` + `VehicleEKF`, publishing smooth 20 Hz updates.
@MainActor
public final class IOSLocationAndMotionManager: NSObject, CLLocationManagerDelegate {
    private let locationManager = CLLocationManager()
    private let motionPump = CoreMotionPump()

    private var calibrator = PhoneToVehicleCalibrator()
    private var ekf = VehicleEKF()
    private var latestRawUserAccel = Vector3D.zero
    private var smoothedUserAccel = Vector3D.zero
    private var latestCompassHeadingDegrees: Double?
    private var hasLockedDrivingCourse = false
    private var trackingStartedAt: Date?
    private var lastValidGPSTimestamp: Date?
    private var lastGoodGPSTimestamp: Date?
    private var lastCourseRef: (coord: GeoCoordinate, timestamp: Date)?
    private var isRunning = false
    private var isPassiveTracking = false
    private var isBackgroundKeepAliveActive = false
    private var backgroundActivitySession: CLBackgroundActivitySession?
    private var imuPublishCounter = 0

    public var onStateUpdate: (@MainActor (FusedVehicleState, CalibrationStatus) -> Void)?
    public var onHighRateCalibratedIMU: (@MainActor (Vector3D, Date) -> Void)?
    public var onAuthorizationChange: (@MainActor (CLAuthorizationStatus) -> Void)?

    public private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined
    public private(set) var isReducedAccuracy: Bool = false
    public private(set) var latestState: FusedVehicleState?
    public private(set) var latestHorizontalAccuracyMeters: Double?
    public private(set) var gpsFixRateHz: Double = 0.0
    public private(set) var latestLatencySeconds: Double = 0.0
    public private(set) var rejectedOutlierCount: Int = 0
    public private(set) var latestLateralG: Double = 0.0
    public private(set) var latestLongitudinalG: Double = 0.0
    public private(set) var calibrationStatus: CalibrationStatus = CalibrationStatus(
        state: .uncalibrated,
        qualityScore: 0.0,
        mountStabilityScore: 1.0,
        rotationMatrix: .identity
    )

    public var accuracyStatusLabel: String {
        switch authorizationStatus {
        case .denied, .restricted: return "GPS refusé"
        case .notDetermined: return "En attente"
        default:
            return isReducedAccuracy ? "Précision réduite" : "Position exacte"
        }
    }

    public override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.activityType = .automotiveNavigation
        locationManager.distanceFilter = kCLDistanceFilterNone
        locationManager.headingFilter = 1.0
        locationManager.pausesLocationUpdatesAutomatically = false
        authorizationStatus = locationManager.authorizationStatus
        isReducedAccuracy = (locationManager.accuracyAuthorization == .reducedAccuracy)
    }

    public func requestPermissions() {
        locationManager.requestWhenInUseAuthorization()
    }

    /// Requests optional "Always" authorization so background navigation works without relying solely on the temporary pill.
    public func requestAlwaysAuthorization() {
        locationManager.requestAlwaysAuthorization()
    }

    /// Prompts iOS for temporary Full Accuracy ("Position exacte") if the user had Reduced Accuracy on.
    public func requestFullAccuracyIfNeeded() {
        guard locationManager.accuracyAuthorization == .reducedAccuracy else { return }
        locationManager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: "RallyNavigation")
    }

    public func requestOneShotLocation() {
        if authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        }
        if authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse {
            locationManager.requestLocation()
        }
    }

    /// Starts lightweight foreground GPS & compass tracking (no 50 Hz IMU, no background mode)
    /// so the map continuously tracks the user's live position, heading, and speed while idle.
    public func startPassiveTracking() {
        isPassiveTracking = true
        if trackingStartedAt == nil { trackingStartedAt = Date() }
        if authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        }
        if authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse {
            locationManager.startUpdatingLocation()
            if CLLocationManager.headingAvailable() {
                locationManager.startUpdatingHeading()
            }
        }
    }

    public func stopPassiveTracking() {
        isPassiveTracking = false
        if !isRunning {
            locationManager.stopUpdatingLocation()
            locationManager.stopUpdatingHeading()
        }
    }

    /// Ensures iOS keeps the app & audio co-driver alive in the background and when the screen is locked
    /// using `CLBackgroundActivitySession` (iOS 17+) alongside `allowsBackgroundLocationUpdates`.
    public func ensureBackgroundNavigationActive() {
        isBackgroundKeepAliveActive = true
        if backgroundActivitySession == nil {
            backgroundActivitySession = CLBackgroundActivitySession()
        }
        configureBackgroundLocationSafely()
        if authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse {
            locationManager.startUpdatingLocation()
            if CLLocationManager.headingAvailable() {
                locationManager.startUpdatingHeading()
            }
        }
    }

    /// Explicitly ends background tracking allowance when navigation stops.
    public func stopBackgroundNavigation() {
        isBackgroundKeepAliveActive = false
        backgroundActivitySession?.invalidate()
        backgroundActivitySession = nil
        let bgModes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        if bgModes.contains("location") {
            locationManager.allowsBackgroundLocationUpdates = false
            locationManager.showsBackgroundLocationIndicator = false
        }
    }

    /// Keeps simulation mode alive in background / lock-screen without spinning up the 50 Hz IMU pump.
    public func startSimulationKeepAlive() {
        isRunning = false
        motionPump.stop()
        if authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        }
        ensureBackgroundNavigationActive()
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        if trackingStartedAt == nil { trackingStartedAt = Date() }

        if authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        }
        requestFullAccuracyIfNeeded()
        ensureBackgroundNavigationActive()

        motionPump.start { [weak self] sample in
            Task { @MainActor [weak self] in
                self?.handleIMUSample(sample)
            }
        }
    }

    public func stop() {
        isRunning = false
        motionPump.stop()
        stopBackgroundNavigation()
        if !isPassiveTracking {
            locationManager.stopUpdatingLocation()
            locationManager.stopUpdatingHeading()
        }
    }

    public func recalibrateMount() {
        calibrator.reset()
        hasLockedDrivingCourse = false
        calibrationStatus = calibrator.status
    }

    /// Allows an external 10–25 Hz Bluetooth LE GPS receiver (RaceBox / u-blox) to feed the EKF directly.
    public func ingestExternalGPSFix(_ fix: GPSFix) {
        handleGPSFix(fix)
    }

    private func configureBackgroundLocationSafely() {
        guard authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse else {
            return
        }
        let bgModes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        if bgModes.contains("location") {
            locationManager.allowsBackgroundLocationUpdates = true
            locationManager.showsBackgroundLocationIndicator = true
            locationManager.pausesLocationUpdatesAutomatically = false
        }
    }

    private func handleIMUSample(_ sample: IMUSample) {
        guard isRunning else { return }
        latestRawUserAccel = sample.userAccelerationMPS2
        // 3-sample EMA smooths road-bump spikes before longitudinal axis calibration
        smoothedUserAccel = smoothedUserAccel * 0.65 + sample.userAccelerationMPS2 * 0.35
        let isStationary = (latestState?.speedMPS ?? 0.0) < 0.8
        calibrator.ingest(imu: sample, isVehicleStationary: isStationary)

        let calState = calibrator.status.state
        let vAccel = calibrator.toVehicleFrame(sample.userAccelerationMPS2)
        let vGyro = calibrator.toVehicleFrame(sample.rotationRateRadS)

        // Gate uncalibrated phone axes so they never corrupt EKF velocity/position
        let ekfAccel: Vector3D = (calState == .calibrated) ? vAccel : .zero
        let ekfYawRate: Double = (calState == .calibrated || calState == .gravityOnly) ? vGyro.z : 0.0
        ekf.predict(vehicleAccelMPS2: ekfAccel, vehicleYawRateRadS: ekfYawRate, timestamp: sample.timestamp)

        // Smooth calibrated vehicle-frame G-forces for HUD G-meter (X = forward, Y = left)
        let g = 9.80665
        if calState == .calibrated {
            latestLongitudinalG = latestLongitudinalG * 0.78 + (vAccel.x / g) * 0.22
            latestLateralG = latestLateralG * 0.78 + (vAccel.y / g) * 0.22
        } else {
            latestLongitudinalG *= 0.85
            latestLateralG *= 0.85
        }

        onHighRateCalibratedIMU?(vAccel, sample.timestamp)

        // Publish smooth 20 Hz latency-compensated pose updates for crisp 3D map animation
        imuPublishCounter += 1
        if imuPublishCounter >= 3 {
            imuPublishCounter = 0
            calibrationStatus = calibrator.status
            let now = Date()
            if var fused = ekf.latencyCompensatedState(at: now, maxLeadSeconds: 0.16) ?? ekf.currentState(at: sample.timestamp) {
                if !hasLockedDrivingCourse, fused.speedMPS < 2.0, let compass = latestCompassHeadingDegrees {
                    fused.headingDegrees = compass
                }
                latestState = fused
                onStateUpdate?(fused, calibrationStatus)
            }
        }
    }

    // MARK: - CLLocationManagerDelegate (Swift 6 nonisolated -> MainActor)

    public nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        let reduced = (manager.accuracyAuthorization == .reducedAccuracy)
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.authorizationStatus = status
            self.isReducedAccuracy = reduced
            if self.isRunning || self.isBackgroundKeepAliveActive {
                self.ensureBackgroundNavigationActive()
            } else if self.isPassiveTracking,
                      (status == .authorizedAlways || status == .authorizedWhenInUse) {
                self.locationManager.startUpdatingLocation()
                if CLLocationManager.headingAvailable() {
                    self.locationManager.startUpdatingHeading()
                }
            }
            self.onAuthorizationChange?(status)
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let heading = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        guard heading >= 0 else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.latestCompassHeadingDegrees = heading
            if !self.hasLockedDrivingCourse, var state = self.latestState, state.speedMPS < 2.0 {
                state.headingDegrees = heading
                self.latestState = state
                self.onStateUpdate?(state, self.calibrationStatus)
            }
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        // Filter out stale cached fixes (> 3.5 s old) and invalid horizontal accuracy
        let fresh = locations.filter { loc in
            loc.horizontalAccuracy > 0.0 && abs(loc.timestamp.timeIntervalSinceNow) <= 3.5
        }
        guard let loc = fresh.last ?? locations.last else { return }
        guard loc.horizontalAccuracy > 0.0 else { return }

        let fix = GPSFix(
            coordinate: GeoCoordinate(
                latitude: loc.coordinate.latitude,
                longitude: loc.coordinate.longitude,
                altitude: loc.verticalAccuracy >= 0 ? loc.altitude : nil
            ),
            horizontalAccuracyMeters: loc.horizontalAccuracy,
            // Keep raw loc.speed so negative invalid values (-1) are NOT clamped to fake 0 m/s stops!
            speedMPS: loc.speed,
            speedAccuracyMPS: loc.speedAccuracy >= 0 ? loc.speedAccuracy : 0.6,
            courseDegrees: loc.course,
            courseAccuracyDegrees: loc.courseAccuracy >= 0 ? loc.courseAccuracy : 10.0,
            timestamp: loc.timestamp,
            source: .internalCoreLocation
        )
        Task { @MainActor [weak self] in
            self?.handleGPSFix(fix)
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Non-fatal; CoreLocation retries automatically as satellites acquire lock.
    }

    private func handleGPSFix(_ incomingFix: GPSFix) {
        var fix = incomingFix
        // Cold-start guard: during first 3 s before lock, reject coarse cell-tower fixes (> 50 m)
        if !ekf.isInitialized,
           fix.horizontalAccuracyMeters > 50.0,
           let started = trackingStartedAt,
           Date().timeIntervalSince(started) < 3.0 {
            rejectedOutlierCount += 1
            return
        }
        // Once initialized with a good fix, ignore multipath/cell jumps > 35 m while we had a good fix (<= 15 m)
        // in the last 10 s; keep a 45 m allowance after longer blackouts so tunnel recovery stays snappy.
        if ekf.isInitialized {
            let hadRecentGoodFix = lastGoodGPSTimestamp.map { fix.timestamp.timeIntervalSince($0) <= 10.0 } ?? false
            let maxAllowedAccuracy = hadRecentGoodFix ? 35.0 : 45.0
            if fix.horizontalAccuracyMeters > maxAllowedAccuracy {
                rejectedOutlierCount += 1
                return
            }
        }

        // Synthesize course from displacement when CoreLocation leaves course invalid (-1) at low-speed starts
        if fix.courseDegrees < 0, fix.horizontalAccuracyMeters <= 15.0 {
            if let ref = lastCourseRef {
                let dt = fix.timestamp.timeIntervalSince(ref.timestamp)
                if dt >= 0.3 && dt <= 4.0 {
                    let proj = LocalENUProjection(origin: ref.coord)
                    let enu = proj.toENU(fix.coordinate)
                    let dist = hypot(enu.east, enu.north)
                    if dist >= 4.0 && dist <= 45.0 {
                        let synthesized = GeoMath.compassHeadingDegrees(eastDelta: enu.east, northDelta: enu.north)
                        fix.courseDegrees = synthesized
                        fix.courseAccuracyDegrees = 18.0
                        lastCourseRef = (fix.coordinate, fix.timestamp)
                    }
                } else if dt > 4.0 {
                    lastCourseRef = (fix.coordinate, fix.timestamp)
                }
            } else {
                lastCourseRef = (fix.coordinate, fix.timestamp)
            }
        } else if fix.horizontalAccuracyMeters <= 15.0 {
            lastCourseRef = (fix.coordinate, fix.timestamp)
        }

        let now = Date()
        if let prevTs = lastValidGPSTimestamp {
            let dt = fix.timestamp.timeIntervalSince(prevTs)
            if dt > 0.02 && dt < 5.0 {
                let instHz = 1.0 / dt
                gpsFixRateHz = gpsFixRateHz == 0.0 ? instHz : (gpsFixRateHz * 0.7 + instHz * 0.3)
            }
        }
        lastValidGPSTimestamp = fix.timestamp
        if fix.horizontalAccuracyMeters <= 15.0 {
            lastGoodGPSTimestamp = fix.timestamp
        }
        latestLatencySeconds = max(0.0, now.timeIntervalSince(fix.timestamp))
        latestHorizontalAccuracyMeters = fix.horizontalAccuracyMeters

        if fix.isSpeedValid {
            calibrator.ingestLongitudinalObservation(
                gpsSpeedMPS: fix.speedMPS,
                timestamp: fix.timestamp,
                imuUserAccelMPS2: smoothedUserAccel
            )
        }
        if fix.isCourseValid && fix.speedMPS >= 2.5 {
            hasLockedDrivingCourse = true
        }
        ekf.update(gps: fix)
        calibrationStatus = calibrator.status
        if var fused = ekf.latencyCompensatedState(at: now, maxLeadSeconds: 0.16) ?? ekf.currentState(at: fix.timestamp) {
            if !hasLockedDrivingCourse, fused.speedMPS < 2.0, let compass = latestCompassHeadingDegrees {
                fused.headingDegrees = compass
            }
            latestState = fused
            onStateUpdate?(fused, calibrationStatus)
        }
    }
}
