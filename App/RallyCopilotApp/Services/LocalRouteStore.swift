import CoreGeo
import Foundation

/// Offline persistence store in `Documents/RallyCopilot/` storing named `RallyProject` bundles
/// (pre-downloaded Mode 2 routes + project custom waypoints + segments + runs + recce hazards)
/// and optional always-active global waypoints.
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

    private var projectsDirectory: URL {
        baseDirectory.appendingPathComponent("Projects", isDirectory: true)
    }

    private var globalWaypointsURL: URL {
        baseDirectory.appendingPathComponent("global_waypoints.json")
    }

    private func ensureDirectories() {
        let fm = FileManager.default
        try? fm.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: projectsDirectory, withIntermediateDirectories: true)
    }

    // MARK: - Named Rally Projects

    public func saveProject(_ project: RallyProject) {
        ensureDirectories()
        let url = projectsDirectory.appendingPathComponent("\(project.id.uuidString).rallyproject.json")
        guard let data = try? encoder.encode(project) else { return }
        try? data.write(to: url, options: .atomic)
    }

    public func loadProjects() -> [RallyProject] {
        ensureDirectories()
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: projectsDirectory,
            includingPropertiesForKeys: nil
        ) else { return [] }

        var list: [RallyProject] = []
        for url in files where url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url),
               let project = try? decoder.decode(RallyProject.self, from: data) {
                list.append(project)
            }
        }
        return list.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func deleteProject(id: UUID) {
        let url = projectsDirectory.appendingPathComponent("\(id.uuidString).rallyproject.json")
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - Always-Active Global Waypoints (Optional)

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
}
