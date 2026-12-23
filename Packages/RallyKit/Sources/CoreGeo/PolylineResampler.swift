import Foundation

// MARK: - Raw Input Track Representation

/// Input track point carrying geodetic coordinates and optional road attributes.
public struct RawTrackPoint: Hashable, Sendable {
    public var coordinate: GeoCoordinate
    public var surface: SurfaceType
    public var widthMeters: Double?
    public var crossSlope: Double?

    public init(
        coordinate: GeoCoordinate,
        surface: SurfaceType = .asphalt,
        widthMeters: Double? = nil,
        crossSlope: Double? = nil
    ) {
        self.coordinate = coordinate
        self.surface = surface
        self.widthMeters = widthMeters
        self.crossSlope = crossSlope
    }
}

/// Uniformly resampled point in the local ENU metric frame.
public struct ENUTrackSample: Hashable, Sendable {
    public var s: Double
    public var east: Double
    public var north: Double
    public var up: Double
    public var rawUp: Double
    public var surface: SurfaceType
    public var widthMeters: Double?
    public var crossSlope: Double?

    public init(
        s: Double,
        east: Double,
        north: Double,
        up: Double,
        rawUp: Double? = nil,
        surface: SurfaceType = .asphalt,
        widthMeters: Double? = nil,
        crossSlope: Double? = nil
    ) {
        self.s = s
        self.east = east
        self.north = north
        self.up = up
        self.rawUp = rawUp ?? up
        self.surface = surface
        self.widthMeters = widthMeters
        self.crossSlope = crossSlope
    }
}

// MARK: - Uniform Curvilinear Polyline Resampler

public enum PolylineResampler {
    /// Projects raw geodetic points into a local ENU frame centered on the track's first coordinate,
    /// cleans duplicate/jitter artifacts, and resamples uniformly along horizontal arc length.
    public static func projectAndResample(
        _ points: [RawTrackPoint],
        stepMeters: Double = 2.0,
        minVertexSpacingMeters: Double = 0.15
    ) -> (projection: LocalENUProjection, samples: [ENUTrackSample]) {
        guard let first = points.first else {
            let fallbackOrigin = GeoCoordinate(latitude: 0, longitude: 0, altitude: 0)
            return (LocalENUProjection(origin: fallbackOrigin), [])
        }
        let origin = GeoCoordinate(
            latitude: first.coordinate.latitude,
            longitude: first.coordinate.longitude,
            altitude: first.coordinate.altitude ?? 0.0
        )
        let projection = LocalENUProjection(origin: origin)
        let enuPoints: [ENUTrackSample] = points.map { pt in
            let enu = projection.toENU(pt.coordinate)
            let elev = pt.coordinate.altitude ?? 0.0
            return ENUTrackSample(
                s: 0.0,
                east: enu.east,
                north: enu.north,
                up: elev,
                rawUp: elev,
                surface: pt.surface,
                widthMeters: pt.widthMeters,
                crossSlope: pt.crossSlope
            )
        }
        let resampled = resampleENU(
            enuPoints,
            stepMeters: stepMeters,
            minVertexSpacingMeters: minVertexSpacingMeters
        )
        return (projection, resampled)
    }

    /// Resamples ENU points uniformly by horizontal curvilinear arc length `s`.
    /// Removes near-duplicate vertices and rejects isolated back-and-forth GPS spike glitches.
    public static func resampleENU(
        _ points: [ENUTrackSample],
        stepMeters: Double = 2.0,
        minVertexSpacingMeters: Double = 0.15
    ) -> [ENUTrackSample] {
        guard !points.isEmpty else { return [] }
        let step = max(0.25, stepMeters)

        // 1. Deduplicate near-coincident vertices
        var cleaned: [ENUTrackSample] = [points[0]]
        cleaned.reserveCapacity(points.count)
        for idx in 1..<points.count {
            let prev = cleaned[cleaned.count - 1]
            let cur = points[idx]
            if hypot(cur.east - prev.east, cur.north - prev.north) >= minVertexSpacingMeters {
                cleaned.append(cur)
            }
        }
        guard cleaned.count >= 2 else {
            var single = cleaned[0]
            single.s = 0.0
            return [single]
        }

        // 2. Reject isolated single-vertex foldback spikes (e.g. OSM intersection overlap or 1-point GPS jump)
        //    where angle is > 165 deg foldback AND adjacent detour is tiny (< 4 m).
        if cleaned.count >= 3 {
            var despiked: [ENUTrackSample] = [cleaned[0]]
            despiked.reserveCapacity(cleaned.count)
            for i in 1..<(cleaned.count - 1) {
                let a = despiked[despiked.count - 1]
                let b = cleaned[i]
                let c = cleaned[i + 1]
                let abx = b.east - a.east, aby = b.north - a.north
                let bcx = c.east - b.east, bcy = c.north - b.north
                let lab = hypot(abx, aby)
                let lbc = hypot(bcx, bcy)
                if lab > 1e-6 && lbc > 1e-6 && min(lab, lbc) < 4.0 {
                    let cosAngle = (abx * bcx + aby * bcy) / (lab * lbc)
                    if cosAngle < -0.965 { // > 165 deg instantaneous foldback glitch (< 4 m leg)
                        continue
                    }
                }
                despiked.append(b)
            }
            despiked.append(cleaned[cleaned.count - 1])
            cleaned = despiked
        }

        // 3. Cumulative horizontal arc length
        var cumS = [Double](repeating: 0.0, count: cleaned.count)
        for i in 1..<cleaned.count {
            let d = hypot(cleaned[i].east - cleaned[i - 1].east, cleaned[i].north - cleaned[i - 1].north)
            cumS[i] = cumS[i - 1] + d
        }
        let totalLength = cumS[cumS.count - 1]
        guard totalLength > 1e-6 else {
            var single = cleaned[0]
            single.s = 0.0
            return [single]
        }

        let numIntervals = max(2, Int((totalLength / step).rounded()))
        let actualStep = totalLength / Double(numIntervals)

        var output: [ENUTrackSample] = []
        output.reserveCapacity(numIntervals + 1)

        var seg = 0
        for k in 0...numIntervals {
            let targetS = min(Double(k) * actualStep, totalLength)
            while seg < cumS.count - 2 && cumS[seg + 1] < targetS {
                seg += 1
            }
            let p0 = cleaned[seg]
            let p1 = cleaned[seg + 1]
            let segLen = cumS[seg + 1] - cumS[seg]
            let t = segLen > 1e-12 ? (targetS - cumS[seg]) / segLen : 0.0

            let east = p0.east + t * (p1.east - p0.east)
            let north = p0.north + t * (p1.north - p0.north)
            let up = p0.up + t * (p1.up - p0.up)
            let rawUp = p0.rawUp + t * (p1.rawUp - p0.rawUp)
            let width: Double? = switch (p0.widthMeters, p1.widthMeters) {
            case let (w0?, w1?): w0 + t * (w1 - w0)
            case let (w0?, nil): w0
            case let (nil, w1?): w1
            case (nil, nil): nil
            }
            let cross: Double? = switch (p0.crossSlope, p1.crossSlope) {
            case let (c0?, c1?): c0 + t * (c1 - c0)
            case let (c0?, nil): c0
            case let (nil, c1?): c1
            case (nil, nil): nil
            }

            output.append(ENUTrackSample(
                s: targetS,
                east: east,
                north: north,
                up: up,
                rawUp: rawUp,
                surface: t < 0.5 ? p0.surface : p1.surface,
                widthMeters: width,
                crossSlope: cross
            ))
        }
        return output
    }
}

// MARK: - Portable Pure-Swift GPX 1.1 Parser

public struct GPXTrack: Hashable, Sendable {
    public var name: String
    public var points: [RawTrackPoint]

    public init(name: String, points: [RawTrackPoint]) {
        self.name = name
        self.points = points
    }
}

public enum GPXParserError: Error, Equatable, Sendable {
    case invalidUTF8
    case noTrackPointsFound
}

/// Lightweight, cross-platform GPX 1.1 parser supporting `<trkpt>` and `<rtept>` elements
/// with `<ele>` and `<name>` tags (no FoundationXML dependency, works identically on iOS/macOS/Linux/Windows).
public enum GPXParser {
    public static func parse(data: Data) throws -> GPXTrack {
        guard let xml = String(data: data, encoding: .utf8) else {
            throw GPXParserError.invalidUTF8
        }
        return try parse(xml: xml)
    }

    public static func parse(xml: String) throws -> GPXTrack {
        let trackName = extractFirstTagContent(in: xml, tag: "name") ?? "Parcours GPX"
        var points: [RawTrackPoint] = []

        // Parse <trkpt ...>...</trkpt> first; fall back to <rtept ...>...</rtept> if empty.
        points = extractPoints(from: xml, elementName: "trkpt")
        if points.isEmpty {
            points = extractPoints(from: xml, elementName: "rtept")
        }
        guard !points.isEmpty else {
            throw GPXParserError.noTrackPointsFound
        }
        return GPXTrack(name: trackName, points: points)
    }

    private static func extractPoints(from xml: String, elementName: String) -> [RawTrackPoint] {
        var result: [RawTrackPoint] = []
        let openToken = "<\(elementName)"
        let closeToken = "</\(elementName)>"

        var searchRange = xml.startIndex..<xml.endIndex
        while let openRange = xml.range(of: openToken, options: [], range: searchRange) {
            guard let tagEnd = xml.range(of: ">", options: [], range: openRange.upperBound..<xml.endIndex) else {
                break
            }
            let headerSlice = xml[openRange.upperBound..<tagEnd.lowerBound]
            let isSelfClosing = headerSlice.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("/")

            let body: Substring
            if isSelfClosing {
                body = ""
                searchRange = tagEnd.upperBound..<xml.endIndex
            } else if let closeRange = xml.range(of: closeToken, options: [], range: tagEnd.upperBound..<xml.endIndex) {
                body = xml[tagEnd.upperBound..<closeRange.lowerBound]
                searchRange = closeRange.upperBound..<xml.endIndex
            } else {
                break
            }

            if let lat = extractDoubleAttribute(named: "lat", in: headerSlice),
               let lon = extractDoubleAttribute(named: "lon", in: headerSlice) {
                let eleStr = extractFirstTagContent(in: body, tag: "ele")
                let ele = eleStr.flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                result.append(RawTrackPoint(
                    coordinate: GeoCoordinate(latitude: lat, longitude: lon, altitude: ele)
                ))
            }
        }
        return result
    }

    private static func extractDoubleAttribute(named attr: String, in text: Substring) -> Double? {
        for quote in ["\"", "'"] {
            let prefix = "\(attr)=\(quote)"
            if let start = text.range(of: prefix) {
                if let end = text.range(of: quote, range: start.upperBound..<text.endIndex) {
                    return Double(text[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespaces))
                }
            }
        }
        return nil
    }

    private static func extractFirstTagContent<S: StringProtocol>(in text: S, tag: String) -> String? {
        let open = "<\(tag)>"
        let close = "</\(tag)>"
        guard let start = text.range(of: open),
              let end = text.range(of: close, range: start.upperBound..<text.endIndex) else {
            return nil
        }
        return String(text[start.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
