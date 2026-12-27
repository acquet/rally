import CoreGeo
import Foundation

/// Fully `Codable` snapshot of an active navigation session persisted to disk so the app
/// automatically restores the itinerary and progress even if iOS evicts it from RAM in the background.
public struct ActiveNavigationSnapshot: Codable, Sendable {
    public var destinationStop: RoutePlanStop
    public var activePackage: EnrichedRoutePackage
    public var routeLabel: String
    public var estimatedTotalDurationSeconds: Double
    public var sinuosityDegPerKm: Double
    public var isSmallRoadsChoice: Bool
    public var currentDistanceS: Double
    public var isSimulatedDrive: Bool
    public var preferSmallRoads: Bool
    public var tripMaxSpeedMPS: Double
    public var tripSpeedSumMPS: Double
    public var tripSpeedSampleCount: Int
    public var savedAt: Date

    public init(
        destinationStop: RoutePlanStop,
        activePackage: EnrichedRoutePackage,
        routeLabel: String,
        estimatedTotalDurationSeconds: Double,
        sinuosityDegPerKm: Double,
        isSmallRoadsChoice: Bool,
        currentDistanceS: Double,
        isSimulatedDrive: Bool,
        preferSmallRoads: Bool,
        tripMaxSpeedMPS: Double,
        tripSpeedSumMPS: Double,
        tripSpeedSampleCount: Int,
        savedAt: Date = Date()
    ) {
        self.destinationStop = destinationStop
        self.activePackage = activePackage
        self.routeLabel = routeLabel
        self.estimatedTotalDurationSeconds = estimatedTotalDurationSeconds
        self.sinuosityDegPerKm = sinuosityDegPerKm
        self.isSmallRoadsChoice = isSmallRoadsChoice
        self.currentDistanceS = currentDistanceS
        self.isSimulatedDrive = isSimulatedDrive
        self.preferSmallRoads = preferSmallRoads
        self.tripMaxSpeedMPS = tripMaxSpeedMPS
        self.tripSpeedSumMPS = tripSpeedSumMPS
        self.tripSpeedSampleCount = tripSpeedSampleCount
        self.savedAt = savedAt
    }
}

/// Lightweight atomic persistence store in `Application Support/RallyCopilot/active_nav_session.json`.
public final class NavigationSessionStore: Sendable {
    private let fileURL: URL
    private let ioQueue = DispatchQueue(label: "com.rallycopilot.navsession.io", qos: .utility)

    public init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("RallyCopilot", isDirectory: true)
        self.fileURL = dir.appendingPathComponent("active_nav_session.json")
    }

    public func saveAsync(_ snapshot: ActiveNavigationSnapshot) {
        let url = fileURL
        let dir = url.deletingLastPathComponent()
        ioQueue.async {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(snapshot)
                try data.write(to: url, options: .atomic)
            } catch {
                // Non-fatal; active navigation continues in memory.
            }
        }
    }

    public func save(_ snapshot: ActiveNavigationSnapshot) {
        let url = fileURL
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)
            try data.write(to: url, options: .atomic)
        } catch {
            // Non-fatal; active navigation continues in memory.
        }
    }

    public func loadValid(maxAgeSeconds: TimeInterval = 6.0 * 3600.0) -> ActiveNavigationSnapshot? {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL) else {
            return nil
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let snapshot = try? decoder.decode(ActiveNavigationSnapshot.self, from: data) else {
            return nil
        }
        guard Date().timeIntervalSince(snapshot.savedAt) <= maxAgeSeconds else {
            clear()
            return nil
        }
        return snapshot
    }

    public func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
