import CoreGeo
import Foundation
import PaceNoteEngine
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Injectable HTTP Client Abstraction

public struct HTTPRequest: Hashable, Sendable {
    public var url: URL
    public var method: String
    public var headers: [String: String]
    public var body: Data?
    public var timeoutSeconds: TimeInterval

    public init(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeoutSeconds: TimeInterval = 12.0
    ) {
        self.url = url
        self.method = method
        self.headers = headers
        self.body = body
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct HTTPResponse: Hashable, Sendable {
    public var statusCode: Int
    public var headers: [String: String]
    public var body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    public var isSuccess: Bool { (200..<300).contains(statusCode) }
}

public enum HTTPClientError: Error, Sendable, Equatable {
    case nonHTTPResponse
    case httpStatus(Int)
    case transport(String)
}

public protocol HTTPClient: Sendable {
    func send(_ request: HTTPRequest) async throws -> HTTPResponse
}

/// Default `URLSession`-backed HTTP client (`URLSession` is thread-safe across Apple & Swift Foundation).
public final class URLSessionHTTPClient: HTTPClient, @unchecked Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        urlRequest.timeoutInterval = request.timeoutSeconds
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }

        do {
            let (data, response) = try await session.data(for: urlRequest)
            guard let http = response as? HTTPURLResponse else {
                throw HTTPClientError.nonHTTPResponse
            }
            var responseHeaders: [String: String] = [:]
            for (k, v) in http.allHeaderFields {
                responseHeaders[String(describing: k)] = String(describing: v)
            }
            return HTTPResponse(statusCode: http.statusCode, headers: responseHeaders, body: data)
        } catch let error as HTTPClientError {
            throw error
        } catch {
            throw HTTPClientError.transport(error.localizedDescription)
        }
    }
}

// MARK: - DAG Progress Reporting

public enum EnrichmentStageName: String, Codable, Hashable, Sendable, CaseIterable {
    case geometryPrep
    case osmAttributes
    case elevation
    case weatherAndSolar
    case streetVision
    case recceHistory
    case paceNoteMath
    case lineOfSight3D
    case hazardFusion
    case packaging
}

public enum EnrichmentStageState: String, Codable, Hashable, Sendable {
    case pending
    case running
    case completed
    case fallback
    case skipped
    case failed
}

public struct EnrichmentProgressEvent: Hashable, Sendable {
    public var stage: EnrichmentStageName
    public var state: EnrichmentStageState
    /// Overall pipeline progress estimate in [0, 1].
    public var overallProgress: Double
    public var message: String
    public var timestamp: Date

    public init(
        stage: EnrichmentStageName,
        state: EnrichmentStageState,
        overallProgress: Double,
        message: String,
        timestamp: Date = Date()
    ) {
        self.stage = stage
        self.state = state
        self.overallProgress = min(1.0, max(0.0, overallProgress))
        self.message = message
        self.timestamp = timestamp
    }
}

// MARK: - Provider Result Contracts

public struct SampleRoadAttributes: Codable, Hashable, Sendable {
    public var surface: SurfaceType
    public var widthMeters: Double?
    public var lanes: Int?
    public var maxSpeedKmh: Double?
    public var isBridge: Bool
    public var isTunnel: Bool
    public var isForestShaded: Bool
    public var isLit: Bool?

    public init(
        surface: SurfaceType = .asphalt,
        widthMeters: Double? = nil,
        lanes: Int? = nil,
        maxSpeedKmh: Double? = nil,
        isBridge: Bool = false,
        isTunnel: Bool = false,
        isForestShaded: Bool = false,
        isLit: Bool? = nil
    ) {
        self.surface = surface
        self.widthMeters = widthMeters
        self.lanes = lanes
        self.maxSpeedKmh = maxSpeedKmh
        self.isBridge = isBridge
        self.isTunnel = isTunnel
        self.isForestShaded = isForestShaded
        self.isLit = isLit
    }
}

public struct OSMEnrichmentResult: Codable, Hashable, Sendable {
    /// Per-coordinate attributes aligned 1:1 with query coordinates.
    public var sampleAttributes: [SampleRoadAttributes]
    public var hazards: [Hazard]
    public var status: SourceStatus

    public init(
        sampleAttributes: [SampleRoadAttributes],
        hazards: [Hazard],
        status: SourceStatus
    ) {
        self.sampleAttributes = sampleAttributes
        self.hazards = hazards
        self.status = status
    }
}

public struct ElevationEnrichmentResult: Codable, Hashable, Sendable {
    /// Ground terrain elevation (MNT) per query coordinate (meters MSL). Nil entry = gap.
    public var groundElevations: [Double?]
    /// Optional Digital Surface Model (DSM/MNS = ground + canopy/buildings) for 3D Line-of-Sight.
    public var surfaceElevations: [Double?]?
    /// Optional transverse cross-slope in radians (only when high-density LiDAR is available).
    public var crossSlopes: [Double?]?
    public var quality: ElevationSourceQuality
    public var provenance: Provenance
    public var status: SourceStatus

    public init(
        groundElevations: [Double?],
        surfaceElevations: [Double?]? = nil,
        crossSlopes: [Double?]? = nil,
        quality: ElevationSourceQuality,
        provenance: Provenance,
        status: SourceStatus
    ) {
        self.groundElevations = groundElevations
        self.surfaceElevations = surfaceElevations
        self.crossSlopes = crossSlopes
        self.quality = quality
        self.provenance = provenance
        self.status = status
    }
}

public struct WeatherSummary: Codable, Hashable, Sendable {
    public var temperatureCelsius: Double
    public var recentPrecipitationMM: Double
    public var currentRainMMPerHour: Double
    public var windSpeedKmh: Double
    public var observedAt: Date

    public init(
        temperatureCelsius: Double,
        recentPrecipitationMM: Double,
        currentRainMMPerHour: Double,
        windSpeedKmh: Double,
        observedAt: Date
    ) {
        self.temperatureCelsius = temperatureCelsius
        self.recentPrecipitationMM = recentPrecipitationMM
        self.currentRainMMPerHour = currentRainMMPerHour
        self.windSpeedKmh = windSpeedKmh
        self.observedAt = observedAt
    }
}

public struct ContextEnrichmentResult: Codable, Hashable, Sendable {
    public var weather: WeatherSummary?
    /// Per-sample shade factor in [0, 1] (0 = open sun, 1 = deep shade).
    public var shadeFactors: [Double]
    public var hazards: [Hazard]
    public var statuses: [SourceStatus]

    public init(
        weather: WeatherSummary?,
        shadeFactors: [Double],
        hazards: [Hazard],
        statuses: [SourceStatus]
    ) {
        self.weather = weather
        self.shadeFactors = shadeFactors
        self.hazards = hazards
        self.statuses = statuses
    }
}

public struct VisionEnrichmentResult: Codable, Hashable, Sendable {
    public var hazards: [Hazard]
    public var framesAnalyzed: Int
    public var staleFramesRejected: Int
    public var status: SourceStatus

    public init(
        hazards: [Hazard],
        framesAnalyzed: Int = 0,
        staleFramesRejected: Int = 0,
        status: SourceStatus
    ) {
        self.hazards = hazards
        self.framesAnalyzed = framesAnalyzed
        self.staleFramesRejected = staleFramesRejected
        self.status = status
    }
}

// MARK: - Pluggable Data Provider Protocols

public protocol OSMDataProvider: Sendable {
    func enrich(coordinates: [GeoCoordinate], distancesS: [Double]) async -> OSMEnrichmentResult
}

public protocol ElevationDataProvider: Sendable {
    var sourceKind: DataSourceKind { get }
    func fetchElevations(for coordinates: [GeoCoordinate]) async -> ElevationEnrichmentResult
}

public protocol ContextDataProvider: Sendable {
    func enrich(
        samples: [RoadSample],
        forestShadedFlags: [Bool],
        plannedDriveDate: Date
    ) async -> ContextEnrichmentResult
}

public protocol VisionHazardProvider: Sendable {
    func analyze(
        coordinates: [GeoCoordinate],
        distancesS: [Double],
        referenceDate: Date
    ) async -> VisionEnrichmentResult
}

public protocol RecceHazardProvider: Sendable {
    func fetchHazards(near coordinates: [GeoCoordinate], distancesS: [Double]) async -> (hazards: [Hazard], status: SourceStatus)
}
