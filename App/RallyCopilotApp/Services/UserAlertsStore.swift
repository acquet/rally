import CoreGeo
import Foundation

public enum UserAlertKind: String, Codable, Hashable, Sendable, CaseIterable {
    case radar
    case police
    case danger
    case bump
    case customCall

    public var titleFR: String {
        switch self {
        case .radar: return "Radar"
        case .police: return "Police / Contrôle"
        case .danger: return "Danger / Gravillons"
        case .bump: return "Bosse / Dos-d'âne"
        case .customCall: return "Note perso"
        }
    }

    public var systemImage: String {
        switch self {
        case .radar: return "camera.metering.center.weighted"
        case .police: return "shield.lefthalf.filled"
        case .danger: return "exclamationmark.triangle.fill"
        case .bump: return "road.lanes"
        case .customCall: return "megaphone.fill"
        }
    }

    public var defaultSpokenText: String {
        switch self {
        case .radar: return "Attention, zone radar signalée"
        case .police: return "Attention, contrôle de police signalé"
        case .danger: return "Attention danger sur la chaussée"
        case .bump: return "Attention dos-d'âne"
        case .customCall: return "Attention point signalé"
        }
    }
}

public struct UserMapAlert: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var kind: UserAlertKind
    public var coordinate: GeoCoordinate
    public var speedLimitKmh: Int?
    public var spokenText: String
    public var createdAt: Date
    public var snappedRouteS: Double?
    public var confirmationsCount: Int
    public var expiresAt: Date?

    public init(
        id: UUID = UUID(),
        kind: UserAlertKind,
        coordinate: GeoCoordinate,
        speedLimitKmh: Int? = nil,
        spokenText: String,
        createdAt: Date = Date(),
        snappedRouteS: Double? = nil,
        confirmationsCount: Int = 1,
        expiresAt: Date? = nil
    ) {
        self.id = id
        self.kind = kind
        self.coordinate = coordinate
        self.speedLimitKmh = speedLimitKmh
        self.spokenText = spokenText
        self.createdAt = createdAt
        self.snappedRouteS = snappedRouteS
        self.confirmationsCount = confirmationsCount
        if let expiresAt {
            self.expiresAt = expiresAt
        } else if kind == .police || kind == .danger {
            self.expiresAt = createdAt.addingTimeInterval(3600.0)
        } else {
            self.expiresAt = nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, coordinate, speedLimitKmh, spokenText, createdAt, snappedRouteS, confirmationsCount, expiresAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decode(UserAlertKind.self, forKey: .kind)
        coordinate = try c.decode(GeoCoordinate.self, forKey: .coordinate)
        speedLimitKmh = try c.decodeIfPresent(Int.self, forKey: .speedLimitKmh)
        spokenText = try c.decode(String.self, forKey: .spokenText)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        snappedRouteS = try c.decodeIfPresent(Double.self, forKey: .snappedRouteS)
        confirmationsCount = try c.decodeIfPresent(Int.self, forKey: .confirmationsCount) ?? 1
        expiresAt = try c.decodeIfPresent(Date.self, forKey: .expiresAt)
    }

    public var isExpired: Bool {
        guard let exp = expiresAt else { return false }
        return Date() > exp
    }
}

/// Atomic JSON persistence store for user-reported Waze alerts & custom vocal calls.
public final class UserAlertsStore: Sendable {
    private let fileURL: URL

    public init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("RallyCopilot", isDirectory: true)
        self.fileURL = dir.appendingPathComponent("user_alerts.json")
    }

    public func load() -> [UserMapAlert] {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let all = (try? decoder.decode([UserMapAlert].self, from: data)) ?? []
        return all.filter { !$0.isExpired }
    }

    public func save(_ alerts: [UserMapAlert]) {
        let dir = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(alerts)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Non-fatal; alerts remain in memory.
        }
    }

    public func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
