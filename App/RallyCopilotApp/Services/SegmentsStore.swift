import CoreGeo
import CoreTransferable
import Foundation
import Telemetry
import UniformTypeIdentifiers

// MARK: - Timed Segment Bundle & Shareable Payload

public struct TimedSegmentBundle: Codable, Hashable, Sendable, Identifiable {
    public var segment: Segment
    public var runs: [SegmentRun]
    public var polylineCoordinates: [GeoCoordinate]
    public var startMode: SegmentStartMode

    public var id: UUID { segment.id }

    public init(
        segment: Segment,
        runs: [SegmentRun] = [],
        polylineCoordinates: [GeoCoordinate] = [],
        startMode: SegmentStartMode = .flyingStart
    ) {
        self.segment = segment
        self.runs = runs
        self.polylineCoordinates = polylineCoordinates
        self.startMode = startMode
    }

    public var stats: SegmentStatsSummary {
        SegmentTimerEngine.summarize(runs: runs, splitCount: segment.splitGates.count)
    }

    public var personalBestRun: SegmentRun? {
        guard let pbId = stats.personalBestRunId else { return nil }
        return runs.first(where: { $0.id == pbId })
    }
}

public struct ShareableSegmentPayload: Codable, Hashable, Sendable {
    public var schemaVersion: Int
    public var segment: Segment
    public var polylineCoordinates: [GeoCoordinate]
    public var startMode: SegmentStartMode
    public var sharedReferenceRun: SegmentRun?
    public var exportedAt: Date

    public init(
        schemaVersion: Int = 1,
        segment: Segment,
        polylineCoordinates: [GeoCoordinate],
        startMode: SegmentStartMode = .flyingStart,
        sharedReferenceRun: SegmentRun? = nil,
        exportedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.segment = segment
        self.polylineCoordinates = polylineCoordinates
        self.startMode = startMode
        self.sharedReferenceRun = sharedReferenceRun
        self.exportedAt = exportedAt
    }
}

public struct ShareableSegmentDocument: Transferable, Sendable {
    public let data: Data
    public let suggestedFilename: String

    public init(data: Data, suggestedFilename: String) {
        self.data = data
        self.suggestedFilename = suggestedFilename
    }

    public static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { doc in
            doc.data
        }
        .suggestedFileName { doc in
            doc.suggestedFilename
        }
    }
}

// MARK: - Atomic JSON Disk Store

public final class SegmentsStore: @unchecked Sendable {
    private let directoryURL: URL
    private let ioQueue = DispatchQueue(label: "com.rallycopilot.segments.io", qos: .utility)
    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()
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
            .appendingPathComponent("Segments", isDirectory: true)
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    }

    public func loadAll() -> [TimedSegmentBundle] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var bundles: [TimedSegmentBundle] = []
        for url in files where url.pathExtension == "json" {
            if let data = try? Data(contentsOf: url),
               let bundle = try? decoder.decode(TimedSegmentBundle.self, from: data) {
                bundles.append(bundle)
            }
        }
        return bundles.sorted { $0.segment.createdAt > $1.segment.createdAt }
    }

    public func save(_ bundle: TimedSegmentBundle) {
        let dir = directoryURL
        let fileURL = dir.appendingPathComponent("\(bundle.segment.id.uuidString).json")
        ioQueue.async {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(bundle) else { return }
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

    public func encodeShareDocument(for bundle: TimedSegmentBundle, includePBRun: Bool = true) -> ShareableSegmentDocument? {
        let payload = ShareableSegmentPayload(
            segment: bundle.segment,
            polylineCoordinates: bundle.polylineCoordinates,
            startMode: bundle.startMode,
            sharedReferenceRun: includePBRun ? bundle.personalBestRun : nil
        )
        guard let data = try? encoder.encode(payload) else { return nil }
        let safeName = bundle.segment.name
            .lowercased()
            .replacingOccurrences(of: " ", with: "_")
            .filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        let filename = (safeName.isEmpty ? "segment" : safeName) + ".rallysegment.json"
        return ShareableSegmentDocument(data: data, suggestedFilename: filename)
    }

    public func decodeImportedPayload(from data: Data) throws -> TimedSegmentBundle {
        let payload = try decoder.decode(ShareableSegmentPayload.self, from: data)
        var newSegment = payload.segment
        // Assign fresh ID only if needed? Keeping new ID prevents overwriting user's local copy accidentally.
        newSegment.id = UUID()
        var importedRuns: [SegmentRun] = []
        if var refRun = payload.sharedReferenceRun {
            refRun.id = UUID()
            refRun.segmentId = newSegment.id
            importedRuns.append(refRun)
        }
        return TimedSegmentBundle(
            segment: newSegment,
            runs: importedRuns,
            polylineCoordinates: payload.polylineCoordinates,
            startMode: payload.startMode
        )
    }
}
