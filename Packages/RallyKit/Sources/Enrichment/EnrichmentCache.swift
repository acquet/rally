import CoreGeo
import Foundation

// MARK: - Layer Cache Protocol & TTL Policy

public protocol EnrichmentCacheStore: Sendable {
    func load<T: Codable & Sendable>(_ type: T.Type, forKey key: String, now: Date) async -> T?
    func save<T: Codable & Sendable>(_ value: T, forKey key: String, ttlSeconds: TimeInterval, now: Date) async
    func removeAll() async
}

private struct CacheEnvelope<T: Codable & Sendable>: Codable, Sendable {
    let expiresAt: Date
    let payload: T
}

/// Deterministic cache key builder scoped by provider layer and route geometry hash.
public enum EnrichmentCacheKey {
    public static func make(layer: String, coordinates: [GeoCoordinate], extraTag: String = "") -> String {
        // Quantize coordinates to ~10 m (1e-4 deg) so minor GPS jitter still hits cache
        var sig = "\(layer)|\(extraTag)|\(coordinates.count)"
        let strideStep = max(1, coordinates.count / 32)
        for i in stride(from: 0, to: coordinates.count, by: strideStep) {
            let latQ = Int((coordinates[i].latitude * 1e4).rounded())
            let lonQ = Int((coordinates[i].longitude * 1e4).rounded())
            sig += "|\(latQ),\(lonQ)"
        }
        if let last = coordinates.last {
            sig += "|\(Int((last.latitude * 1e4).rounded())),\(Int((last.longitude * 1e4).rounded()))"
        }
        return "\(layer)_\(PureSHA256.hexDigest(of: Data(sig.utf8)).prefix(24))"
    }
}

/// Actor-isolated in-memory cache (fast, ideal for tests and active session reuse).
public actor InMemoryEnrichmentCache: EnrichmentCacheStore {
    private var entries: [String: (expiresAt: Date, data: Data)] = [:]
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    public func load<T: Codable & Sendable>(_ type: T.Type, forKey key: String, now: Date = Date()) async -> T? {
        guard let entry = entries[key] else { return nil }
        if entry.expiresAt < now {
            entries.removeValue(forKey: key)
            return nil
        }
        return try? decoder.decode(T.self, from: entry.data)
    }

    public func save<T: Codable & Sendable>(
        _ value: T,
        forKey key: String,
        ttlSeconds: TimeInterval,
        now: Date = Date()
    ) async {
        guard ttlSeconds > 0, let data = try? encoder.encode(value) else { return }
        entries[key] = (now.addingTimeInterval(ttlSeconds), data)
    }

    public func removeAll() async {
        entries.removeAll()
    }
}

/// Actor-isolated disk cache storing per-layer JSON payloads with TTL expiration
/// to avoid hammering public Overpass / IGN / Open-Meteo APIs.
public actor DiskEnrichmentCache: EnrichmentCacheStore {
    private let directoryURL: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(directoryURL: URL) {
        self.directoryURL = directoryURL
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    public func load<T: Codable & Sendable>(_ type: T.Type, forKey key: String, now: Date = Date()) async -> T? {
        let url = fileURL(forKey: key)
        guard let data = try? Data(contentsOf: url),
              let envelope = try? decoder.decode(CacheEnvelope<T>.self, from: data) else {
            return nil
        }
        if envelope.expiresAt < now {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return envelope.payload
    }

    public func save<T: Codable & Sendable>(
        _ value: T,
        forKey key: String,
        ttlSeconds: TimeInterval,
        now: Date = Date()
    ) async {
        guard ttlSeconds > 0 else { return }
        let fm = FileManager.default
        if !fm.fileExists(atPath: directoryURL.path) {
            try? fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        }
        let envelope = CacheEnvelope(expiresAt: now.addingTimeInterval(ttlSeconds), payload: value)
        guard let data = try? encoder.encode(envelope) else { return }
        try? data.write(to: fileURL(forKey: key), options: .atomic)
    }

    public func removeAll() async {
        try? FileManager.default.removeItem(at: directoryURL)
    }

    private func fileURL(forKey key: String) -> URL {
        let safeKey = key.replacingOccurrences(of: "/", with: "_")
        return directoryURL.appendingPathComponent("\(safeKey).json")
    }
}
