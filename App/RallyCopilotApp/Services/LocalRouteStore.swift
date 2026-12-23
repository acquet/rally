import CoreGeo
import Foundation

/// Lightweight JSON persistence store in `Documents/RallyCopilot/` for offline
/// `EnrichedRoutePackage` routes and global `CustomCallWaypoint` map pins.
public actor LocalRouteStore {
    private let baseDirectory: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.baseDirectory = docs.appendingPathComponent("RallyCopilot", isDirectory: true)

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted]
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    private func ensureDirectories() {
        let fm = FileManager.default
        try? fm.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: routesDirectory, withIntermediateDirectories: true)
    }

    private var routesDirectory: URL {
        baseDirectory.appendingPathComponent("Routes", isDirectory: true)
    }

    private var globalWaypointsURL: URL {
        baseDirectory.appendingPathComponent("global_waypoints.json")
    }

    // MARK: - Global Custom Waypoints (Active in Free Ride & All Drives)

    public func loadGlobalWaypoints() -> [CustomCallWaypoint] {
        guard let data = try? Data(contentsOf: globalWaypointsURL),
              let decoded = try? decoder.decode([CustomCallWaypoint].self, from: data) else {
            return []
        }
        return decoded
    }

    public func saveGlobalWaypoints(_ waypoints: [CustomCallWaypoint]) {
        ensureDirectories()
        guard let data = try? encoder.encode(waypoints) else { return }
        try? data.write(to: globalWaypointsURL, options: .atomic)
    }

    // MARK: - Offline Enriched Route Packages

    public func saveRoute(_ package: EnrichedRoutePackage) {
        ensureDirectories()
        let url = routesDirectory.appendingPathComponent("\(package.id.uuidString).rallyroute.json")
        guard let data = try? encoder.encode(package) else { return }
        try? data.write(to: url, options: .atomic)
    }

    public func loadSavedRoutes() -> [EnrichedRoutePackage] {
        ensureDirectories()
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: routesDirectory,
            includingPropertiesForKeys: nil
        ) else { return [] }

        var routes: [EnrichedRoutePackage] = []
        for url in files where url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url),
               let pkg = try? decoder.decode(EnrichedRoutePackage.self, from: data) {
                routes.append(pkg)
            }
        }
        return routes.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func deleteRoute(id: UUID) {
        let url = routesDirectory.appendingPathComponent("\(id.uuidString).rallyroute.json")
        try? FileManager.default.removeItem(at: url)
    }
}
