import CoreGeo
import CoreLocation
import Foundation
import MapKit
import Observation

/// Swift 6 Sendable representation of an Apple Maps autocomplete suggestion.
public struct PlaceCompletion: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let subtitle: String

    public init(title: String, subtitle: String) {
        self.id = "\(title)|\(subtitle)"
        self.title = title
        self.subtitle = subtitle
    }
}

/// Swift 6 concurrency-safe address/place autocomplete and resolution service using `MKLocalSearchCompleter`
/// and `MKLocalSearch`, plus lightweight recent destinations persistence in `UserDefaults`.
@MainActor
@Observable
public final class PlaceSearchService: NSObject, MKLocalSearchCompleterDelegate {
    private static let recentsKey = "rally.recentDestinations"
    private static let maxRecents = 8

    @ObservationIgnored
    private let completer = MKLocalSearchCompleter()

    @ObservationIgnored
    private var lastRegionCenter: GeoCoordinate?

    public var query: String = "" {
        didSet {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                completions = []
                isSearching = false
                completer.queryFragment = ""
            } else {
                isSearching = true
                completer.queryFragment = trimmed
            }
        }
    }

    public private(set) var completions: [PlaceCompletion] = []
    public private(set) var isSearching: Bool = false
    public private(set) var recentDestinations: [RoutePlanStop] = []

    public override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest, .query]
        recentDestinations = Self.loadRecents()
    }

    public func updateRegion(around center: GeoCoordinate) {
        if let last = lastRegionCenter, GeoMath.haversineDistance(from: last, to: center) < 1_500.0 {
            return
        }
        lastRegionCenter = center
        completer.region = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: center.latitude, longitude: center.longitude),
            latitudinalMeters: 120_000,
            longitudinalMeters: 120_000
        )
    }

    public func clearQuery() {
        query = ""
        completions = []
        isSearching = false
    }

    public func resolve(completion: PlaceCompletion, near center: GeoCoordinate?) async -> RoutePlanStop? {
        let naturalQuery = [completion.title, completion.subtitle]
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
        let hits = await Self.performSearch(query: naturalQuery, near: center)
        if let first = hits.first {
            return RoutePlanStop(label: completion.title, coordinate: first.coordinate)
        }
        return nil
    }

    public func searchFirst(query: String, near center: GeoCoordinate?) async -> RoutePlanStop? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return await Self.performSearch(query: trimmed, near: center).first
    }

    public func addRecent(_ stop: RoutePlanStop) {
        recentDestinations.removeAll { existing in
            existing.label.caseInsensitiveCompare(stop.label) == .orderedSame
                || GeoMath.haversineDistance(from: existing.coordinate, to: stop.coordinate) < 50.0
        }
        recentDestinations.insert(stop, at: 0)
        if recentDestinations.count > Self.maxRecents {
            recentDestinations = Array(recentDestinations.prefix(Self.maxRecents))
        }
        Self.saveRecents(recentDestinations)
    }

    public func clearRecents() {
        recentDestinations = []
        UserDefaults.standard.removeObject(forKey: Self.recentsKey)
    }

    // MARK: - MKLocalSearchCompleterDelegate (Swift 6 nonisolated -> MainActor)

    public nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let mapped = completer.results.prefix(8).map {
            PlaceCompletion(title: $0.title, subtitle: $0.subtitle)
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.completions = mapped
            self.isSearching = false
        }
    }

    public nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isSearching = false
        }
    }

    // MARK: - Sendable MKLocalSearch Wrapper

    private nonisolated static func performSearch(query: String, near center: GeoCoordinate?) async -> [RoutePlanStop] {
        await withCheckedContinuation { continuation in
            let req = MKLocalSearch.Request()
            req.naturalLanguageQuery = query
            if let center {
                req.region = MKCoordinateRegion(
                    center: CLLocationCoordinate2D(latitude: center.latitude, longitude: center.longitude),
                    latitudinalMeters: 150_000,
                    longitudinalMeters: 150_000
                )
            }
            let search = MKLocalSearch(request: req)
            search.start { response, _ in
                let stops: [RoutePlanStop] = (response?.mapItems ?? []).prefix(5).map { item in
                    let c = item.placemark.coordinate
                    let name = item.name ?? item.placemark.locality ?? query
                    return RoutePlanStop(
                        label: name,
                        coordinate: GeoCoordinate(latitude: c.latitude, longitude: c.longitude)
                    )
                }
                continuation.resume(returning: stops)
            }
        }
    }

    // MARK: - UserDefaults Persistence

    private static func loadRecents() -> [RoutePlanStop] {
        guard let data = UserDefaults.standard.data(forKey: recentsKey),
              let decoded = try? JSONDecoder().decode([RoutePlanStop].self, from: data) else {
            return []
        }
        return decoded
    }

    private static func saveRecents(_ recents: [RoutePlanStop]) {
        guard let data = try? JSONEncoder().encode(recents) else { return }
        UserDefaults.standard.set(data, forKey: recentsKey)
    }
}
