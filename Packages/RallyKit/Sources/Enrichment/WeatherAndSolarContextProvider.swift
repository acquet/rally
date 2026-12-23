import CoreGeo
import Foundation

// MARK: - Pure-Swift Astronomical Solar Position Calculator (NOAA/Spencer Ephemeris)

public struct SolarPosition: Hashable, Sendable {
    /// Compass azimuth in degrees [0, 360), where 0° = North, 90° = East, 180° = South, 270° = West.
    public var azimuthDegrees: Double
    /// Solar elevation angle above horizon in degrees [-90, 90].
    public var elevationDegrees: Double

    public init(azimuthDegrees: Double, elevationDegrees: Double) {
        self.azimuthDegrees = azimuthDegrees
        self.elevationDegrees = elevationDegrees
    }

    /// Whether the sun sits in the low-angle windshield glare band (2° to 22° elevation).
    public var isInGlareElevationBand: Bool {
        elevationDegrees >= 2.0 && elevationDegrees <= 22.0
    }
}

public enum SolarGeometry {
    /// Computes sun azimuth and elevation for a given geodetic location and UTC timestamp (accuracy ~0.5°).
    public static func solarPosition(latitude: Double, longitude: Double, date: Date) -> SolarPosition {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let comps = calendar.dateComponents([.day, .month, .year, .hour, .minute, .second], from: date)
        let dayOfYear = calendar.ordinality(of: .day, in: .year, for: date) ?? 1

        let hourUTC = Double(comps.hour ?? 12)
            + Double(comps.minute ?? 0) / 60.0
            + Double(comps.second ?? 0) / 3600.0

        let gamma = (2.0 * .pi / 365.0) * (Double(dayOfYear - 1) + (hourUTC - 12.0) / 24.0)

        let eqTime = 229.18 * (
            0.000075
            + 0.001868 * cos(gamma)
            - 0.032077 * sin(gamma)
            - 0.014615 * cos(2.0 * gamma)
            - 0.040849 * sin(2.0 * gamma)
        )

        let decl = 0.006918
            - 0.399912 * cos(gamma)
            + 0.070257 * sin(gamma)
            - 0.006758 * cos(2.0 * gamma)
            + 0.000907 * sin(2.0 * gamma)
            - 0.002697 * cos(3.0 * gamma)
            + 0.001480 * sin(3.0 * gamma)

        let timeOffset = eqTime + 4.0 * longitude
        var trueSolarTime = (hourUTC * 60.0 + timeOffset).truncatingRemainder(dividingBy: 1440.0)
        if trueSolarTime < 0.0 { trueSolarTime += 1440.0 }

        let hourAngleDeg = (trueSolarTime / 4.0) - 180.0
        let hourAngle = hourAngleDeg * .pi / 180.0
        let latRad = latitude * .pi / 180.0

        let cosZenith = max(-1.0, min(1.0, sin(latRad) * sin(decl) + cos(latRad) * cos(decl) * cos(hourAngle)))
        let zenith = acos(cosZenith)
        let elevation = 90.0 - zenith * 180.0 / .pi

        let sinZen = sin(zenith)
        let azimuth: Double
        if abs(sinZen) < 1e-6 || abs(cos(latRad)) < 1e-6 {
            azimuth = 180.0
        } else {
            let cosAz = max(-1.0, min(1.0, (sin(decl) - sin(latRad) * cosZenith) / (cos(latRad) * sinZen)))
            let azDeg = acos(cosAz) * 180.0 / .pi
            azimuth = hourAngleDeg > 0.0 ? (360.0 - azDeg) : azDeg
        }

        return SolarPosition(azimuthDegrees: azimuth, elevationDegrees: elevation)
    }

    /// Smallest angular separation in degrees [0, 180] between two compass headings.
    public static func angularDifferenceDegrees(_ a: Double, _ b: Double) -> Double {
        var diff = (a - b).truncatingRemainder(dividingBy: 360.0)
        if diff > 180.0 { diff -= 360.0 }
        if diff < -180.0 { diff += 360.0 }
        return abs(diff)
    }
}

// MARK: - Hyperlocal Weather (Open-Meteo) + Shade & Glare Context Provider

public struct OpenMeteoContextProvider: ContextDataProvider, Sendable {
    public var endpointURL: URL
    public var httpClient: any HTTPClient
    public var cache: (any EnrichmentCacheStore)?
    public var cacheTTLSeconds: TimeInterval

    public init(
        endpointURL: URL = URL(string: "https://api.open-meteo.com/v1/forecast")!,
        httpClient: any HTTPClient = URLSessionHTTPClient(),
        cache: (any EnrichmentCacheStore)? = nil,
        cacheTTLSeconds: TimeInterval = 1800.0 // 30 min weather cache
    ) {
        self.endpointURL = endpointURL
        self.httpClient = httpClient
        self.cache = cache
        self.cacheTTLSeconds = cacheTTLSeconds
    }

    private struct OpenMeteoResponse: Decodable {
        struct Current: Decodable {
            let temperature_2m: Double?
            let rain: Double?
            let precipitation: Double?
            let wind_speed_10m: Double?
        }
        struct Hourly: Decodable {
            let precipitation: [Double]?
        }
        let current: Current?
        let hourly: Hourly?
    }

    public func enrich(
        samples: [RoadSample],
        forestShadedFlags: [Bool],
        plannedDriveDate: Date = Date()
    ) async -> ContextEnrichmentResult {
        guard let mid = samples[safe: samples.count / 2] else {
            return ContextEnrichmentResult(weather: nil, shadeFactors: [], hazards: [], statuses: [])
        }

        // 1. Fetch hyperlocal weather with short timeout (never blocks compilation on failure)
        let (weather, weatherStatus) = await fetchWeather(
            latitude: mid.latitude,
            longitude: mid.longitude,
            date: plannedDriveDate
        )

        // 2. Compute deterministic astronomical sun position + terrain/forest shade factors
        let sun = SolarGeometry.solarPosition(
            latitude: mid.latitude,
            longitude: mid.longitude,
            date: plannedDriveDate
        )

        let n = samples.count
        var shadeFactors = [Double](repeating: 0.0, count: n)
        var hazards: [Hazard] = []

        let solarProv = [Provenance(source: .solarModel, capturedAt: plannedDriveDate, confidence: 0.90)]
        let weatherProv = [
            Provenance(source: .openMeteo, capturedAt: weather?.observedAt ?? plannedDriveDate, confidence: 0.78),
            Provenance(source: .solarModel, capturedAt: plannedDriveDate, confidence: 0.85),
        ]

        var lastGlareS = -1000.0
        var lastWetS = -1000.0
        var lastIceS = -1000.0

        for i in 0..<n {
            let s = samples[i]
            let isForest = i < forestShadedFlags.count && forestShadedFlags[i]

            // Estimate shade from sun elevation + forest canopy + steep north-facing / shaded slopes
            var shade = 0.0
            if sun.elevationDegrees <= 0.0 {
                shade = 1.0 // Night
            } else {
                if isForest {
                    shade += 0.60
                }
                // Steep slope facing away from sun azimuth increases terrain self-shadowing
                if sun.elevationDegrees < 28.0 && abs(s.slope) >= 0.05 {
                    let downhillHeading = s.slope < 0.0
                        ? s.headingDegrees
                        : (s.headingDegrees + 180.0).truncatingRemainder(dividingBy: 360.0)
                    let angleToSun = SolarGeometry.angularDifferenceDegrees(downhillHeading, sun.azimuthDegrees)
                    if angleToSun > 110.0 {
                        shade += 0.30
                    }
                }
            }
            shade = min(1.0, max(0.0, shade))
            shadeFactors[i] = shade

            // Sun glare detection: low sun directly ahead of travel direction on unshaded section
            if sun.isInGlareElevationBand && shade < 0.55 {
                let headingDiff = SolarGeometry.angularDifferenceDegrees(s.headingDegrees, sun.azimuthDegrees)
                if headingDiff <= 22.0 && (s.s - lastGlareS) >= 180.0 {
                    lastGlareS = s.s
                    hazards.append(Hazard(
                        type: .sunGlare,
                        severity: sun.elevationDegrees <= 12.0 ? .high : .medium,
                        s: s.s,
                        length: 80.0,
                        latitude: s.latitude,
                        longitude: s.longitude,
                        sources: solarProv,
                        confidence: 0.84,
                        userNote: "Soleil rasant (\(Int(sun.elevationDegrees.rounded()))°)"
                    ))
                }
            }

            // Cross hyperlocal weather with shade/forest to flag persistent wet or black-ice zones
            if let wx = weather {
                let isCold = wx.temperatureCelsius <= 2.5
                let hasMoisture = wx.currentRainMMPerHour > 0.1 || wx.recentPrecipitationMM >= 0.8

                if isCold && (hasMoisture || shade >= 0.55) && (s.s - lastIceS) >= 160.0 {
                    lastIceS = s.s
                    hazards.append(Hazard(
                        type: .iceRisk,
                        severity: wx.temperatureCelsius <= 0.5 ? .critical : .high,
                        s: s.s,
                        length: 100.0,
                        latitude: s.latitude,
                        longitude: s.longitude,
                        sources: weatherProv,
                        confidence: 0.78,
                        userNote: String(format: "%.1f °C en zone ombragée", wx.temperatureCelsius)
                    ))
                } else if hasMoisture && shade >= 0.55 && (s.s - lastWetS) >= 160.0 {
                    lastWetS = s.s
                    hazards.append(Hazard(
                        type: .wetRisk,
                        severity: wx.currentRainMMPerHour >= 1.5 ? .high : .medium,
                        s: s.s,
                        length: 100.0,
                        latitude: s.latitude,
                        longitude: s.longitude,
                        sources: weatherProv,
                        confidence: 0.76,
                        userNote: "Sous-bois humide après pluie"
                    ))
                }
            }
        }

        let solarStatus = SourceStatus(
            layer: "solar",
            primarySource: .solarModel,
            activeSource: .solarModel,
            state: .ok,
            coverageRatio: 1.0,
            detail: String(format: "Soleil azimut %.0f° / élévation %.1f°", sun.azimuthDegrees, sun.elevationDegrees)
        )

        return ContextEnrichmentResult(
            weather: weather,
            shadeFactors: shadeFactors,
            hazards: hazards.sorted { $0.s < $1.s },
            statuses: [weatherStatus, solarStatus]
        )
    }

    private func fetchWeather(
        latitude: Double,
        longitude: Double,
        date: Date
    ) async -> (WeatherSummary?, SourceStatus) {
        let coord = [GeoCoordinate(latitude: latitude, longitude: longitude)]
        let cacheKey = EnrichmentCacheKey.make(layer: "open_meteo", coordinates: coord)
        if let cached = await cache?.load(WeatherSummary.self, forKey: cacheKey, now: Date()) {
            let status = SourceStatus(
                layer: "weather",
                primarySource: .openMeteo,
                activeSource: .openMeteo,
                state: .ok,
                coverageRatio: 1.0,
                detail: String(format: "Météo cache : %.1f °C, pluie 6h %.1f mm", cached.temperatureCelsius, cached.recentPrecipitationMM)
            )
            return (cached, status)
        }

        var comps = URLComponents(url: endpointURL, resolvingAgainstBaseURL: false)
        comps?.queryItems = [
            URLQueryItem(name: "latitude", value: String(format: "%.4f", latitude)),
            URLQueryItem(name: "longitude", value: String(format: "%.4f", longitude)),
            URLQueryItem(name: "current", value: "temperature_2m,rain,precipitation,wind_speed_10m"),
            URLQueryItem(name: "hourly", value: "precipitation"),
            URLQueryItem(name: "past_hours", value: "6"),
            URLQueryItem(name: "forecast_hours", value: "1"),
        ]
        guard let url = comps?.url else {
            return (nil, SourceStatus(layer: "weather", primarySource: .openMeteo, state: .unavailable, coverageRatio: 0.0))
        }

        do {
            let response = try await httpClient.send(HTTPRequest(url: url, timeoutSeconds: 4.5))
            guard response.isSuccess else {
                return (nil, SourceStatus(layer: "weather", primarySource: .openMeteo, state: .unavailable, coverageRatio: 0.0, detail: "Open-Meteo HTTP \(response.statusCode)"))
            }
            let decoded = try JSONDecoder().decode(OpenMeteoResponse.self, from: response.body)
            let pastRain = (decoded.hourly?.precipitation ?? []).prefix(6).reduce(0.0, +)
            let summary = WeatherSummary(
                temperatureCelsius: decoded.current?.temperature_2m ?? 15.0,
                recentPrecipitationMM: pastRain,
                currentRainMMPerHour: decoded.current?.rain ?? decoded.current?.precipitation ?? 0.0,
                windSpeedKmh: decoded.current?.wind_speed_10m ?? 0.0,
                observedAt: date
            )
            await cache?.save(summary, forKey: cacheKey, ttlSeconds: cacheTTLSeconds, now: Date())
            let status = SourceStatus(
                layer: "weather",
                primarySource: .openMeteo,
                activeSource: .openMeteo,
                state: .ok,
                coverageRatio: 1.0,
                detail: String(format: "%.1f °C | pluie récente %.1f mm | vent %.0f km/h", summary.temperatureCelsius, summary.recentPrecipitationMM, summary.windSpeedKmh)
            )
            return (summary, status)
        } catch {
            return (nil, SourceStatus(
                layer: "weather",
                primarySource: .openMeteo,
                activeSource: nil,
                state: .unavailable,
                coverageRatio: 0.0,
                detail: "Météo hors ligne — profil d'adhérence manuel utilisé"
            ))
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
