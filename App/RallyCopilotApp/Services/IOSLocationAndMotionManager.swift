import CoreGeo
import CoreLocation
import CoreMotion
import Foundation
import SensorFusion

// MARK: - Non-Isolated Background Fusion Worker (Zero 50 Hz @MainActor Task Spam)

private struct FusionOutputSnapshot: Sendable {
    let fused: FusedVehicleState
    let calibrationStatus: CalibrationStatus
    let horizontalAccuracyMeters: Double?
    let gpsFixRateHz: Double
    let latencySeconds: Double
    let rejectedOutlierCount: Int
    let lateralG: Double
    let longitudinalG: Double
    let isReducedAccuracy: Bool
    let calibratedIMUAccel: Vector3D?
    let imuTimestamp: Date?
}

private final class FusionEngineWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.rallycopilot.fusion", qos: .userInteractive)
    private var calibrator = PhoneToVehicleCalibrator()
    private var ekf = VehicleEKF()

    private var smoothedUserAccel = Vector3D.zero
    private var latestCompassHeadingDegrees: Double?
    private var lastPublishedHeadingDegrees: Double = -999.0
    private var hasLockedDrivingCourse = false
    private var trackingStartedAt: Date?
    private var lastValidGPSTimestamp: Date?
    private var lastGoodGPSTimestamp: Date?
    private var lastCourseRef: (coord: GeoCoordinate, timestamp: Date)?
    private var lastPublishTime: Date = .distantPast
    private var lastIMUPublishTime: Date = .distantPast

    private var latestHorizontalAccuracyMeters: Double?
    private var gpsFixRateHz: Double = 0.0
    private var latestLatencySeconds: Double = 0.0
    private var rejectedOutlierCount: Int = 0
    private var latestLateralG: Double = 0.0
    private var latestLongitudinalG: Double = 0.0
    private var isReducedAccuracy: Bool = false

    private let onPublish: @Sendable (FusionOutputSnapshot) -> Void

    init(onPublish: @escaping @Sendable (FusionOutputSnapshot) -> Void) {
        self.onPublish = onPublish
    }

    func markTrackingStarted() {
        queue.async {
            if self.trackingStartedAt == nil {
                self.trackingStartedAt = Date()
            }
        }
    }

    func setReducedAccuracy(_ reduced: Bool) {
        queue.async {
            self.isReducedAccuracy = reduced
        }
    }

    func recalibrateMount() {
        queue.async {
            self.calibrator.reset()
            self.hasLockedDrivingCourse = false
            self.latestLateralG = 0.0
            self.latestLongitudinalG = 0.0
        }
    }

    func ingestHeading(_ heading: Double) {
        queue.async {
            self.latestCompassHeadingDegrees = heading
            let now = Date()
            var dHdg = (heading - self.lastPublishedHeadingDegrees).truncatingRemainder(dividingBy: 360.0)
            if dHdg > 180.0 { dHdg -= 360.0 }
            if dHdg < -180.0 { dHdg += 360.0 }
            guard !self.hasLockedDrivingCourse,
                  now.timeIntervalSince(self.lastPublishTime) >= 0.25,
                  abs(dHdg) >= 1.5,
                  var state = self.ekf.currentState(at: now),
                  state.speedMPS < 2.0 else { return }
            state.headingDegrees = heading
            self.lastPublishTime = now
            self.lastPublishedHeadingDegrees = heading
            self.onPublish(self.makeSnapshot(fused: state, imuAccel: nil, imuTimestamp: nil))
        }
    }

    func ingestIMU(_ sample: IMUSample) {
        queue.async {
            self.smoothedUserAccel = self.smoothedUserAccel * 0.65 + sample.userAccelerationMPS2 * 0.35
            let currentSpeed = self.ekf.currentState(at: sample.timestamp)?.speedMPS ?? 0.0
            self.calibrator.ingest(imu: sample, isVehicleStationary: currentSpeed < 0.8)

            let calState = self.calibrator.status.state
            let vAccel = self.calibrator.toVehicleFrame(sample.userAccelerationMPS2)
            let vGyro = self.calibrator.toVehicleFrame(sample.rotationRateRadS)

            let ekfAccel: Vector3D = (calState == .calibrated) ? vAccel : .zero
            let ekfYawRate: Double = (calState == .calibrated || calState == .gravityOnly) ? vGyro.z : 0.0
            self.ekf.predict(vehicleAccelMPS2: ekfAccel, vehicleYawRateRadS: ekfYawRate, timestamp: sample.timestamp)

            let g = 9.80665
            if calState == .calibrated {
                self.latestLongitudinalG = self.latestLongitudinalG * 0.78 + (vAccel.x / g) * 0.22
                self.latestLateralG = self.latestLateralG * 0.78 + (vAccel.y / g) * 0.22
            } else {
                self.latestLongitudinalG *= 0.85
                self.latestLateralG *= 0.85
            }

            let now = Date()
            // Adaptive publish cadence: 10 Hz while moving, 2 Hz when stationary (saves CPU & SwiftUI churn)
            let isMoving = currentSpeed >= 1.0
            let minInterval = isMoving ? 0.10 : 0.50
            guard now.timeIntervalSince(self.lastPublishTime) >= minInterval else { return }

            if var fused = self.ekf.latencyCompensatedState(at: now, maxLeadSeconds: 0.16)
                ?? self.ekf.currentState(at: sample.timestamp) {
                if !self.hasLockedDrivingCourse, fused.speedMPS < 2.0, let compass = self.latestCompassHeadingDegrees {
                    fused.headingDegrees = compass
                }
                self.lastPublishTime = now
                self.lastPublishedHeadingDegrees = fused.headingDegrees
                let forwardIMU = isMoving && now.timeIntervalSince(self.lastIMUPublishTime) >= 0.10
                if forwardIMU { self.lastIMUPublishTime = now }
                self.onPublish(self.makeSnapshot(
                    fused: fused,
                    imuAccel: forwardIMU ? vAccel : nil,
                    imuTimestamp: forwardIMU ? sample.timestamp : nil
                ))
            }
        }
    }

    func ingestOBDSpeed(speedMPS: Double, timestamp: Date) {
        queue.async {
            self.ekf.updateOBDSpeed(speedMPS: speedMPS, timestamp: timestamp)
        }
    }

    func ingestGPS(_ incomingFix: GPSFix) {
        queue.async {
            var fix = incomingFix
            if !self.ekf.isInitialized,
               fix.horizontalAccuracyMeters > 50.0,
               let started = self.trackingStartedAt,
               Date().timeIntervalSince(started) < 3.0 {
                self.rejectedOutlierCount += 1
                return
            }
            if self.ekf.isInitialized {
                let hadRecentGoodFix = self.lastGoodGPSTimestamp.map { fix.timestamp.timeIntervalSince($0) <= 10.0 } ?? false
                let maxAllowedAccuracy = hadRecentGoodFix ? 35.0 : 45.0
                if fix.horizontalAccuracyMeters > maxAllowedAccuracy {
                    self.rejectedOutlierCount += 1
                    return
                }
            }

            if fix.courseDegrees < 0, fix.horizontalAccuracyMeters <= 15.0 {
                if let ref = self.lastCourseRef {
                    let dt = fix.timestamp.timeIntervalSince(ref.timestamp)
                    if dt >= 0.3 && dt <= 4.0 {
                        let proj = LocalENUProjection(origin: ref.coord)
                        let enu = proj.toENU(fix.coordinate)
                        let dist = hypot(enu.east, enu.north)
                        if dist >= 4.0 && dist <= 45.0 {
                            let synthesized = GeoMath.compassHeadingDegrees(eastDelta: enu.east, northDelta: enu.north)
                            fix.courseDegrees = synthesized
                            fix.courseAccuracyDegrees = 18.0
                            self.lastCourseRef = (fix.coordinate, fix.timestamp)
                        }
                    } else if dt > 4.0 {
                        self.lastCourseRef = (fix.coordinate, fix.timestamp)
                    }
                } else {
                    self.lastCourseRef = (fix.coordinate, fix.timestamp)
                }
            } else if fix.horizontalAccuracyMeters <= 15.0 {
                self.lastCourseRef = (fix.coordinate, fix.timestamp)
            }

            let now = Date()
            if let prevTs = self.lastValidGPSTimestamp {
                let dt = fix.timestamp.timeIntervalSince(prevTs)
                if dt > 0.02 && dt < 5.0 {
                    let instHz = 1.0 / dt
                    self.gpsFixRateHz = self.gpsFixRateHz == 0.0 ? instHz : (self.gpsFixRateHz * 0.7 + instHz * 0.3)
                }
            }
            self.lastValidGPSTimestamp = fix.timestamp
            if fix.horizontalAccuracyMeters <= 15.0 {
                self.lastGoodGPSTimestamp = fix.timestamp
            }
            self.latestLatencySeconds = max(0.0, now.timeIntervalSince(fix.timestamp))
            self.latestHorizontalAccuracyMeters = fix.horizontalAccuracyMeters

            if fix.isSpeedValid {
                self.calibrator.ingestLongitudinalObservation(
                    gpsSpeedMPS: fix.speedMPS,
                    timestamp: fix.timestamp,
                    imuUserAccelMPS2: self.smoothedUserAccel
                )
            }
            if fix.isCourseValid && fix.speedMPS >= 2.5 {
                self.hasLockedDrivingCourse = true
            }
            self.ekf.update(gps: fix)

            if var fused = self.ekf.latencyCompensatedState(at: now, maxLeadSeconds: 0.16)
                ?? self.ekf.currentState(at: fix.timestamp) {
                if !self.hasLockedDrivingCourse, fused.speedMPS < 2.0, let compass = self.latestCompassHeadingDegrees {
                    fused.headingDegrees = compass
                }
                self.lastPublishTime = now
                self.onPublish(self.makeSnapshot(fused: fused, imuAccel: nil, imuTimestamp: nil))
            }
        }
    }

    private func makeSnapshot(
        fused: FusedVehicleState,
        imuAccel: Vector3D?,
        imuTimestamp: Date?
    ) -> FusionOutputSnapshot {
        FusionOutputSnapshot(
            fused: fused,
            calibrationStatus: calibrator.status,
            horizontalAccuracyMeters: latestHorizontalAccuracyMeters,
            gpsFixRateHz: gpsFixRateHz,
            latencySeconds: latestLatencySeconds,
            rejectedOutlierCount: rejectedOutlierCount,
            lateralG: latestLateralG,
            longitudinalG: latestLongitudinalG,
            isReducedAccuracy: isReducedAccuracy,
            calibratedIMUAccel: imuAccel,
            imuTimestamp: imuTimestamp
        )
    }
}

// MARK: - Non-Isolated CoreMotion Pump (Direct Background Queue Delivery)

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

// MARK: - High-Precision iOS Location + Heading + 50 Hz Background IMU EKF Manager

@MainActor
public final class IOSLocationAndMotionManager: NSObject, CLLocationManagerDelegate {
    private let locationManager = CLLocationManager()
    private let motionPump = CoreMotionPump()
    private var fusionWorker: FusionEngineWorker!

    private var isRunning = false
    private var isPassiveTracking = false
    private var isBackgroundKeepAliveActive = false
    private var backgroundActivitySession: CLBackgroundActivitySession?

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

        self.fusionWorker = FusionEngineWorker { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.latestState = snapshot.fused
                self.calibrationStatus = snapshot.calibrationStatus
                self.latestHorizontalAccuracyMeters = snapshot.horizontalAccuracyMeters
                self.gpsFixRateHz = snapshot.gpsFixRateHz
                self.latestLatencySeconds = snapshot.latencySeconds
                self.rejectedOutlierCount = snapshot.rejectedOutlierCount
                self.latestLateralG = snapshot.lateralG
                self.latestLongitudinalG = snapshot.longitudinalG
                if let imu = snapshot.calibratedIMUAccel, let ts = snapshot.imuTimestamp {
                    self.onHighRateCalibratedIMU?(imu, ts)
                }
                self.onStateUpdate?(snapshot.fused, snapshot.calibrationStatus)
            }
        }
        fusionWorker.setReducedAccuracy(isReducedAccuracy)
    }

    public func requestPermissions() {
        locationManager.requestWhenInUseAuthorization()
    }

    public func requestAlwaysAuthorization() {
        locationManager.requestAlwaysAuthorization()
    }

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

    public func startPassiveTracking() {
        isPassiveTracking = true
        fusionWorker.markTrackingStarted()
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
        fusionWorker.markTrackingStarted()

        if authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        }
        requestFullAccuracyIfNeeded()
        ensureBackgroundNavigationActive()

        let worker = fusionWorker!
        motionPump.start { sample in
            worker.ingestIMU(sample)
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
        fusionWorker.recalibrateMount()
        latestLateralG = 0.0
        latestLongitudinalG = 0.0
        calibrationStatus = CalibrationStatus(
            state: .uncalibrated,
            qualityScore: 0.0,
            mountStabilityScore: 1.0,
            rotationMatrix: .identity
        )
    }

    public func ingestExternalGPSFix(_ fix: GPSFix) {
        fusionWorker.ingestGPS(fix)
    }

    public func ingestOBDSpeed(speedMPS: Double, timestamp: Date) {
        fusionWorker.ingestOBDSpeed(speedMPS: speedMPS, timestamp: timestamp)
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

    // MARK: - CLLocationManagerDelegate (Swift 6 nonisolated)

    public nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        let reduced = (manager.accuracyAuthorization == .reducedAccuracy)
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.authorizationStatus = status
            self.isReducedAccuracy = reduced
            self.fusionWorker.setReducedAccuracy(reduced)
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
            self?.fusionWorker.ingestHeading(heading)
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let fresh = locations.filter { loc in
            loc.horizontalAccuracy > 0.0 && abs(loc.timestamp.timeIntervalSinceNow) <= 3.0
        }
        guard let loc = fresh.last else { return }

        let fix = GPSFix(
            coordinate: GeoCoordinate(
                latitude: loc.coordinate.latitude,
                longitude: loc.coordinate.longitude,
                altitude: loc.verticalAccuracy >= 0 ? loc.altitude : nil
            ),
            horizontalAccuracyMeters: loc.horizontalAccuracy,
            speedMPS: loc.speed,
            speedAccuracyMPS: loc.speedAccuracy >= 0 ? loc.speedAccuracy : 0.6,
            courseDegrees: loc.course,
            courseAccuracyDegrees: loc.courseAccuracy >= 0 ? loc.courseAccuracy : 10.0,
            timestamp: loc.timestamp,
            source: .internalCoreLocation
        )
        Task { @MainActor [weak self] in
            self?.fusionWorker.ingestGPS(fix)
        }
    }

    public nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Non-fatal; CoreLocation retries automatically as satellites acquire lock.
    }
}
