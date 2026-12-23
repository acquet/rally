import CoreGeo
import Foundation

// MARK: - IGN Géoplateforme Elevation Provider (France: LiDAR HD / RGE ALTI 1 m)

/// Queries IGN Géoplateforme Altimétrie REST API (`ign_rge_alti_wld` 1 m MNT and optional DSM/MNS)
/// in batched requests with caching and Licence Ouverte Etalab 2.0 attribution.
public struct IGNGeoplateformeElevationProvider: ElevationDataProvider, Sendable {
    public static let attribution = "IGN — Géoplateforme RGE ALTI / LiDAR HD (Licence Ouverte 2.0)"

    public let sourceKind: DataSourceKind
    public var endpointURL: URL
    public var resourceName: String
    public var chunkSize: Int
    public var httpClient: any HTTPClient
    public var cache: (any EnrichmentCacheStore)?
    public var cacheTTLSeconds: TimeInterval

    public init(
        sourceKind: DataSourceKind = .ignLidarHD,
        endpointURL: URL = URL(string: "https://data.geopf.fr/altimetrie/1.0/calcul/alti/rest/elevation.json")!,
        resourceName: String = "ign_rge_alti_wld",
        chunkSize: Int = 80,
        httpClient: any HTTPClient = URLSessionHTTPClient(),
        cache: (any EnrichmentCacheStore)? = nil,
        cacheTTLSeconds: TimeInterval = 30.0 * 86_400.0
    ) {
        self.sourceKind = sourceKind
        self.endpointURL = endpointURL
        self.resourceName = resourceName
        self.chunkSize = max(1, chunkSize)
        self.httpClient = httpClient
        self.cache = cache
        self.cacheTTLSeconds = cacheTTLSeconds
    }

    private struct IGNResponse: Decodable {
        let elevations: [Double]
    }

    public func fetchElevations(for coordinates: [GeoCoordinate]) async -> ElevationEnrichmentResult {
        guard !coordinates.isEmpty else {
            return emptyResult(count: 0, detail: "Aucune coordonnée")
        }

        let cacheKey = EnrichmentCacheKey.make(layer: "elev_ign_\(resourceName)", coordinates: coordinates)
        if let cached = await cache?.load(ElevationEnrichmentResult.self, forKey: cacheKey, now: Date()) {
            return cached
        }

        var values = [Double?](repeating: nil, count: coordinates.count)
        var validCount = 0

        for start in stride(from: 0, to: coordinates.count, by: chunkSize) {
            let end = min(coordinates.count, start + chunkSize)
            let slice = coordinates[start..<end]
            let lons = slice.map { String(format: "%.6f", $0.longitude) }.joined(separator: "|")
            let lats = slice.map { String(format: "%.6f", $0.latitude) }.joined(separator: "|")

            var comps = URLComponents(url: endpointURL, resolvingAgainstBaseURL: false)
            comps?.queryItems = [
                URLQueryItem(name: "lon", value: lons),
                URLQueryItem(name: "lat", value: lats),
                URLQueryItem(name: "resource", value: resourceName),
                URLQueryItem(name: "zonly", value: "true"),
            ]
            guard let url = comps?.url else { continue }

            do {
                let response = try await httpClient.send(HTTPRequest(url: url, timeoutSeconds: 10.0))
                guard response.isSuccess else { continue }
                let decoded = try JSONDecoder().decode(IGNResponse.self, from: response.body)
                for (offset, z) in decoded.elevations.enumerated() where start + offset < end {
                    // IGN returns -99999 when outside French territory coverage
                    if z > -500.0 && z < 9000.0 {
                        values[start + offset] = z
                        validCount += 1
                    }
                }
            } catch {
                continue
            }
        }

        let coverage = Double(validCount) / Double(coordinates.count)
        let state: SourceCompletenessState = coverage >= 0.95 ? .ok : (coverage > 0.0 ? .partial : .unavailable)
        let result = ElevationEnrichmentResult(
            groundElevations: values,
            quality: coverage > 0.0 ? .highResLidar : .none,
            provenance: Provenance(
                source: sourceKind,
                capturedAt: Date(),
                resolutionMeters: 1.0,
                confidence: 0.92,
                attribution: Self.attribution
            ),
            status: SourceStatus(
                layer: "elevation",
                primarySource: sourceKind,
                activeSource: coverage > 0.0 ? sourceKind : nil,
                state: state,
                coverageRatio: coverage,
                detail: coverage > 0.0
                    ? "IGN RGE ALTI / LiDAR HD : \(Int((coverage * 100).rounded())) % couvert"
                    : "Hors couverture IGN ou API inaccessible"
            )
        )

        if coverage > 0.0 {
            await cache?.save(result, forKey: cacheKey, ttlSeconds: cacheTTLSeconds, now: Date())
        }
        return result
    }

    private func emptyResult(count: Int, detail: String) -> ElevationEnrichmentResult {
        ElevationEnrichmentResult(
            groundElevations: [Double?](repeating: nil, count: count),
            quality: .none,
            provenance: Provenance(source: sourceKind, confidence: 0.0, attribution: Self.attribution),
            status: SourceStatus(
                layer: "elevation",
                primarySource: sourceKind,
                activeSource: nil,
                state: .unavailable,
                coverageRatio: 0.0,
                detail: detail
            )
        )
    }
}

// MARK: - Global Copernicus DEM Fallback Provider (Open-Meteo Elevation)

public struct CopernicusOpenElevationProvider: ElevationDataProvider, Sendable {
    public let sourceKind: DataSourceKind = .copernicusDEM
    public var endpointURL: URL
    public var chunkSize: Int
    public var httpClient: any HTTPClient
    public var cache: (any EnrichmentCacheStore)?

    public init(
        endpointURL: URL = URL(string: "https://api.open-meteo.com/v1/elevation")!,
        chunkSize: Int = 90,
        httpClient: any HTTPClient = URLSessionHTTPClient(),
        cache: (any EnrichmentCacheStore)? = nil
    ) {
        self.endpointURL = endpointURL
        self.chunkSize = max(1, chunkSize)
        self.httpClient = httpClient
        self.cache = cache
    }

    private struct OpenMeteoElevationResponse: Decodable {
        let elevation: [Double]
    }

    public func fetchElevations(for coordinates: [GeoCoordinate]) async -> ElevationEnrichmentResult {
        guard !coordinates.isEmpty else {
            return ElevationEnrichmentResult(
                groundElevations: [],
                quality: .none,
                provenance: Provenance(source: .copernicusDEM, confidence: 0.0),
                status: SourceStatus(layer: "elevation", primarySource: .copernicusDEM, state: .unavailable, coverageRatio: 0.0)
            )
        }

        let cacheKey = EnrichmentCacheKey.make(layer: "elev_copernicus", coordinates: coordinates)
        if let cached = await cache?.load(ElevationEnrichmentResult.self, forKey: cacheKey, now: Date()) {
            return cached
        }

        var values = [Double?](repeating: nil, count: coordinates.count)
        var validCount = 0

        for start in stride(from: 0, to: coordinates.count, by: chunkSize) {
            let end = min(coordinates.count, start + chunkSize)
            let slice = coordinates[start..<end]
            let lats = slice.map { String(format: "%.5f", $0.latitude) }.joined(separator: ",")
            let lons = slice.map { String(format: "%.5f", $0.longitude) }.joined(separator: ",")

            var comps = URLComponents(url: endpointURL, resolvingAgainstBaseURL: false)
            comps?.queryItems = [
                URLQueryItem(name: "latitude", value: lats),
                URLQueryItem(name: "longitude", value: lons),
            ]
            guard let url = comps?.url else { continue }

            do {
                let response = try await httpClient.send(HTTPRequest(url: url, timeoutSeconds: 8.0))
                guard response.isSuccess else { continue }
                let decoded = try JSONDecoder().decode(OpenMeteoElevationResponse.self, from: response.body)
                for (offset, z) in decoded.elevation.enumerated() where start + offset < end {
                    if z.isFinite && z > -500.0 && z < 9000.0 {
                        values[start + offset] = z
                        validCount += 1
                    }
                }
            } catch {
                continue
            }
        }

        let coverage = Double(validCount) / Double(coordinates.count)
        let result = ElevationEnrichmentResult(
            groundElevations: values,
            quality: coverage > 0.0 ? .coarseDEM : .none,
            provenance: Provenance(
                source: .copernicusDEM,
                capturedAt: Date(),
                resolutionMeters: 30.0,
                confidence: 0.72,
                attribution: "Copernicus DEM GLO-30 via Open-Meteo"
            ),
            status: SourceStatus(
                layer: "elevation",
                primarySource: .copernicusDEM,
                activeSource: coverage > 0.0 ? .copernicusDEM : nil,
                state: coverage >= 0.95 ? .ok : (coverage > 0.0 ? .partial : .unavailable),
                coverageRatio: coverage,
                detail: coverage > 0.0 ? "Copernicus DEM 30 m : \(Int((coverage * 100).rounded())) %" : "Indisponible"
            )
        )
        if coverage > 0.0 {
            await cache?.save(result, forKey: cacheKey, ttlSeconds: 30.0 * 86_400.0, now: Date())
        }
        return result
    }
}

// MARK: - Input GPX Fallback Elevation Provider

public struct GPXFallbackElevationProvider: ElevationDataProvider, Sendable {
    public let sourceKind: DataSourceKind = .gpxInput

    public init() {}

    public func fetchElevations(for coordinates: [GeoCoordinate]) async -> ElevationEnrichmentResult {
        let values = coordinates.map(\.altitude)
        let validCount = values.compactMap { $0 }.count
        let coverage = coordinates.isEmpty ? 0.0 : Double(validCount) / Double(coordinates.count)
        return ElevationEnrichmentResult(
            groundElevations: values,
            quality: coverage > 0.0 ? .mediumDEM : .none,
            provenance: Provenance(source: .gpxInput, confidence: 0.65),
            status: SourceStatus(
                layer: "elevation",
                primarySource: .gpxInput,
                activeSource: coverage > 0.0 ? .gpxInput : nil,
                state: coverage >= 0.9 ? .fallback : (coverage > 0 ? .partial : .unavailable),
                coverageRatio: coverage,
                detail: coverage > 0 ? "Altimétrie GPX d'entrée (\(Int((coverage * 100).rounded())) %)" : "Aucune altitude GPX"
            )
        )
    }
}

// MARK: - Cascading Multi-Resolution Elevation Provider

/// Queries elevation providers in descending resolution priority (e.g. IGN 1 m -> Copernicus 30 m -> GPX),
/// merging partial gaps seamlessly and producing an exact completeness status report.
public struct CascadingElevationProvider: ElevationDataProvider, Sendable {
    public var providers: [any ElevationDataProvider]

    public var sourceKind: DataSourceKind {
        providers.first?.sourceKind ?? .gpxInput
    }

    public init(providers: [any ElevationDataProvider]) {
        self.providers = providers
    }

    public func fetchElevations(for coordinates: [GeoCoordinate]) async -> ElevationEnrichmentResult {
        let n = coordinates.count
        guard n > 0, !providers.isEmpty else {
            return ElevationEnrichmentResult(
                groundElevations: [],
                quality: .none,
                provenance: Provenance(source: sourceKind, confidence: 0.0),
                status: SourceStatus(layer: "elevation", primarySource: sourceKind, state: .unavailable, coverageRatio: 0.0)
            )
        }

        var mergedGround = [Double?](repeating: nil, count: n)
        var mergedSurface: [Double?]?
        var mergedCross: [Double?]?

        var primaryCoverage = 0.0
        var primaryQuality: ElevationSourceQuality = .none
        var activeSource: DataSourceKind?
        var bestProvenance = Provenance(source: sourceKind, confidence: 0.0)
        var usedFallbacks: [String] = []

        for (tierIdx, provider) in providers.enumerated() {
            let missingIndices = (0..<n).filter { mergedGround[$0] == nil }
            if missingIndices.isEmpty { break }

            let queryCoords = tierIdx == 0 ? coordinates : missingIndices.map { coordinates[$0] }
            let res = await provider.fetchElevations(for: queryCoords)

            var filledThisTier = 0
            for (qIdx, targetIdx) in (tierIdx == 0 ? Array(0..<n) : missingIndices).enumerated() {
                if qIdx < res.groundElevations.count, let z = res.groundElevations[qIdx] {
                    mergedGround[targetIdx] = z
                    filledThisTier += 1
                }
                if let surf = res.surfaceElevations, qIdx < surf.count, let sz = surf[qIdx] {
                    if mergedSurface == nil { mergedSurface = [Double?](repeating: nil, count: n) }
                    mergedSurface?[targetIdx] = sz
                }
                if let cross = res.crossSlopes, qIdx < cross.count, let cs = cross[qIdx] {
                    if mergedCross == nil { mergedCross = [Double?](repeating: nil, count: n) }
                    mergedCross?[targetIdx] = cs
                }
            }

            if tierIdx == 0 {
                primaryCoverage = Double(filledThisTier) / Double(n)
                primaryQuality = res.quality
                if filledThisTier > 0 {
                    activeSource = provider.sourceKind
                    bestProvenance = res.provenance
                }
            } else if filledThisTier > 0 {
                usedFallbacks.append("\(provider.sourceKind.rawValue) (\(Int((Double(filledThisTier) / Double(n) * 100).rounded())) %)")
                if activeSource == nil {
                    activeSource = provider.sourceKind
                    primaryQuality = res.quality
                    bestProvenance = res.provenance
                }
            }
        }

        let totalFilled = mergedGround.compactMap { $0 }.count
        let totalCoverage = Double(totalFilled) / Double(n)

        let state: SourceCompletenessState
        let detail: String
        if primaryCoverage >= 0.95 {
            state = .ok
            detail = "\(sourceKind.rawValue) : \(Int((primaryCoverage * 100).rounded())) % couvert"
        } else if primaryCoverage > 0.0 {
            state = .partial
            let fb = usedFallbacks.isEmpty ? "aucun fallback" : "fallback " + usedFallbacks.joined(separator: ", ")
            detail = "\(sourceKind.rawValue) : \(Int((primaryCoverage * 100).rounded())) % couvert → \(fb)"
        } else if totalFilled > 0 {
            state = .fallback
            detail = "\(sourceKind.rawValue) indisponible → fallback " + usedFallbacks.joined(separator: ", ")
        } else {
            state = .unavailable
            detail = "Aucune source altimétrique disponible"
        }

        return ElevationEnrichmentResult(
            groundElevations: mergedGround,
            surfaceElevations: mergedSurface,
            crossSlopes: mergedCross,
            quality: primaryCoverage >= 0.85 ? primaryQuality : (totalFilled > 0 ? .mediumDEM : .none),
            provenance: bestProvenance,
            status: SourceStatus(
                layer: "elevation",
                primarySource: sourceKind,
                activeSource: activeSource,
                state: state,
                coverageRatio: totalCoverage,
                detail: detail
            )
        )
    }
}

// MARK: - 3D Line-of-Sight Visibility Raycaster (Blind Corners & Blind Crests)

public struct LineOfSightResult: Hashable, Sendable {
    /// Updated `RoadSample`s with `sightDistanceMeters` populated.
    public var samples: [RoadSample]
    /// Updated `PaceNote`s with `blindFlags` populated (`.blindEntry`, `.blindApex`, `.blindExit`, `.blindCrest`).
    public var paceNotes: [PaceNote]
    /// Standalone `.blindHazard` warnings where sight distance is critically shorter than stopping distance.
    public var blindHazards: [Hazard]

    public init(samples: [RoadSample], paceNotes: [PaceNote], blindHazards: [Hazard]) {
        self.samples = samples
        self.paceNotes = paceNotes
        self.blindHazards = blindHazards
    }
}

/// Performs 3D raycasting from driver eye height (`1.15 m`) toward oncoming road surface (`0.60 m`)
/// across terrain MNT + optional surface DSM/canopy heights to detect blind crests and blind corners.
public enum LineOfSightAnalyzer {
    public static func analyze(
        samples: [RoadSample],
        paceNotes: [PaceNote],
        speedProfile: [SpeedProfilePoint],
        dsmElevations: [Double?]? = nil,
        forestShadedFlags: [Bool] = [],
        eyeHeightMeters: Double = 1.15,
        targetHeightMeters: Double = 0.60,
        maxLookaheadMeters: Double = 220.0
    ) -> LineOfSightResult {
        let n = samples.count
        guard n >= 4 else {
            return LineOfSightResult(samples: samples, paceNotes: paceNotes, blindHazards: [])
        }

        // Effective blocking obstacle height along the centerline (DSM/MNS if available, else ground MNT)
        var obstacleZ = [Double](repeating: 0.0, count: n)
        for i in 0..<n {
            let ground = samples[i].elevation
            let dsm = (dsmElevations != nil && i < (dsmElevations?.count ?? 0)) ? dsmElevations?[i] : nil
            obstacleZ[i] = max(ground, dsm ?? ground)
        }

        var updatedSamples = samples
        var sightDistances = [Double](repeating: maxLookaheadMeters, count: n)

        // 1. Cast 3D vertical/longitudinal visibility ray from each road sample forward
        for i in 0..<(n - 1) {
            let s0 = samples[i].s
            let zEye = samples[i].elevation + eyeHeightMeters
            var visibleDistance = 0.0

            for j in (i + 1)..<n {
                let dsTotal = samples[j].s - s0
                if dsTotal > maxLookaheadMeters {
                    visibleDistance = maxLookaheadMeters
                    break
                }
                let zTarget = samples[j].elevation + targetHeightMeters

                // Check intermediate terrain/DSM profile occlusion along the sightline
                var blocked = false
                if j > i + 1 {
                    for k in (i + 1)..<j {
                        let frac = (samples[k].s - s0) / max(dsTotal, 1e-6)
                        let rayZ = zEye + frac * (zTarget - zEye)
                        if obstacleZ[k] > rayZ {
                            blocked = true
                            break
                        }
                    }
                }
                if blocked {
                    break
                }
                visibleDistance = dsTotal
            }
            sightDistances[i] = visibleDistance
            updatedSamples[i].sightDistanceMeters = visibleDistance
        }
        updatedSamples[n - 1].sightDistanceMeters = maxLookaheadMeters

        // 2. Tag PaceNotes with blindFlags (blindCrest / blindEntry / blindApex / blindExit)
        var updatedNotes = paceNotes
        var blindHazards: [Hazard] = []
        let losProvenance = [Provenance(source: .ignLidarHD, confidence: 0.80)]

        for idx in 0..<updatedNotes.count {
            var note = updatedNotes[idx]
            let entryIdx = nearestIndex(forS: note.distanceStart, in: samples)
            let apexIdx = nearestIndex(forS: note.distanceApex, in: samples)
            let approachIdx = nearestIndex(forS: max(0.0, note.distanceStart - 45.0), in: samples)

            let sightAtApproach = sightDistances[approachIdx]
            let sightAtEntry = sightDistances[entryIdx]
            let sightAtApex = sightDistances[apexIdx]

            let distApproachToEntry = max(10.0, note.distanceStart - samples[approachIdx].s)
            let distEntryToApex = max(10.0, note.distanceApex - note.distanceStart)
            let distApexToExit = max(10.0, note.distanceEnd - note.distanceApex)

            // Vertical crest blocking sightline before or during corner
            if sightAtApproach < distApproachToEntry * 0.92 {
                if !note.blindFlags.contains(.blindCrest) { note.blindFlags.append(.blindCrest) }
                if !note.blindFlags.contains(.blindEntry) { note.blindFlags.append(.blindEntry) }
            }
            if sightAtEntry < distEntryToApex * 0.90 {
                if !note.blindFlags.contains(.blindApex) { note.blindFlags.append(.blindApex) }
            }
            if sightAtApex < distApexToExit * 0.88 {
                if !note.blindFlags.contains(.blindExit) { note.blindFlags.append(.blindExit) }
            }

            // Lateral inner-corner occlusion heuristic when forested/tight corner has DSM overhang
            let isForestedCorner = apexIdx < forestShadedFlags.count && forestShadedFlags[apexIdx]
            if isForestedCorner && note.severity <= .grade3 && note.totalAngleDegrees >= 65.0 {
                if !note.blindFlags.contains(.blindApex) { note.blindFlags.append(.blindApex) }
            }

            // Emit standalone blindHazard when sight distance is shorter than dynamic stopping distance
            let vEntry = entryIdx < speedProfile.count ? speedProfile[entryIdx].vTargetMPS : note.entrySpeedMPS
            let stoppingDistance = (vEntry * vEntry) / (2.0 * 6.5) + vEntry * 1.2
            if !note.blindFlags.isEmpty && min(sightAtApproach, sightAtEntry) < stoppingDistance {
                let sample = samples[entryIdx]
                blindHazards.append(Hazard(
                    type: .blindHazard,
                    severity: note.severity <= .grade2 ? .high : .medium,
                    s: note.distanceStart,
                    length: note.arcLength,
                    latitude: sample.latitude,
                    longitude: sample.longitude,
                    sources: losProvenance,
                    confidence: 0.78,
                    userNote: "Visibilité réduite (\(Int(min(sightAtApproach, sightAtEntry).rounded())) m)"
                ))
            }

            updatedNotes[idx] = note
        }

        return LineOfSightResult(
            samples: updatedSamples,
            paceNotes: updatedNotes,
            blindHazards: blindHazards
        )
    }

    private static func nearestIndex(forS targetS: Double, in samples: [RoadSample]) -> Int {
        var lo = 0
        var hi = samples.count - 1
        while lo < hi {
            let mid = (lo + hi) / 2
            if samples[mid].s < targetS {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }
}
