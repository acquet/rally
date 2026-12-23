import CoreGeo
import CoreLocation
import CoreMotion
import Foundation
import SensorFusion

/// Bridges iOS `CLLocationManager` (1 Hz automotive navigation + background location) and
/// `CMMotionManager` (50 Hz `CMDeviceMotion`) into `PhoneToVehicleCalibrator` + `VehicleEKF`.
@MainActor
public final class IOSLocationAndMotionManager: NSObject, CLLocationManagerDelegate {
    private let locationManager = CLLocationManager()
    private let motionManager = CMMotionManager()
    private let motionQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.rallycopilot.imu"
        q.qualityOfService = .userInteractive
        q.maxConcurrentOperationCount = 1
        return q
    }()

    private var calibrator = PhoneToVehicleCalibrator()
    private var ekf = VehicleEKF()
    private var latestRawUserAccel = Vector3D.zero
    private var isRunning = false

    public var onStateUpdate: (@MainActor (FusedVehicleState, CalibrationStatus) -> Void)?
    public var onAuthorizationChange: (@MainActor (CLAuthorizationStatus) -> Void)?

    public private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined
    public private(set) var latestState: FusedVehicleState?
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

    public func start() {
        guard !isRunning else { return }
        isRunning = true

        if authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        }
        if authorizationStatus == .authorizedAlways || authorizationStatus == .authorizedWhenInUse {
            locationManager.allowsBackgroundLocationUpdates = true
            locationManager.showsBackgroundLocationIndicator = true
        }
        locationManager.startUpdatingLocation()
        startMotionUpdates()
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        locationManager.stopUpdatingLocation()
        motionManager.stopDeviceMotionUpdates()
    }

    public func recalibrateMount() {
        calibrator.reset()
        calibrationStatus = calibrator.status
    }

    private func startMotionUpdates() {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / 50.0 // 50 Hz
        motionManager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: motionQueue) { [weak self] motion, _ in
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
            Task { @MainActor [weak self] in
                self?.handleIMUSample(sample)
            }
        }
    }

    private var imuPublishCounter = 0

    private func handleIMUSample(_ sample: IMUSample) {
        latestRawUserAccel = sample.userAccelerationMPS2
        let isStationary = (latestState?.speedMPS ?? 0.0) < 0.8
        calibrator.ingest(imu: sample, isVehicleStationary: isStationary)

        let vAccel = calibrator.toVehicleFrame(sample.userAccelerationMPS2)
        let vGyro = calibrator.toVehicleFrame(sample.rotationRateRadS)
        ekf.predict(vehicleAccelMPS2: vAccel, vehicleYawRateRadS: vGyro.z, timestamp: sample.timestamp)

        // Publish UI/pipeline snapshots at ~10 Hz (every 5th 50 Hz tick) to protect battery & thermal budget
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
            if self.isRunning && (status == .authorizedAlways || status == .authorizedWhenInUse) {
                self.locationManager.allowsBackgroundLocationUpdates = true
                self.locationManager.showsBackgroundLocationIndicator = true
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

    private func handleGPSFix(_ fix: GPSFix) {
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
