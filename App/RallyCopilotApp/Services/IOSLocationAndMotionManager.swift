import CoreGeo
import CoreLocation
import CoreMotion
import Foundation
import SensorFusion

// MARK: - Non-Isolated CoreMotion Pump (Eliminates Swift 6 @MainActor Queue Assertion Crash)

/// Dedicated non-`@MainActor` wrapper around `CMMotionManager`.
/// Because `CMDeviceMotionHandler` executes on a background `OperationQueue`, declaring the
/// closure inside a non-isolated type prevents Swift 6 from inserting an implicit
/// `dispatch_assert_queue(main)` check that crashes on real iOS devices.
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

// MARK: - iOS Location + IMU Sensor Fusion Manager

/// Bridges iOS `CLLocationManager` (automotive navigation + background location) and
/// 50 Hz `CoreMotionPump` into `PhoneToVehicleCalibrator` + `VehicleEKF`.
@MainActor
public final class IOSLocationAndMotionManager: NSObject, CLLocationManagerDelegate {
    private let locationManager = CLLocationManager()
    private let motionPump = CoreMotionPump()

    private var calibrator = PhoneToVehicleCalibrator()
    private var ekf = VehicleEKF()
    private var latestRawUserAccel = Vector3D.zero
    private var isRunning = false
    private var imuPublishCounter = 0

    public var onStateUpdate: (@MainActor (FusedVehicleState, CalibrationStatus) -> Void)?
    public var onHighRateCalibratedIMU: (@MainActor (Vector3D, Date) -> Void)?
    public var onAuthorizationChange: (@MainActor (CLAuthorizationStatus) -> Void)?

    public private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined
    public private(set) var latestState: FusedVehicleState?
    public private(set) var latestHorizontalAccuracyMeters: Double?
    public private(set) var calibrationStatus: CalibrationStatus = CalibrationStatus(
        state: .uncalibrated,
        qualityScore: 0.0,
        mountStabilityScore: 1.0,
        rotationMatrix: .identity
    )

    public override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.activityType = .automotiveNavigation
        locationManager.distanceFilter = kCLDistanceFilterNone
        locationManager.pausesLocationUpdatesAutomatically = false
        authorizationStatus = locationManager.authorizationStatus
    }

    public func requestPermissions() {
        locationManager.requestWhenInUseAuthorization()
    }

    /// Requests a single GPS fix for map "Center on Me" even when not actively driving.
    public func requestOneShotLocation() {
        if authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        }
        if authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse {
            locationManager.requestLocation()
        }
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true

        if authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        }
        configureBackgroundLocationSafely()
        locationManager.startUpdatingLocation()

        motionPump.start { [weak self] sample in
            Task { @MainActor [weak self] in
                self?.handleIMUSample(sample)
            }
        }
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        locationManager.stopUpdatingLocation()
        motionPump.stop()
    }

    public func recalibrateMount() {
        calibrator.reset()
        calibrationStatus = calibrator.status
    }

    private func configureBackgroundLocationSafely() {
        guard authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse else {
            return
        }
        let bgModes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        if bgModes.contains("location") {
            locationManager.allowsBackgroundLocationUpdates = true
            locationManager.showsBackgroundLocationIndicator = true
        }
    }

    private func handleIMUSample(_ sample: IMUSample) {
        guard isRunning else { return }
        latestRawUserAccel = sample.userAccelerationMPS2
        let isStationary = (latestState?.speedMPS ?? 0.0) < 0.8
        calibrator.ingest(imu: sample, isVehicleStationary: isStationary)

        let vAccel = calibrator.toVehicleFrame(sample.userAccelerationMPS2)
        let vGyro = calibrator.toVehicleFrame(sample.rotationRateRadS)
        ekf.predict(vehicleAccelMPS2: vAccel, vehicleYawRateRadS: vGyro.z, timestamp: sample.timestamp)

        // Forward 50 Hz calibrated acceleration to RecceIMU road-shock detector
        onHighRateCalibratedIMU?(vAccel, sample.timestamp)

        // Publish UI/pipeline snapshots at ~10 Hz (every 5th 50 Hz tick)
        imuPublishCounter += 1
        if imuPublishCounter >= 5 {
            imuPublishCounter = 0
            calibrationStatus = calibrator.status
            if let fused = ekf.currentState(at: sample.timestamp) {
                latestState = fused
                onStateUpdate?(fused, calibrationStatus)
            }
        }
    }

    // MARK: - CLLocationManagerDelegate (Swift 6 nonisolated -> MainActor)

    public nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.authorizationStatus = status
            if self.isRunning {
                self.configureBackgroundLocationSafely()
                if status == .authorizedAlways || status == .authorizedWhenInUse {
                    self.locationManager.startUpdatingLocation()
                }
            }
            self.onAuthorizationChange?(status)
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        let fix = GPSFix(
            coordinate: GeoCoordinate(
                latitude: loc.coordinate.latitude,
                longitude: loc.coordinate.longitude,
                altitude: loc.verticalAccuracy >= 0 ? loc.altitude : nil
            ),
            horizontalAccuracyMeters: loc.horizontalAccuracy,
            speedMPS: max(0.0, loc.speed),
            speedAccuracyMPS: loc.speedAccuracy >= 0 ? loc.speedAccuracy : 0.8,
            courseDegrees: loc.course,
            courseAccuracyDegrees: loc.courseAccuracy >= 0 ? loc.courseAccuracy : 12.0,
            timestamp: loc.timestamp,
            source: .internalCoreLocation
        )
        Task { @MainActor [weak self] in
            self?.handleGPSFix(fix)
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Non-fatal: CoreLocation can briefly fail indoors or before satellite lock; never crash.
    }

    private func handleGPSFix(_ fix: GPSFix) {
        latestHorizontalAccuracyMeters = fix.horizontalAccuracyMeters > 0 ? fix.horizontalAccuracyMeters : nil
        if fix.isSpeedValid {
            calibrator.ingestLongitudinalObservation(
                gpsSpeedMPS: fix.speedMPS,
                timestamp: fix.timestamp,
                imuUserAccelMPS2: latestRawUserAccel
            )
        }
        ekf.update(gps: fix)
        calibrationStatus = calibrator.status
        if let fused = ekf.currentState(at: fix.timestamp) {
            latestState = fused
            onStateUpdate?(fused, calibrationStatus)
        }
    }
}
