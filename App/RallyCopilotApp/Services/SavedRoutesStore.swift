import CoreGeo
import Enrichment
import Foundation

// MARK: - Saved / Pre-Enriched Offline Route Model

public struct SavedRallyRoute: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var notes: String
    public var createdAt: Date
    public var updatedAt: Date
    public var package: EnrichedRoutePackage
    public var report: EnrichmentCompletenessReport?
    public var speedLimitsKmh: [Int?]
    public var speedCameras: [SpeedCameraAlert]
    public var estimatedDurationSeconds: Double
    public var sinuosityDegPerKm: Double
    public var isEnrichedOffline: Bool
    public var lastEnrichedAt: Date?

    public init(
        id: UUID = UUID(),
        name: String,
        notes: String = "",
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        package: EnrichedRoutePackage,
        report: EnrichmentCompletenessReport? = nil,
        speedLimitsKmh: [Int?] = [],
        speedCameras: [SpeedCameraAlert] = [],
        estimatedDurationSeconds: Double,
        sinuosityDegPerKm: Double,
        isEnrichedOffline: Bool = false,
        lastEnrichedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.notes = notes
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.package = package
        self.report = report
        self.speedLimitsKmh = speedLimitsKmh
        self.speedCameras = speedCameras
        self.estimatedDurationSeconds = estimatedDurationSeconds
        self.sinuosityDegPerKm = sinuosityDegPerKm
        self.isEnrichedOffline = isEnrichedOffline
        self.lastEnrichedAt = lastEnrichedAt
    }

    public var cornersCount: Int { package.paceNotes.count }
    public var hazardsCount: Int { package.hazards.count }
    public var blindCornersCount: Int { package.paceNotes.filter { !$0.blindFlags.isEmpty }.count }
    public var bumpsCount: Int {
        package.hazards.filter { $0.type == .bump || $0.type == .speedBump || $0.type == .crest || $0.type == .dip || $0.type == .roughRoad }.count
    }

    public func statusForLayer(_ layer: String) -> SourceCompletenessState? {
        report?.statuses.first(where: { $0.layer.lowercased().contains(layer.lowercased()) })?.state
            ?? package.sourceStatuses.first(where: { $0.layer.lowercased().contains(layer.lowercased()) })?.state
    }
}

// MARK: - Atomic JSON Disk Store

public final class SavedRoutesStore: @unchecked Sendable {
    private let directoryURL: URL
    private let ioQueue = DispatchQueue(label: "com.rallycopilot.savedroutes.io", qos: .utility)
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.directoryURL = base
            .appendingPathComponent("RallyCopilot", isDirectory: true)
            .appendingPathComponent("SavedRoutes", isDirectory: true)
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    }

    public func loadAll() -> [SavedRallyRoute] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var routes: [SavedRallyRoute] = []
        for url in files where url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url),
               let route = try? decoder.decode(SavedRallyRoute.self, from: data) {
                routes.append(route)
            }
        }
        return routes.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func save(_ route: SavedRallyRoute) {
        let dir = directoryURL
        let fileURL = dir.appendingPathComponent("\(route.id.uuidString).json")
        ioQueue.async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(route) else { return }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: fileURL, options: [.atomic])
        }
    }

    public func delete(id: UUID) {
        let fileURL = directoryURL.appendingPathComponent("\(id.uuidString).json")
        ioQueue.async {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }
}
