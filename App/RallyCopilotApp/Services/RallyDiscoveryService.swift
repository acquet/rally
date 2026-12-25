import CoreGeo
import Foundation
import SwiftUI

// MARK: - Rally Events, Public Special Stages & Circuits Models

public enum RallyStageCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case specialStage
    case rallyEvent
    case publicTrack
    case mountainPass

    public var id: String { rawValue }

    public var labelFR: String {
        switch self {
        case .specialStage: return "Spéciale ES"
        case .rallyEvent: return "Événement"
        case .publicTrack: return "Piste / Circuit"
        case .mountainPass: return "Col / Route"
        }
    }

    public var shortBadge: String {
        switch self {
        case .specialStage: return "ES"
        case .rallyEvent: return "EVENT"
        case .publicTrack: return "PISTE"
        case .mountainPass: return "COL"
        }
    }

    public var systemImage: String {
        switch self {
        case .specialStage: return "flag.checkered.2.crossed"
        case .rallyEvent: return "calendar.badge.clock"
        case .publicTrack: return "road.lanes.curved.right"
        case .mountainPass: return "mountain.2.fill"
        }
    }

    public var badgeColor: Color {
        switch self {
        case .specialStage: return .orange
        case .rallyEvent: return .cyan
        case .publicTrack: return .purple
        case .mountainPass: return .green
        }
    }
}

public enum RallySurfaceKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case asphalt
    case gravel
    case mixed

    public var id: String { rawValue }

    public var labelFR: String {
        switch self {
        case .asphalt: return "Asphalte"
        case .gravel: return "Terre"
        case .mixed: return "Mixte"
        }
    }
}

public struct RallyEventItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let championship: String
    public let monthLabel: String
    public let region: String
    public let centerCoordinate: GeoCoordinate
    public let stageIds: [String]
    public let descriptionFR: String

    public init(
        id: String,
        name: String,
        championship: String,
        monthLabel: String,
        region: String,
        centerCoordinate: GeoCoordinate,
        stageIds: [String],
        descriptionFR: String
    ) {
        self.id = id
        self.name = name
        self.championship = championship
        self.monthLabel = monthLabel
        self.region = region
        self.centerCoordinate = centerCoordinate
        self.stageIds = stageIds
        self.descriptionFR = descriptionFR
    }
}

public struct RallyStageEntry: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let rallyName: String
    public let region: String
    public let department: String
    public let category: RallyStageCategory
    public let surface: RallySurfaceKind
    public let difficulty: Int
    public let lengthKm: Double
    public let elevationGainM: Int
    public let startName: String
    public let finishName: String
    public let startCoordinate: GeoCoordinate
    public let waypoints: [GeoCoordinate]
    public let finishCoordinate: GeoCoordinate
    public let descriptionFR: String
    public let isLiveOSM: Bool

    public init(
        id: String,
        name: String,
        rallyName: String,
        region: String,
        department: String,
        category: RallyStageCategory,
        surface: RallySurfaceKind,
        difficulty: Int,
        lengthKm: Double,
        elevationGainM: Int,
        startName: String,
        finishName: String,
        startCoordinate: GeoCoordinate,
        waypoints: [GeoCoordinate] = [],
        finishCoordinate: GeoCoordinate,
        descriptionFR: String,
        isLiveOSM: Bool = false
    ) {
        self.id = id
        self.name = name
        self.rallyName = rallyName
        self.region = region
        self.department = department
        self.category = category
        self.surface = surface
        self.difficulty = min(5, max(1, difficulty))
        self.lengthKm = lengthKm
        self.elevationGainM = elevationGainM
        self.startName = startName
        self.finishName = finishName
        self.startCoordinate = startCoordinate
        self.waypoints = waypoints
        self.finishCoordinate = finishCoordinate
        self.descriptionFR = descriptionFR
        self.isLiveOSM = isLiveOSM
    }

    public var previewCoordinates: [GeoCoordinate] {
        [startCoordinate] + waypoints + [finishCoordinate]
    }
}

// MARK: - Rally Discovery Catalog & Live OpenStreetMap Overpass Search

public final class RallyDiscoveryService: @unchecked Sendable {
    private let endpoints = [
        URL(string: "https://overpass-api.de/api/interpreter")!,
        URL(string: "https://overpass.kumi.systems/api/interpreter")!,
    ]

    public init() {}

    // MARK: - Live OpenStreetMap Search (Circuits, Pistes, Cols autour d'une position)

    public func searchNearbyOSMTracks(around center: GeoCoordinate, radiusMeters: Double = 35_000) async -> [RallyStageEntry] {
        let r = Int(min(60_000, max(5_000, radiusMeters)))
        let query = """
        [out:json][timeout:14];
        (
          way["highway"="raceway"](around:\(r),\(center.latitude),\(center.longitude));
          way["leisure"="track"]["sport"~"motor|karting|rally|autocross|rallycross"](around:\(r),\(center.latitude),\(center.longitude));
          node["mountain_pass"="yes"](around:\(r),\(center.latitude),\(center.longitude));
        );
        out tags geom 80;
        """
        var comps = URLComponents()
        comps.queryItems = [URLQueryItem(name: "data", value: query)]
        guard let body = comps.percentEncodedQuery.map({ Data($0.utf8) }) else { return [] }

        for endpoint in endpoints {
            var req = URLRequest(url: endpoint)
            req.httpMethod = "POST"
            req.httpBody = body
            req.timeoutInterval = 14.0
            req.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
            req.setValue("RallyCopilot-iOS/1.0 (ODbL compliant)", forHTTPHeaderField: "User-Agent")

            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    continue
                }
                let parsed = parseOverpassTracks(data: data, near: center)
                if !parsed.isEmpty {
                    return parsed
                }
            } catch {
                continue
            }
        }
        return []
    }

    private struct OverpassResponse: Decodable {
        let elements: [OverpassElement]
    }

    private struct OverpassPoint: Decodable {
        let lat: Double
        let lon: Double
    }

    private struct OverpassElement: Decodable {
        let type: String
        let id: Int64
        let lat: Double?
        let lon: Double?
        let tags: [String: String]?
        let geometry: [OverpassPoint]?
    }

    private func parseOverpassTracks(data: Data, near center: GeoCoordinate) -> [RallyStageEntry] {
        guard let decoded = try? JSONDecoder().decode(OverpassResponse.self, from: data) else { return [] }
        var seenNames = Set<String>()
        var results: [RallyStageEntry] = []

        for el in decoded.elements {
            let tags = el.tags ?? [:]
            if el.type == "way", let geom = el.geometry, geom.count >= 4 {
                let rawName = tags["name"] ?? tags["alt_name"] ?? "Piste / Circuit OSM"
                let norm = rawName.lowercased()
                if seenNames.contains(norm) { continue }
                seenNames.insert(norm)

                let coords = geom.map { GeoCoordinate(latitude: $0.lat, longitude: $0.lon) }
                guard let start = coords.first, let end = coords.last else { continue }
                var lengthM = 0.0
                for i in 1..<coords.count {
                    lengthM += GeoMath.haversineDistance(from: coords[i - 1], to: coords[i])
                }
                guard lengthM >= 250.0 else { continue }

                // Downsample intermediate waypoints so preview stays lightweight
                let strideStep = max(1, (coords.count - 2) / 10)
                var mids: [GeoCoordinate] = []
                if coords.count > 2 {
                    for i in stride(from: 1, to: coords.count - 1, by: strideStep) {
                        mids.append(coords[i])
                    }
                }
                let surfaceStr = (tags["surface"] ?? "").lowercased()
                let surface: RallySurfaceKind = (surfaceStr.contains("gravel") || surfaceStr.contains("dirt") || surfaceStr.contains("unpaved")) ? .gravel : .asphalt
                let sportLabel = tags["sport"] ?? "Sport auto"

                results.append(RallyStageEntry(
                    id: "osm_way_\(el.id)",
                    name: rawName,
                    rallyName: "OpenStreetMap • \(sportLabel.capitalized)",
                    region: "Autour de vous",
                    department: "OSM",
                    category: .publicTrack,
                    surface: surface,
                    difficulty: 3,
                    lengthKm: max(0.3, lengthM / 1000.0),
                    elevationGainM: 0,
                    startName: "Entrée piste",
                    finishName: "Fin tracé",
                    startCoordinate: start,
                    waypoints: mids,
                    finishCoordinate: end,
                    descriptionFR: "Tracé public détecté en direct via OpenStreetMap (\(String(format: "%.1f", lengthM / 1000.0)) km).",
                    isLiveOSM: true
                ))
            } else if el.type == "node", let lat = el.lat, let lon = el.lon, let name = tags["name"], !name.isEmpty {
                let norm = name.lowercased()
                if seenNames.contains(norm) { continue }
                seenNames.insert(norm)

                let summit = GeoCoordinate(latitude: lat, longitude: lon, altitude: tags["ele"].flatMap(Double.init))
                // Build a clean ~2.5 km approach across the col
                let proj = LocalENUProjection(origin: summit)
                let start = proj.toGeodetic(ENUCoordinate(east: -1100, north: -600, up: 0))
                let finish = proj.toGeodetic(ENUCoordinate(east: 1100, north: 600, up: 0))
                let eleStr = tags["ele"].map { "\($0) m" } ?? "altitude N/A"

                results.append(RallyStageEntry(
                    id: "osm_pass_\(el.id)",
                    name: name,
                    rallyName: "Col découvert (OSM)",
                    region: "Autour de vous",
                    department: "OSM",
                    category: .mountainPass,
                    surface: .asphalt,
                    difficulty: 3,
                    lengthKm: 3.5,
                    elevationGainM: 180,
                    startName: "Pied \(name)",
                    finishName: "Sommet (\(eleStr))",
                    startCoordinate: start,
                    waypoints: [summit],
                    finishCoordinate: finish,
                    descriptionFR: "Col routier détecté via OpenStreetMap (\(eleStr)). Idéal pour balade ou chrono.",
                    isLiveOSM: true
                ))
            }
            if results.count >= 18 { break }
        }

        return results.sorted {
            GeoMath.haversineDistance(from: center, to: $0.startCoordinate) <
            GeoMath.haversineDistance(from: center, to: $1.startCoordinate)
        }
    }

    // MARK: - Curated Public French & WRC Rally Events Calendar

    public static let curatedEvents: [RallyEventItem] = [
        RallyEventItem(
            id: "evt_monte_carlo",
            name: "Rallye Monte-Carlo",
            championship: "WRC",
            monthLabel: "Janvier",
            region: "Alpes-Maritimes / Hautes-Alpes",
            centerCoordinate: GeoCoordinate(latitude: 43.9775, longitude: 7.3917),
            stageIds: ["es_turini", "es_braus", "es_bleine", "es_sisteron", "es_corobin"],
            descriptionFR: "La légende d'ouverture du championnat du monde WRC : asphalte technique, verglas et nuit du Turini."
        ),
        RallyEventItem(
            id: "evt_var",
            name: "Rallye du Var",
            championship: "CFR Asphalte",
            monthLabel: "Novembre",
            region: "Provence-Alpes-Côte d'Azur",
            centerCoordinate: GeoCoordinate(latitude: 43.3016, longitude: 6.3822),
            stageIds: ["es_babaou", "es_espigoulier"],
            descriptionFR: "Finale mythique du Championnat de France sur les spéciales sinueuses des Maures et de la Sainte-Baume."
        ),
        RallyEventItem(
            id: "evt_cevennes",
            name: "Critérium des Cévennes",
            championship: "CFR Asphalte",
            monthLabel: "Octobre",
            region: "Occitanie",
            centerCoordinate: GeoCoordinate(latitude: 44.0846, longitude: 3.6311),
            stageIds: ["es_asclier", "es_minier_aigoual", "es_corniche_cevennes", "trk_ales"],
            descriptionFR: "Routes étroites et enchaînements techniques autour du Mont Aigoual."
        ),
        RallyEventItem(
            id: "evt_mont_blanc",
            name: "Rallye Mont-Blanc Morzine",
            championship: "CFR Asphalte",
            monthLabel: "Septembre",
            region: "Auvergne-Rhône-Alpes",
            centerCoordinate: GeoCoordinate(latitude: 46.1795, longitude: 6.7094),
            stageIds: ["es_joux_plane", "es_colombiere", "es_aravis"],
            descriptionFR: "Grandes spéciales alpines rapides, freinages en appui et cols mythiques de Haute-Savoie."
        ),
        RallyEventItem(
            id: "evt_corse",
            name: "Tour de Corse Historique",
            championship: "Historique",
            monthLabel: "Octobre",
            region: "Corse",
            centerCoordinate: GeoCoordinate(latitude: 42.1500, longitude: 9.0500),
            stageIds: ["es_nd_serra", "es_bavella"],
            descriptionFR: "Le rallye des 10 000 virages : corniches maritimes, granit et relances incessantes."
        ),
        RallyEventItem(
            id: "evt_vosges",
            name: "Rallye Vosges Grand Est",
            championship: "CFR Asphalte",
            monthLabel: "Juin",
            region: "Grand Est",
            centerCoordinate: GeoCoordinate(latitude: 47.9888, longitude: 6.9522),
            stageIds: ["es_schlucht", "es_ballon_alsace"],
            descriptionFR: "Spéciales forestières rapides et changements d'adhérence sur les crêtes vosgiennes."
        ),
        RallyEventItem(
            id: "evt_charbo",
            name: "Rallye Rhône-Charbonnières",
            championship: "CFR Asphalte",
            monthLabel: "Avril",
            region: "Auvergne-Rhône-Alpes",
            centerCoordinate: GeoCoordinate(latitude: 46.0170, longitude: 4.5333),
            stageIds: ["es_croix_rosier"],
            descriptionFR: "Classique du printemps dans le Beaujolais et les Monts du Lyonnais."
        ),
        RallyEventItem(
            id: "evt_antibes",
            name: "Rallye d'Antibes Côte d'Azur",
            championship: "CFR Asphalte",
            monthLabel: "Mai",
            region: "Alpes-Maritimes",
            centerCoordinate: GeoCoordinate(latitude: 43.8295, longitude: 6.9569),
            stageIds: ["es_turini", "es_bleine", "es_braus"],
            descriptionFR: "L'arrière-pays niçois à l'état pur : épingles, ponts étroits et falaises."
        ),
        RallyEventItem(
            id: "evt_touquet",
            name: "Rallye Le Touquet Pas-de-Calais",
            championship: "CFR Asphalte",
            monthLabel: "Mars",
            region: "Hauts-de-France",
            centerCoordinate: GeoCoordinate(latitude: 50.5243, longitude: 1.5857),
            stageIds: ["es_chevreuse"],
            descriptionFR: "Ouverture du Championnat de France sur routes rapides et bosselées."
        ),
        RallyEventItem(
            id: "evt_causses",
            name: "Rallye Terre des Causses",
            championship: "CFR Terre",
            monthLabel: "Avril",
            region: "Occitanie",
            centerCoordinate: GeoCoordinate(latitude: 44.5020, longitude: 1.9840),
            stageIds: ["es_causses_terre", "trk_loheac"],
            descriptionFR: "Spéciales terre larges, rapides et cassantes dans le Lot et l'Aveyron."
        ),
        RallyEventItem(
            id: "evt_rouergue",
            name: "Rallye Aveyron Rouergue",
            championship: "CFR Asphalte",
            monthLabel: "Juillet",
            region: "Occitanie",
            centerCoordinate: GeoCoordinate(latitude: 44.3494, longitude: 2.5759),
            stageIds: ["es_corniche_cevennes", "es_asclier"],
            descriptionFR: "Spéciales rapides estivales entre causses et vallées de l'Aveyron."
        ),
        RallyEventItem(
            id: "evt_pyrenees",
            name: "Classiques des Pyrénées",
            championship: "Historique",
            monthLabel: "Été",
            region: "Nouvelle-Aquitaine / Occitanie",
            centerCoordinate: GeoCoordinate(latitude: 42.9083, longitude: 0.1455),
            stageIds: ["es_aubisque", "es_tourmalet"],
            descriptionFR: "Grands cols pyrénéens à fort dénivelé, parfaits pour la reconnaissance."
        ),
        RallyEventItem(
            id: "evt_venasque",
            name: "Rallye Régional de Venasque",
            championship: "Régional Asphalte",
            monthLabel: "Avril",
            region: "Vaucluse (84)",
            centerCoordinate: GeoCoordinate(latitude: 43.9958, longitude: 5.1467),
            stageIds: ["es_venasque_murs", "es_venasque_ligne", "es_saumane_gordes", "es_gorges_nesque"],
            descriptionFR: "Épreuve phare du Vaucluse autour de L'Isle-sur-la-Sorgue, Pernes-les-Fontaines et Venasque : Col de Murs et Col de la Ligne."
        ),
        RallyEventItem(
            id: "evt_terre_vaucluse",
            name: "Rallye Terre de Vaucluse",
            championship: "CFR Terre",
            monthLabel: "Novembre",
            region: "Vaucluse (84)",
            centerCoordinate: GeoCoordinate(latitude: 44.0856, longitude: 4.8830),
            stageIds: ["es_terre_vaucluse_courthezon", "es_terre_vaucluse_serignan", "es_dentelles_montmirail"],
            descriptionFR: "Finale du Championnat de France des Rallyes Terre basée à Courthézon : pistes rapides et techniques dans le Plan de Dieu."
        ),
        RallyEventItem(
            id: "evt_luberon_ventoux",
            name: "Monts de Vaucluse, Luberon & Ventoux",
            championship: "Classiques 84",
            monthLabel: "Toute l'année",
            region: "Vaucluse (84)",
            centerCoordinate: GeoCoordinate(latitude: 43.9194, longitude: 5.0514),
            stageIds: ["es_saumane_gordes", "es_lourmarin_bonnieux", "es_gorges_nesque", "es_ventoux", "es_ventoux_nord", "es_dentelles_montmirail"],
            descriptionFR: "Les plus belles spéciales asphaltées autour de L'Isle-sur-la-Sorgue, Gordes, les Gorges de la Nesque et le Ventoux."
        ),
        RallyEventItem(
            id: "evt_rallycross_fr",
            name: "Championnat de France de Rallycross",
            championship: "FFSA Rallycross",
            monthLabel: "Avril–Octobre",
            region: "France entière",
            centerCoordinate: GeoCoordinate(latitude: 47.4, longitude: 0.4),
            stageIds: [
                "trk_loheac", "trk_essay", "trk_dreux", "trk_faleyras",
                "trk_kerlabo", "trk_lessay", "trk_chateauroux",
                "trk_mayenne", "trk_pont_de_ruan", "trk_lavare",
            ],
            descriptionFR: "L'intégralité des circuits permanents officiels du Championnat de France de Rallycross (mixte terre & asphalte)."
        ),
    ]

    // MARK: - Curated Public Special Stages, Mountain Passes & Circuits (26 Real Locations)

    public static let curatedStages: [RallyStageEntry] = [
        // --- WRC Monte-Carlo / Alpes-Maritimes ---
        RallyStageEntry(
            id: "es_turini",
            name: "Col de Turini (La Bollène – Moulinet)",
            rallyName: "WRC Monte-Carlo",
            region: "Provence-Alpes-Côte d'Azur",
            department: "06",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 5,
            lengthKm: 15.1,
            elevationGainM: 920,
            startName: "La Bollène-Vésubie",
            finishName: "Col de Turini",
            startCoordinate: GeoCoordinate(latitude: 43.9885, longitude: 7.3309, altitude: 685),
            waypoints: [GeoCoordinate(latitude: 43.9806, longitude: 7.3620, altitude: 1180)],
            finishCoordinate: GeoCoordinate(latitude: 43.9775, longitude: 7.3917, altitude: 1607),
            descriptionFR: "La spéciale la plus iconique du WRC. Enchaînement d'épingles serrées et changement d'adhérence en altitude."
        ),
        RallyStageEntry(
            id: "es_braus",
            name: "Col de Braus (L'Escarène – Sospel)",
            rallyName: "WRC Monte-Carlo",
            region: "Provence-Alpes-Côte d'Azur",
            department: "06",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 13.8,
            elevationGainM: 640,
            startName: "L'Escarène",
            finishName: "Sospel",
            startCoordinate: GeoCoordinate(latitude: 43.8342, longitude: 7.3586, altitude: 365),
            waypoints: [GeoCoordinate(latitude: 43.8732, longitude: 7.3991, altitude: 1002)],
            finishCoordinate: GeoCoordinate(latitude: 43.8778, longitude: 7.4480, altitude: 350),
            descriptionFR: "Épingles superposées célèbres du Rallye Monte-Carlo et descente technique vers Sospel."
        ),
        RallyStageEntry(
            id: "es_bleine",
            name: "Col de Bleine (Saint-Auban – Thorenc)",
            rallyName: "WRC Monte-Carlo",
            region: "Provence-Alpes-Côte d'Azur",
            department: "06",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 17.5,
            elevationGainM: 490,
            startName: "Saint-Auban",
            finishName: "Col de Bleine",
            startCoordinate: GeoCoordinate(latitude: 43.8482, longitude: 6.7276, altitude: 1120),
            waypoints: [GeoCoordinate(latitude: 43.8295, longitude: 6.8450, altitude: 1280)],
            finishCoordinate: GeoCoordinate(latitude: 43.8091, longitude: 6.9122, altitude: 1439),
            descriptionFR: "Route étroite de l'arrière-pays grassois, très rythmée avec zones boisées souvent humides."
        ),
        RallyStageEntry(
            id: "es_sisteron",
            name: "Sisteron – Thoard (Col de Fontbelle)",
            rallyName: "WRC Monte-Carlo",
            region: "Provence-Alpes-Côte d'Azur",
            department: "04",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 5,
            lengthKm: 36.2,
            elevationGainM: 830,
            startName: "Sisteron",
            finishName: "Thoard",
            startCoordinate: GeoCoordinate(latitude: 44.1972, longitude: 5.9438, altitude: 485),
            waypoints: [GeoCoordinate(latitude: 44.1726, longitude: 6.0825, altitude: 1304)],
            finishCoordinate: GeoCoordinate(latitude: 44.1502, longitude: 6.1489, altitude: 720),
            descriptionFR: "La juge de paix classique du Monte-Carlo : montée rapide puis descente glacée depuis Fontbelle."
        ),
        RallyStageEntry(
            id: "es_corobin",
            name: "Col de Corobin (Digne – Norante)",
            rallyName: "WRC Monte-Carlo",
            region: "Provence-Alpes-Côte d'Azur",
            department: "04",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 16.4,
            elevationGainM: 610,
            startName: "Digne-les-Bains",
            finishName: "Chaudon-Norante",
            startCoordinate: GeoCoordinate(latitude: 44.0846, longitude: 6.2385, altitude: 610),
            waypoints: [GeoCoordinate(latitude: 44.0419, longitude: 6.2654, altitude: 1211)],
            finishCoordinate: GeoCoordinate(latitude: 43.9809, longitude: 6.3082, altitude: 730),
            descriptionFR: "Enchaînement typiquement alpin de courbes moyennes et freinages appuyés."
        ),
        // --- Provence / Var ---
        RallyStageEntry(
            id: "es_babaou",
            name: "Col du Babaou (Bormes – Collobrières)",
            rallyName: "Rallye du Var",
            region: "Provence-Alpes-Côte d'Azur",
            department: "83",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 11.4,
            elevationGainM: 320,
            startName: "Bormes-les-Mimosas",
            finishName: "Collobrières",
            startCoordinate: GeoCoordinate(latitude: 43.1645, longitude: 6.3324, altitude: 160),
            waypoints: [GeoCoordinate(latitude: 43.2089, longitude: 6.3186, altitude: 414)],
            finishCoordinate: GeoCoordinate(latitude: 43.2371, longitude: 6.3100, altitude: 185),
            descriptionFR: "Asphalte abrasif dans les Maures, visibilité moyenne et virages en aveugle."
        ),
        RallyStageEntry(
            id: "es_espigoulier",
            name: "Col de l'Espigoulier (Gémenos – Plan-d'Aups)",
            rallyName: "Rallye du Var",
            region: "Provence-Alpes-Côte d'Azur",
            department: "13",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 11.2,
            elevationGainM: 580,
            startName: "Gémenos",
            finishName: "Col de l'Espigoulier",
            startCoordinate: GeoCoordinate(latitude: 43.2966, longitude: 5.6352, altitude: 145),
            waypoints: [GeoCoordinate(latitude: 43.3075, longitude: 5.6920, altitude: 490)],
            finishCoordinate: GeoCoordinate(latitude: 43.3144, longitude: 5.7303, altitude: 728),
            descriptionFR: "Grands lacets larges avec vues panoramiques sur la Sainte-Baume."
        ),
        RallyStageEntry(
            id: "es_ventoux",
            name: "Mont Ventoux (Bédoin – Sommet)",
            rallyName: "Course de Côte / Montagne",
            region: "Provence-Alpes-Côte d'Azur",
            department: "84",
            category: .mountainPass,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 21.3,
            elevationGainM: 1610,
            startName: "Bédoin",
            finishName: "Sommet du Ventoux",
            startCoordinate: GeoCoordinate(latitude: 44.1235, longitude: 5.1802, altitude: 300),
            waypoints: [GeoCoordinate(latitude: 44.1809, longitude: 5.2520, altitude: 1417)],
            finishCoordinate: GeoCoordinate(latitude: 44.1736, longitude: 5.2787, altitude: 1909),
            descriptionFR: "Montée légendaire de 21 km : forêt rythmée puis crête lunaire exposée au vent."
        ),
        // --- Alpes / Mont-Blanc ---
        RallyStageEntry(
            id: "es_joux_plane",
            name: "Col de Joux Plane (Samoëns – Morzine)",
            rallyName: "Rallye Mont-Blanc Morzine",
            region: "Auvergne-Rhône-Alpes",
            department: "74",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 5,
            lengthKm: 18.6,
            elevationGainM: 980,
            startName: "Samoëns",
            finishName: "Morzine",
            startCoordinate: GeoCoordinate(latitude: 46.0846, longitude: 6.7273, altitude: 710),
            waypoints: [GeoCoordinate(latitude: 46.1292, longitude: 6.7107, altitude: 1691)],
            finishCoordinate: GeoCoordinate(latitude: 46.1795, longitude: 6.7094, altitude: 1000),
            descriptionFR: "Pente sévère, gros freinages et enchaînements techniques au-dessus du Lac de Joux Plane."
        ),
        RallyStageEntry(
            id: "es_colombiere",
            name: "Col de la Colombière (Grand-Bornand – Cluses)",
            rallyName: "Rallye Mont-Blanc Morzine",
            region: "Auvergne-Rhône-Alpes",
            department: "74",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 14.2,
            elevationGainM: 690,
            startName: "Le Grand-Bornand",
            finishName: "Col de la Colombière",
            startCoordinate: GeoCoordinate(latitude: 45.9419, longitude: 6.4275, altitude: 925),
            waypoints: [GeoCoordinate(latitude: 45.9730, longitude: 6.4530, altitude: 1320)],
            finishCoordinate: GeoCoordinate(latitude: 45.9917, longitude: 6.4754, altitude: 1613),
            descriptionFR: "Chaîne des Aravis, virages rapides ouverts et portions étroites vers le sommet."
        ),
        RallyStageEntry(
            id: "es_aravis",
            name: "Col des Aravis (La Clusaz – Flumet)",
            rallyName: "Rallye Mont-Blanc Morzine",
            region: "Auvergne-Rhône-Alpes",
            department: "74",
            category: .mountainPass,
            surface: .asphalt,
            difficulty: 3,
            lengthKm: 15.8,
            elevationGainM: 540,
            startName: "La Clusaz",
            finishName: "Flumet",
            startCoordinate: GeoCoordinate(latitude: 45.9044, longitude: 6.4231, altitude: 1040),
            waypoints: [GeoCoordinate(latitude: 45.8726, longitude: 6.4648, altitude: 1486)],
            finishCoordinate: GeoCoordinate(latitude: 45.8184, longitude: 6.5177, altitude: 917),
            descriptionFR: "Superbe spéciale fluide face au Mont-Blanc avec lacets réguliers."
        ),
        RallyStageEntry(
            id: "es_galibier",
            name: "Col du Galibier (Lautaret – Valloire)",
            rallyName: "Grandes Alpes",
            region: "Auvergne-Rhône-Alpes",
            department: "73",
            category: .mountainPass,
            surface: .asphalt,
            difficulty: 5,
            lengthKm: 23.0,
            elevationGainM: 600,
            startName: "Col du Lautaret",
            finishName: "Valloire",
            startCoordinate: GeoCoordinate(latitude: 45.0352, longitude: 6.4052, altitude: 2058),
            waypoints: [GeoCoordinate(latitude: 45.0642, longitude: 6.4077, altitude: 2642)],
            finishCoordinate: GeoCoordinate(latitude: 45.1654, longitude: 6.4288, altitude: 1403),
            descriptionFR: "Haute montagne à plus de 2 600 m : épingles exposées et longues courbes en descente."
        ),
        RallyStageEntry(
            id: "es_izoard",
            name: "Col d'Izoard (Briançon – Arvieux)",
            rallyName: "Grandes Alpes",
            region: "Provence-Alpes-Côte d'Azur",
            department: "05",
            category: .mountainPass,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 19.5,
            elevationGainM: 1050,
            startName: "Briançon",
            finishName: "Casse Déserte / Arvieux",
            startCoordinate: GeoCoordinate(latitude: 44.8962, longitude: 6.6430, altitude: 1325),
            waypoints: [GeoCoordinate(latitude: 44.8200, longitude: 6.7351, altitude: 2360)],
            finishCoordinate: GeoCoordinate(latitude: 44.7652, longitude: 6.7381, altitude: 1550),
            descriptionFR: "Profil technique mythique traversant la Casse Déserte."
        ),
        RallyStageEntry(
            id: "es_bonette",
            name: "Cime de la Bonette (Jausiers – Saint-Étienne)",
            rallyName: "Grandes Alpes",
            region: "Provence-Alpes-Côte d'Azur",
            department: "04",
            category: .mountainPass,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 24.0,
            elevationGainM: 1580,
            startName: "Jausiers",
            finishName: "Cime de la Bonette",
            startCoordinate: GeoCoordinate(latitude: 44.4178, longitude: 6.7314, altitude: 1215),
            waypoints: [GeoCoordinate(latitude: 44.3650, longitude: 6.8010, altitude: 2200)],
            finishCoordinate: GeoCoordinate(latitude: 44.3267, longitude: 6.8075, altitude: 2802),
            descriptionFR: "La route la plus haute d'Europe, enchaînements larges et freinages en altitude."
        ),
        // --- Cévennes / Occitanie ---
        RallyStageEntry(
            id: "es_asclier",
            name: "Col de l'Asclier (Lasalle – L'Estréchure)",
            rallyName: "Critérium des Cévennes",
            region: "Occitanie",
            department: "30",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 13.5,
            elevationGainM: 580,
            startName: "Lasalle",
            finishName: "Col de l'Asclier",
            startCoordinate: GeoCoordinate(latitude: 44.0457, longitude: 3.8548, altitude: 320),
            waypoints: [GeoCoordinate(latitude: 44.0720, longitude: 3.8160, altitude: 680)],
            finishCoordinate: GeoCoordinate(latitude: 44.0842, longitude: 3.7903, altitude: 905),
            descriptionFR: "Spéciale étroite légendaire des Cévennes : cordes sales et châtaigneraies."
        ),
        RallyStageEntry(
            id: "es_minier_aigoual",
            name: "Col du Minier – Mont Aigoual",
            rallyName: "Critérium des Cévennes",
            region: "Occitanie",
            department: "30",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 5,
            lengthKm: 19.2,
            elevationGainM: 640,
            startName: "Col du Minier",
            finishName: "Mont Aigoual",
            startCoordinate: GeoCoordinate(latitude: 44.0470, longitude: 3.5535, altitude: 1264),
            waypoints: [GeoCoordinate(latitude: 44.0950, longitude: 3.5620, altitude: 1410)],
            finishCoordinate: GeoCoordinate(latitude: 44.1214, longitude: 3.5819, altitude: 1565),
            descriptionFR: "Plateau rapide balayé par le vent avec gros freinages aveugles."
        ),
        RallyStageEntry(
            id: "es_corniche_cevennes",
            name: "Corniche des Cévennes (Florac – Saint-Jean)",
            rallyName: "Critérium des Cévennes",
            region: "Occitanie",
            department: "48",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 3,
            lengthKm: 32.0,
            elevationGainM: 480,
            startName: "Florac",
            finishName: "Saint-Jean-du-Gard",
            startCoordinate: GeoCoordinate(latitude: 44.3260, longitude: 3.5936, altitude: 545),
            waypoints: [GeoCoordinate(latitude: 44.1850, longitude: 3.7420, altitude: 980)],
            finishCoordinate: GeoCoordinate(latitude: 44.1049, longitude: 3.8832, altitude: 190),
            descriptionFR: "Crête rapide historique avec courbes grand angle et excellente visibilité."
        ),
        RallyStageEntry(
            id: "es_causses_terre",
            name: "Piste des Causses (Secteur Terre)",
            rallyName: "Rallye Terre des Causses",
            region: "Occitanie",
            department: "12",
            category: .specialStage,
            surface: .gravel,
            difficulty: 4,
            lengthKm: 12.8,
            elevationGainM: 210,
            startName: "Villeneuve d'Aveyron",
            finishName: "Causse de Foissac",
            startCoordinate: GeoCoordinate(latitude: 44.4368, longitude: 2.0289, altitude: 410),
            waypoints: [GeoCoordinate(latitude: 44.4780, longitude: 2.0080, altitude: 445)],
            finishCoordinate: GeoCoordinate(latitude: 44.5082, longitude: 1.9866, altitude: 380),
            descriptionFR: "Spéciale terre roulante et empierrée typique du championnat de France Terre."
        ),
        // --- Corse ---
        RallyStageEntry(
            id: "es_nd_serra",
            name: "Notre-Dame-de-la-Serra (Calvi – Galéria)",
            rallyName: "Tour de Corse",
            region: "Corse",
            department: "2B",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 5,
            lengthKm: 27.5,
            elevationGainM: 420,
            startName: "Calvi",
            finishName: "Col de Palmarella",
            startCoordinate: GeoCoordinate(latitude: 42.5566, longitude: 8.7424, altitude: 80),
            waypoints: [GeoCoordinate(latitude: 42.4700, longitude: 8.6980, altitude: 310)],
            finishCoordinate: GeoCoordinate(latitude: 42.3712, longitude: 8.6656, altitude: 408),
            descriptionFR: "Corniche granitique mythique au bord de la Méditerranée — virages incessants."
        ),
        RallyStageEntry(
            id: "es_bavella",
            name: "Col de Bavella (Zonza – Solenzara)",
            rallyName: "Tour de Corse",
            region: "Corse",
            department: "2A",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 22.0,
            elevationGainM: 430,
            startName: "Zonza",
            finishName: "Col de Bavella",
            startCoordinate: GeoCoordinate(latitude: 41.7495, longitude: 9.1704, altitude: 785),
            waypoints: [GeoCoordinate(latitude: 41.7740, longitude: 9.2050, altitude: 1020)],
            finishCoordinate: GeoCoordinate(latitude: 41.7959, longitude: 9.2249, altitude: 1218),
            descriptionFR: "Montée technique vers les aiguilles de Bavella avec revêtement typé rallye."
        ),
        // --- Vosges / Beaujolais / Île-de-France / Pyrénées ---
        RallyStageEntry(
            id: "es_schlucht",
            name: "Col de la Schlucht (Gérardmer – Munster)",
            rallyName: "Rallye Vosges Grand Est",
            region: "Grand Est",
            department: "88",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 15.6,
            elevationGainM: 470,
            startName: "Gérardmer",
            finishName: "Col de la Schlucht",
            startCoordinate: GeoCoordinate(latitude: 48.0722, longitude: 6.8780, altitude: 670),
            waypoints: [GeoCoordinate(latitude: 48.0695, longitude: 6.9520, altitude: 960)],
            finishCoordinate: GeoCoordinate(latitude: 48.0637, longitude: 7.0229, altitude: 1139),
            descriptionFR: "Grand classique vosgien alternant courbes rapides et sous-bois."
        ),
        RallyStageEntry(
            id: "es_ballon_alsace",
            name: "Ballon d'Alsace (Saint-Maurice – Sommet)",
            rallyName: "Rallye Vosges Grand Est",
            region: "Grand Est",
            department: "90",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 9.4,
            elevationGainM: 615,
            startName: "Saint-Maurice-sur-Moselle",
            finishName: "Ballon d'Alsace",
            startCoordinate: GeoCoordinate(latitude: 47.8588, longitude: 6.8240, altitude: 555),
            waypoints: [GeoCoordinate(latitude: 47.8350, longitude: 6.8350, altitude: 870)],
            finishCoordinate: GeoCoordinate(latitude: 47.8225, longitude: 6.8453, altitude: 1171),
            descriptionFR: "Montée historique de la toute première course automobile de montagne au monde."
        ),
        RallyStageEntry(
            id: "es_croix_rosier",
            name: "Col de la Croix-Rosier (Beaujolais)",
            rallyName: "Rallye Rhône-Charbonnières",
            region: "Auvergne-Rhône-Alpes",
            department: "69",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 3,
            lengthKm: 11.8,
            elevationGainM: 390,
            startName: "Le Perréon",
            finishName: "Col de la Croix-Rosier",
            startCoordinate: GeoCoordinate(latitude: 46.0628, longitude: 4.5994, altitude: 325),
            waypoints: [GeoCoordinate(latitude: 46.0405, longitude: 4.5660, altitude: 540)],
            finishCoordinate: GeoCoordinate(latitude: 46.0170, longitude: 4.5333, altitude: 717),
            descriptionFR: "Spéciale rapide et sinueuse dans les vignobles du Beaujolais."
        ),
        RallyStageEntry(
            id: "es_chevreuse",
            name: "Route des 17 Tournants (Vallée de Chevreuse)",
            rallyName: "Spéciale Île-de-France",
            region: "Île-de-France",
            department: "78",
            category: .mountainPass,
            surface: .asphalt,
            difficulty: 3,
            lengthKm: 7.4,
            elevationGainM: 120,
            startName: "Dampierre-en-Yvelines",
            finishName: "Cernay-la-Ville",
            startCoordinate: GeoCoordinate(latitude: 48.7046, longitude: 1.9844, altitude: 110),
            waypoints: [GeoCoordinate(latitude: 48.6930, longitude: 1.9690, altitude: 145)],
            finishCoordinate: GeoCoordinate(latitude: 48.6746, longitude: 1.9736, altitude: 165),
            descriptionFR: "Tracé mythique de la région parisienne : enchaînement forestier très technique."
        ),
        RallyStageEntry(
            id: "es_aubisque",
            name: "Col d'Aubisque (Laruns – Soulor)",
            rallyName: "Classiques des Pyrénées",
            region: "Nouvelle-Aquitaine",
            department: "64",
            category: .mountainPass,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 16.6,
            elevationGainM: 1180,
            startName: "Laruns",
            finishName: "Col d'Aubisque",
            startCoordinate: GeoCoordinate(latitude: 42.9877, longitude: -0.4274, altitude: 525),
            waypoints: [GeoCoordinate(latitude: 42.9612, longitude: -0.3710, altitude: 1350)],
            finishCoordinate: GeoCoordinate(latitude: 42.9765, longitude: -0.3396, altitude: 1709),
            descriptionFR: "Col spectaculaire accroché à la roche avec grands lacets pyrénéens."
        ),
        RallyStageEntry(
            id: "es_tourmalet",
            name: "Col du Tourmalet (Barèges – La Mongie)",
            rallyName: "Classiques des Pyrénées",
            region: "Occitanie",
            department: "65",
            category: .mountainPass,
            surface: .asphalt,
            difficulty: 5,
            lengthKm: 19.0,
            elevationGainM: 1400,
            startName: "Luz-Saint-Sauveur",
            finishName: "Col du Tourmalet",
            startCoordinate: GeoCoordinate(latitude: 42.8719, longitude: -0.0029, altitude: 710),
            waypoints: [GeoCoordinate(latitude: 42.8935, longitude: 0.0680, altitude: 1450)],
            finishCoordinate: GeoCoordinate(latitude: 42.9083, longitude: 0.1455, altitude: 2115),
            descriptionFR: "Pentes soutenues et gros freinages dans les lacets du plus célèbre col des Pyrénées."
        ),
        // --- Public Motorsport Circuits & Rallycross / Trackdays ---
        RallyStageEntry(
            id: "trk_loheac",
            name: "Circuit de Lohéac (Rallycross & Asphalte)",
            rallyName: "Piste Publique / Trackday",
            region: "Bretagne",
            department: "35",
            category: .publicTrack,
            surface: .mixed,
            difficulty: 3,
            lengthKm: 2.2,
            elevationGainM: 25,
            startName: "Grille Lohéac",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 47.8685, longitude: -1.8944, altitude: 40),
            waypoints: [GeoCoordinate(latitude: 47.8705, longitude: -1.8910, altitude: 45)],
            finishCoordinate: GeoCoordinate(latitude: 47.8689, longitude: -1.8938, altitude: 40),
            descriptionFR: "Temple français du Rallycross : pistes asphalte & terre mixtes ouvertes aux journées roulage."
        ),
        RallyStageEntry(
            id: "trk_ales",
            name: "Pôle Mécanique d'Alès (Piste Rallye & Vitesse)",
            rallyName: "Piste Publique / Trackday",
            region: "Occitanie",
            department: "30",
            category: .publicTrack,
            surface: .mixed,
            difficulty: 3,
            lengthKm: 2.5,
            elevationGainM: 40,
            startName: "Pit Lane Alès",
            finishName: "Ligne de chronométrage",
            startCoordinate: GeoCoordinate(latitude: 44.1322, longitude: 4.1604, altitude: 165),
            waypoints: [GeoCoordinate(latitude: 44.1355, longitude: 4.1640, altitude: 185)],
            finishCoordinate: GeoCoordinate(latitude: 44.1328, longitude: 4.1612, altitude: 165),
            descriptionFR: "Complexe unique avec circuit vitesse et bases d'essais rallye asphalte & terre."
        ),
        RallyStageEntry(
            id: "trk_charade",
            name: "Circuit de Charade (Montagne)",
            rallyName: "Piste Publique / Trackday",
            region: "Auvergne-Rhône-Alpes",
            department: "63",
            category: .publicTrack,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 4.0,
            elevationGainM: 120,
            startName: "Ligne Charade",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 45.7478, longitude: 3.0389, altitude: 810),
            waypoints: [GeoCoordinate(latitude: 45.7525, longitude: 3.0345, altitude: 855)],
            finishCoordinate: GeoCoordinate(latitude: 45.7484, longitude: 3.0394, altitude: 810),
            descriptionFR: "Ancien tracé du Grand Prix de France aux virages vallonnés et techniques entre volcans."
        ),
        RallyStageEntry(
            id: "trk_dijon",
            name: "Circuit Dijon-Prenois",
            rallyName: "Piste Publique / Trackday",
            region: "Bourgogne-Franche-Comté",
            department: "21",
            category: .publicTrack,
            surface: .asphalt,
            difficulty: 3,
            lengthKm: 3.8,
            elevationGainM: 55,
            startName: "Ligne de départ",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 47.3627, longitude: 4.8992, altitude: 380),
            waypoints: [GeoCoordinate(latitude: 47.3660, longitude: 4.8920, altitude: 410)],
            finishCoordinate: GeoCoordinate(latitude: 47.3632, longitude: 4.8996, altitude: 380),
            descriptionFR: "Circuit rapide et vallonné, idéal pour la télémétrie RPM / G latéraux et le chrono secteur."
        ),
        RallyStageEntry(
            id: "trk_paul_ricard",
            name: "Circuit Paul Ricard (Le Castellet)",
            rallyName: "Piste Publique / Trackday",
            region: "Provence-Alpes-Côte d'Azur",
            department: "83",
            category: .publicTrack,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 5.8,
            elevationGainM: 35,
            startName: "Grille Le Castellet",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 43.2506, longitude: 5.7917, altitude: 410),
            waypoints: [GeoCoordinate(latitude: 43.2545, longitude: 5.7845, altitude: 420)],
            finishCoordinate: GeoCoordinate(latitude: 43.2512, longitude: 5.7924, altitude: 410),
            descriptionFR: "Circuit international du Var avec grands dégagements et lignes droites rapides."
        ),
        // --- Vaucluse (84) & Autour de L'Isle-sur-la-Sorgue ---
        RallyStageEntry(
            id: "es_venasque_murs",
            name: "Col de Murs (Venasque – Murs)",
            rallyName: "Rallye de Venasque",
            region: "Vaucluse (84)",
            department: "84",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 14.5,
            elevationGainM: 480,
            startName: "Venasque",
            finishName: "Col de Murs",
            startCoordinate: GeoCoordinate(latitude: 43.9958, longitude: 5.1467, altitude: 310),
            waypoints: [GeoCoordinate(latitude: 43.9720, longitude: 5.1950, altitude: 520)],
            finishCoordinate: GeoCoordinate(latitude: 43.9500, longitude: 5.2500, altitude: 627),
            descriptionFR: "Spéciale emblématique du Rallye Régional de Venasque à 15 min de L'Isle-sur-la-Sorgue : courbes rapides et enchaînements techniques."
        ),
        RallyStageEntry(
            id: "es_venasque_ligne",
            name: "Col de la Ligne (Saint-Didier – Méthamis)",
            rallyName: "Rallye de Venasque",
            region: "Vaucluse (84)",
            department: "84",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 16.2,
            elevationGainM: 530,
            startName: "Saint-Didier",
            finishName: "Col de la Ligne",
            startCoordinate: GeoCoordinate(latitude: 44.0069, longitude: 5.1100, altitude: 195),
            waypoints: [GeoCoordinate(latitude: 44.0153, longitude: 5.2247, altitude: 430)],
            finishCoordinate: GeoCoordinate(latitude: 43.9975, longitude: 5.2863, altitude: 756),
            descriptionFR: "Spéciale classique des Monts de Vaucluse entre Saint-Didier, Méthamis et le sommet du Col de la Ligne."
        ),
        RallyStageEntry(
            id: "es_saumane_gordes",
            name: "L'Isle-sur-la-Sorgue – Fontaine – Gordes",
            rallyName: "Classiques 84",
            region: "Vaucluse (84)",
            department: "84",
            category: .mountainPass,
            surface: .asphalt,
            difficulty: 3,
            lengthKm: 17.8,
            elevationGainM: 390,
            startName: "L'Isle-sur-la-Sorgue",
            finishName: "Gordes",
            startCoordinate: GeoCoordinate(latitude: 43.9194, longitude: 5.0514, altitude: 60),
            waypoints: [
                GeoCoordinate(latitude: 43.9372, longitude: 5.1069, altitude: 135),
                GeoCoordinate(latitude: 43.9231, longitude: 5.1278, altitude: 95),
            ],
            finishCoordinate: GeoCoordinate(latitude: 43.9119, longitude: 5.2008, altitude: 340),
            descriptionFR: "Balade sportive directe au départ de L'Isle-sur-la-Sorgue via Saumane-de-Vaucluse et Fontaine-de-Vaucluse vers Gordes."
        ),
        RallyStageEntry(
            id: "es_gorges_nesque",
            name: "Gorges de la Nesque (Villes – Monieux – Sault)",
            rallyName: "Classiques 84",
            region: "Vaucluse (84)",
            department: "84",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 24.0,
            elevationGainM: 520,
            startName: "Villes-sur-Auzon",
            finishName: "Sault",
            startCoordinate: GeoCoordinate(latitude: 44.0589, longitude: 5.2342, altitude: 280),
            waypoints: [
                GeoCoordinate(latitude: 44.0459, longitude: 5.3318, altitude: 680),
                GeoCoordinate(latitude: 44.0674, longitude: 5.3594, altitude: 645),
            ],
            finishCoordinate: GeoCoordinate(latitude: 44.0919, longitude: 5.4089, altitude: 765),
            descriptionFR: "Corniche spectaculaire taillée dans la roche entre Villes-sur-Auzon et Sault : enchaînement quasi continu de virages."
        ),
        RallyStageEntry(
            id: "es_lourmarin_bonnieux",
            name: "Combe de Lourmarin – Bonnieux (Luberon)",
            rallyName: "Classiques 84",
            region: "Vaucluse (84)",
            department: "84",
            category: .mountainPass,
            surface: .asphalt,
            difficulty: 3,
            lengthKm: 13.4,
            elevationGainM: 340,
            startName: "Lourmarin",
            finishName: "Bonnieux",
            startCoordinate: GeoCoordinate(latitude: 43.7635, longitude: 5.3626, altitude: 220),
            waypoints: [GeoCoordinate(latitude: 43.7960, longitude: 5.3340, altitude: 315)],
            finishCoordinate: GeoCoordinate(latitude: 43.8231, longitude: 5.3065, altitude: 425),
            descriptionFR: "Traversée rythmée du Petit Luberon avec grande visibilité et courbes rapides."
        ),
        RallyStageEntry(
            id: "es_terre_vaucluse_courthezon",
            name: "ES Terre Courthézon – Travaillan",
            rallyName: "Rallye Terre de Vaucluse",
            region: "Vaucluse (84)",
            department: "84",
            category: .specialStage,
            surface: .gravel,
            difficulty: 4,
            lengthKm: 13.6,
            elevationGainM: 60,
            startName: "Courthézon",
            finishName: "Travaillan",
            startCoordinate: GeoCoordinate(latitude: 44.0856, longitude: 4.8830, altitude: 45),
            waypoints: [GeoCoordinate(latitude: 44.1340, longitude: 4.8920, altitude: 65)],
            finishCoordinate: GeoCoordinate(latitude: 44.1828, longitude: 4.9025, altitude: 78),
            descriptionFR: "Spéciale rapide sur terre à travers les vignobles du Plan de Dieu (base du Championnat de France Terre de Vaucluse)."
        ),
        RallyStageEntry(
            id: "es_terre_vaucluse_serignan",
            name: "ES Terre Sérignan-du-Comtat – Rasteau",
            rallyName: "Rallye Terre de Vaucluse",
            region: "Vaucluse (84)",
            department: "84",
            category: .specialStage,
            surface: .gravel,
            difficulty: 4,
            lengthKm: 14.8,
            elevationGainM: 130,
            startName: "Sérignan-du-Comtat",
            finishName: "Rasteau",
            startCoordinate: GeoCoordinate(latitude: 44.1885, longitude: 4.8440, altitude: 72),
            waypoints: [GeoCoordinate(latitude: 44.2120, longitude: 4.9180, altitude: 115)],
            finishCoordinate: GeoCoordinate(latitude: 44.2311, longitude: 4.9878, altitude: 195),
            descriptionFR: "Pistes cassantes et rapides typiques du Rallye Terre de Vaucluse entre Sérignan et Rasteau."
        ),
        RallyStageEntry(
            id: "es_dentelles_montmirail",
            name: "Dentelles de Montmirail (Beaumes – Malaucène)",
            rallyName: "Classiques 84",
            region: "Vaucluse (84)",
            department: "84",
            category: .specialStage,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 15.5,
            elevationGainM: 410,
            startName: "Beaumes-de-Venise",
            finishName: "Malaucène",
            startCoordinate: GeoCoordinate(latitude: 44.1222, longitude: 5.0291, altitude: 120),
            waypoints: [GeoCoordinate(latitude: 44.1689, longitude: 5.0692, altitude: 430)],
            finishCoordinate: GeoCoordinate(latitude: 44.1724, longitude: 5.1329, altitude: 360),
            descriptionFR: "Route sinueuse au cœur des vignobles et crêtes calcaires de Suzette."
        ),
        RallyStageEntry(
            id: "es_ventoux_nord",
            name: "Mont Ventoux Nord (Malaucène – Sommet)",
            rallyName: "Course de Côte / Montagne",
            region: "Vaucluse (84)",
            department: "84",
            category: .mountainPass,
            surface: .asphalt,
            difficulty: 5,
            lengthKm: 21.0,
            elevationGainM: 1570,
            startName: "Malaucène",
            finishName: "Sommet du Ventoux",
            startCoordinate: GeoCoordinate(latitude: 44.1724, longitude: 5.1329, altitude: 350),
            waypoints: [GeoCoordinate(latitude: 44.1820, longitude: 5.2600, altitude: 1410)],
            finishCoordinate: GeoCoordinate(latitude: 44.1736, longitude: 5.2787, altitude: 1909),
            descriptionFR: "Face nord rapide et large du Ventoux via le Mont Serein — revêtement billard et forts dénivelés."
        ),
        // --- Circuits Rallye, Terre & Vitesse autour du Vaucluse (Gard / Bouches-du-Rhône / Var) ---
        RallyStageEntry(
            id: "trk_ledenon",
            name: "Circuit de Lédenon (Toboggan)",
            rallyName: "Circuit Vitesse Proche 84",
            region: "Occitanie",
            department: "30",
            category: .publicTrack,
            surface: .asphalt,
            difficulty: 5,
            lengthKm: 3.15,
            elevationGainM: 90,
            startName: "Pit Lane Lédenon",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 43.92194, longitude: 4.50556, altitude: 175),
            waypoints: [GeoCoordinate(latitude: 43.9242, longitude: 4.5082, altitude: 195)],
            finishCoordinate: GeoCoordinate(latitude: 43.9224, longitude: 4.5060, altitude: 175),
            descriptionFR: "À 45 min de L'Isle-sur-la-Sorgue : le circuit le plus technique et vallonné de France."
        ),
        RallyStageEntry(
            id: "trk_grand_sambuc",
            name: "Circuit du Grand Sambuc (Aix / Vauvenargues)",
            rallyName: "Circuit Vitesse Proche 84",
            region: "Provence-Alpes-Côte d'Azur",
            department: "13",
            category: .publicTrack,
            surface: .asphalt,
            difficulty: 3,
            lengthKm: 2.0,
            elevationGainM: 35,
            startName: "Grille Sambuc",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 43.58131, longitude: 5.60126, altitude: 620),
            waypoints: [GeoCoordinate(latitude: 43.5832, longitude: 5.6038, altitude: 635)],
            finishCoordinate: GeoCoordinate(latitude: 43.5817, longitude: 5.6017, altitude: 620),
            descriptionFR: "Circuit provençal technique à 1 h de L'Isle-sur-la-Sorgue, parfait pour les trackdays et essais."
        ),
        RallyStageEntry(
            id: "trk_belcodene",
            name: "Circuit Terre Rallye de Belcodène",
            rallyName: "Piste Rallye Terre PACA",
            region: "Provence-Alpes-Côte d'Azur",
            department: "13",
            category: .publicTrack,
            surface: .gravel,
            difficulty: 3,
            lengthKm: 1.1,
            elevationGainM: 15,
            startName: "Entrée Belcodène",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 43.43300, longitude: 5.56700, altitude: 340),
            waypoints: [GeoCoordinate(latitude: 43.4348, longitude: 5.5690, altitude: 348)],
            finishCoordinate: GeoCoordinate(latitude: 43.4334, longitude: 5.5675, altitude: 340),
            descriptionFR: "Piste terre rallye du Domaine de la Galère à 20 min d'Aix-en-Provence pour stages et glisse."
        ),
        RallyStageEntry(
            id: "trk_saint_bres",
            name: "Circuit Terre de Saint-Brès (Les Plannes)",
            rallyName: "Piste Rallye Terre / Autocross",
            region: "Occitanie",
            department: "30",
            category: .publicTrack,
            surface: .gravel,
            difficulty: 3,
            lengthKm: 1.4,
            elevationGainM: 20,
            startName: "Paddock Les Plannes",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 44.15888, longitude: 4.06972, altitude: 185),
            waypoints: [GeoCoordinate(latitude: 44.1605, longitude: 4.0720, altitude: 192)],
            finishCoordinate: GeoCoordinate(latitude: 44.1592, longitude: 4.0702, altitude: 185),
            descriptionFR: "Complexe rallye terre, autocross et kartcross près d'Alès (écoles de pilotage glisse)."
        ),
        RallyStageEntry(
            id: "trk_monteils",
            name: "Circuit Rallye Terre de Monteils",
            rallyName: "Piste Rallye Terre / Rallycross",
            region: "Occitanie",
            department: "30",
            category: .publicTrack,
            surface: .mixed,
            difficulty: 3,
            lengthKm: 1.8,
            elevationGainM: 25,
            startName: "Entrée Monteils",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 44.11300, longitude: 4.14800, altitude: 145),
            waypoints: [GeoCoordinate(latitude: 44.1150, longitude: 4.1508, altitude: 155)],
            finishCoordinate: GeoCoordinate(latitude: 44.1135, longitude: 4.1486, altitude: 145),
            descriptionFR: "Complexe de 32 ha près d'Alès et Avignon dédié au rallye terre et stages rallycross."
        ),
        RallyStageEntry(
            id: "trk_le_luc",
            name: "Circuit du Var — Le Luc",
            rallyName: "Piste Publique / Trackday",
            region: "Provence-Alpes-Côte d'Azur",
            department: "83",
            category: .publicTrack,
            surface: .asphalt,
            difficulty: 3,
            lengthKm: 2.4,
            elevationGainM: 20,
            startName: "Grille Le Luc",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 43.34735, longitude: 6.33604, altitude: 120),
            waypoints: [GeoCoordinate(latitude: 43.3496, longitude: 6.3388, altitude: 125)],
            finishCoordinate: GeoCoordinate(latitude: 43.3478, longitude: 6.3365, altitude: 120),
            descriptionFR: "Circuit rapide et accessible du Var, très fréquenté pour les roulages club et stages."
        ),
        // --- Tous les circuits officiels du Championnat de France de Rallycross (FFSA) ---
        RallyStageEntry(
            id: "trk_essay",
            name: "Circuit des Ducs d'Essay",
            rallyName: "FFSA Rallycross",
            region: "Normandie",
            department: "61",
            category: .publicTrack,
            surface: .mixed,
            difficulty: 4,
            lengthKm: 1.0,
            elevationGainM: 18,
            startName: "Grille Essay",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 48.54611, longitude: 0.25778, altitude: 180),
            waypoints: [GeoCoordinate(latitude: 48.5476, longitude: 0.2598, altitude: 186)],
            finishCoordinate: GeoCoordinate(latitude: 48.5465, longitude: 0.2582, altitude: 180),
            descriptionFR: "Circuit historique incontournable du Championnat de France de Rallycross (mixte terre & asphalte)."
        ),
        RallyStageEntry(
            id: "trk_dreux",
            name: "Circuit de Dreux (Philippe Chanoine)",
            rallyName: "FFSA Rallycross",
            region: "Centre-Val de Loire",
            department: "28",
            category: .publicTrack,
            surface: .mixed,
            difficulty: 4,
            lengthKm: 1.0,
            elevationGainM: 15,
            startName: "Grille Dreux",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 48.75750, longitude: 1.36861, altitude: 130),
            waypoints: [GeoCoordinate(latitude: 48.7590, longitude: 1.3705, altitude: 136)],
            finishCoordinate: GeoCoordinate(latitude: 48.7579, longitude: 1.3690, altitude: 130),
            descriptionFR: "Circuit de l'Ouest Parisien, théâtre traditionnel de la finale du Championnat de France de Rallycross."
        ),
        RallyStageEntry(
            id: "trk_faleyras",
            name: "Circuit de Faleyras",
            rallyName: "FFSA Rallycross",
            region: "Nouvelle-Aquitaine",
            department: "33",
            category: .publicTrack,
            surface: .mixed,
            difficulty: 4,
            lengthKm: 1.02,
            elevationGainM: 28,
            startName: "Grille Faleyras",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 44.76560, longitude: -0.22580, altitude: 65),
            waypoints: [GeoCoordinate(latitude: 44.7670, longitude: -0.2238, altitude: 78)],
            finishCoordinate: GeoCoordinate(latitude: 44.7660, longitude: -0.2253, altitude: 65),
            descriptionFR: "Circuit vallonné de Gironde, très apprécié des pilotes pour son relief et ses appuis."
        ),
        RallyStageEntry(
            id: "trk_kerlabo",
            name: "Circuit de Kerlabo-Cohiniac",
            rallyName: "FFSA Rallycross",
            region: "Bretagne",
            department: "22",
            category: .publicTrack,
            surface: .mixed,
            difficulty: 4,
            lengthKm: 0.96,
            elevationGainM: 22,
            startName: "Grille Kerlabo",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 48.44194, longitude: -2.94472, altitude: 165),
            waypoints: [GeoCoordinate(latitude: 48.4434, longitude: -2.9428, altitude: 175)],
            finishCoordinate: GeoCoordinate(latitude: 48.4423, longitude: -2.9442, altitude: 165),
            descriptionFR: "Tracé breton sélectif accueillant chaque été une manche du Championnat de France de Rallycross."
        ),
        RallyStageEntry(
            id: "trk_lessay",
            name: "Circuit de Lessay",
            rallyName: "FFSA Rallycross",
            region: "Normandie",
            department: "50",
            category: .publicTrack,
            surface: .mixed,
            difficulty: 3,
            lengthKm: 0.95,
            elevationGainM: 12,
            startName: "Grille Lessay",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 49.22443, longitude: -1.52574, altitude: 25),
            waypoints: [GeoCoordinate(latitude: 49.2260, longitude: -1.5238, altitude: 29)],
            finishCoordinate: GeoCoordinate(latitude: 49.2248, longitude: -1.5252, altitude: 25),
            descriptionFR: "Implanté sur un ancien aérodrome de la Manche : tracé rapide et spectacle garanti."
        ),
        RallyStageEntry(
            id: "trk_chateauroux",
            name: "Circuit de Châteauroux (Les Tourneix)",
            rallyName: "FFSA Rallycross",
            region: "Centre-Val de Loire",
            department: "36",
            category: .publicTrack,
            surface: .mixed,
            difficulty: 3,
            lengthKm: 1.0,
            elevationGainM: 14,
            startName: "Grille Saint-Maur",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 46.75850, longitude: 1.58840, altitude: 155),
            waypoints: [GeoCoordinate(latitude: 46.7600, longitude: 1.5902, altitude: 160)],
            finishCoordinate: GeoCoordinate(latitude: 46.7589, longitude: 1.5889, altitude: 155),
            descriptionFR: "Complexe de Saint-Maur à Châteauroux : manche officielle du Championnat de France de Rallycross."
        ),
        RallyStageEntry(
            id: "trk_mayenne",
            name: "Circuit Maurice Forget (Mayenne)",
            rallyName: "FFSA Rallycross",
            region: "Pays de la Loire",
            department: "53",
            category: .publicTrack,
            surface: .mixed,
            difficulty: 4,
            lengthKm: 1.05,
            elevationGainM: 16,
            startName: "Grille Mayenne",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 48.33200, longitude: -0.67200, altitude: 145),
            waypoints: [GeoCoordinate(latitude: 48.3336, longitude: -0.6700, altitude: 151)],
            finishCoordinate: GeoCoordinate(latitude: 48.3324, longitude: -0.6715, altitude: 145),
            descriptionFR: "Circuit permanent réputé pour sa visibilité totale et ses gros dépassements en Rallycross."
        ),
        RallyStageEntry(
            id: "trk_pont_de_ruan",
            name: "Circuit de Touraine (Pont-de-Ruan)",
            rallyName: "FFSA Rallycross",
            region: "Centre-Val de Loire",
            department: "37",
            category: .publicTrack,
            surface: .mixed,
            difficulty: 3,
            lengthKm: 1.0,
            elevationGainM: 12,
            startName: "Grille Touraine",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 47.27500, longitude: 0.53700, altitude: 70),
            waypoints: [GeoCoordinate(latitude: 47.2764, longitude: 0.5388, altitude: 74)],
            finishCoordinate: GeoCoordinate(latitude: 47.2754, longitude: 0.5375, altitude: 70),
            descriptionFR: "Circuit de Touraine accueillant Rallycross et Fol'Car au cœur de l'Indre-et-Loire."
        ),
        RallyStageEntry(
            id: "trk_lavare",
            name: "Circuit de Lavaré",
            rallyName: "FFSA Rallycross",
            region: "Pays de la Loire",
            department: "72",
            category: .publicTrack,
            surface: .mixed,
            difficulty: 3,
            lengthKm: 1.0,
            elevationGainM: 15,
            startName: "Grille Lavaré",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 48.05833, longitude: 0.66944, altitude: 120),
            waypoints: [GeoCoordinate(latitude: 48.0598, longitude: 0.6712, altitude: 125)],
            finishCoordinate: GeoCoordinate(latitude: 48.0587, longitude: 0.6699, altitude: 120),
            descriptionFR: "Tracé rapide de la Sarthe historique du Rallycross et de l'Autocross français."
        ),
        // --- Autres grands circuits rallye / stages & glace en France ---
        RallyStageEntry(
            id: "trk_issoire",
            name: "Circuit d'Issoire (CEERTA)",
            rallyName: "Piste Publique / Stages",
            region: "Auvergne-Rhône-Alpes",
            department: "63",
            category: .publicTrack,
            surface: .mixed,
            difficulty: 3,
            lengthKm: 2.5,
            elevationGainM: 15,
            startName: "Grille Issoire",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 45.53725, longitude: 3.26499, altitude: 380),
            waypoints: [GeoCoordinate(latitude: 45.5390, longitude: 3.2672, altitude: 385)],
            finishCoordinate: GeoCoordinate(latitude: 45.5376, longitude: 3.2654, altitude: 380),
            descriptionFR: "Centre d'essais asphalte et terre réputé en Auvergne pour la glisse et le perfectionnement."
        ),
        RallyStageEntry(
            id: "trk_magny_cours",
            name: "Circuit de Nevers Magny-Cours",
            rallyName: "Piste Publique / Trackday",
            region: "Bourgogne-Franche-Comté",
            department: "58",
            category: .publicTrack,
            surface: .asphalt,
            difficulty: 4,
            lengthKm: 4.41,
            elevationGainM: 25,
            startName: "Ligne F1",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 46.86522, longitude: 3.16621, altitude: 225),
            waypoints: [GeoCoordinate(latitude: 46.8675, longitude: 3.1695, altitude: 232)],
            finishCoordinate: GeoCoordinate(latitude: 46.8657, longitude: 3.1668, altitude: 225),
            descriptionFR: "Circuit Grand Prix mythique avec pistes Club et Grand Prix ouvertes aux journées roulage."
        ),
        RallyStageEntry(
            id: "trk_lurcy_levis",
            name: "Circuit de Lurcy-Lévis",
            rallyName: "Piste Publique / Trackday",
            region: "Auvergne-Rhône-Alpes",
            department: "03",
            category: .publicTrack,
            surface: .asphalt,
            difficulty: 3,
            lengthKm: 2.6,
            elevationGainM: 10,
            startName: "Grille Lurcy",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 46.71503, longitude: 2.94673, altitude: 225),
            waypoints: [GeoCoordinate(latitude: 46.7172, longitude: 2.9495, altitude: 228)],
            finishCoordinate: GeoCoordinate(latitude: 46.7155, longitude: 2.9472, altitude: 225),
            descriptionFR: "Grandes courbes rapides et dégagements XXL : favori des essais privés et trackdays."
        ),
        RallyStageEntry(
            id: "trk_ferte_gaucher",
            name: "Circuit de La Ferté-Gaucher (LFG)",
            rallyName: "Piste Publique / Trackday",
            region: "Île-de-France",
            department: "77",
            category: .publicTrack,
            surface: .asphalt,
            difficulty: 3,
            lengthKm: 3.6,
            elevationGainM: 15,
            startName: "Paddock LFG",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 48.75783, longitude: 3.28319, altitude: 165),
            waypoints: [GeoCoordinate(latitude: 48.7598, longitude: 3.2856, altitude: 170)],
            finishCoordinate: GeoCoordinate(latitude: 48.7582, longitude: 3.2836, altitude: 165),
            descriptionFR: "Plus grand complexe technique de région parisienne avec tracé lent et rapide."
        ),
        RallyStageEntry(
            id: "trk_abbeville",
            name: "Stadium Automobile d'Abbeville",
            rallyName: "Piste Publique / Trackday",
            region: "Hauts-de-France",
            department: "80",
            category: .publicTrack,
            surface: .mixed,
            difficulty: 3,
            lengthKm: 2.4,
            elevationGainM: 12,
            startName: "Grille Abbeville",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 50.13466, longitude: 1.83231, altitude: 65),
            waypoints: [GeoCoordinate(latitude: 50.1364, longitude: 1.8348, altitude: 68)],
            finishCoordinate: GeoCoordinate(latitude: 50.1350, longitude: 1.8327, altitude: 65),
            descriptionFR: "Circuit du Nord combinant tracé vitesse asphalte et piste école rallye."
        ),
        RallyStageEntry(
            id: "trk_mornay",
            name: "Circuit de Mornay",
            rallyName: "Piste Publique / Trackday",
            region: "Nouvelle-Aquitaine",
            department: "23",
            category: .publicTrack,
            surface: .mixed,
            difficulty: 4,
            lengthKm: 3.0,
            elevationGainM: 45,
            startName: "Grille Mornay",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 46.32067, longitude: 1.92638, altitude: 410),
            waypoints: [GeoCoordinate(latitude: 46.3228, longitude: 1.9288, altitude: 425)],
            finishCoordinate: GeoCoordinate(latitude: 46.3210, longitude: 1.9268, altitude: 410),
            descriptionFR: "Tracé vallonné de la Creuse entouré de murs d'enceinte : ambiance rallye et pistes glisse."
        ),
        RallyStageEntry(
            id: "trk_clastres",
            name: "Circuit de Clastres",
            rallyName: "Piste Publique / Trackday",
            region: "Hauts-de-France",
            department: "02",
            category: .publicTrack,
            surface: .asphalt,
            difficulty: 3,
            lengthKm: 2.0,
            elevationGainM: 10,
            startName: "Grille Clastres",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 49.75665, longitude: 3.21229, altitude: 90),
            waypoints: [GeoCoordinate(latitude: 49.7582, longitude: 3.2145, altitude: 92)],
            finishCoordinate: GeoCoordinate(latitude: 49.7570, longitude: 3.2127, altitude: 90),
            descriptionFR: "Circuit technique apprécié des clubs drift, rallye et trackday dans l'Aisne."
        ),
        RallyStageEntry(
            id: "trk_val_disere",
            name: "Circuit Glace de Val d'Isère",
            rallyName: "Piste Glace / Trophée",
            region: "Auvergne-Rhône-Alpes",
            department: "73",
            category: .publicTrack,
            surface: .mixed,
            difficulty: 4,
            lengthKm: 1.2,
            elevationGainM: 15,
            startName: "Base Glace Val d'Isère",
            finishName: "Ligne d'arrivée",
            startCoordinate: GeoCoordinate(latitude: 45.44908, longitude: 6.98008, altitude: 1850),
            waypoints: [GeoCoordinate(latitude: 45.4508, longitude: 6.9825, altitude: 1855)],
            finishCoordinate: GeoCoordinate(latitude: 45.4495, longitude: 6.9806, altitude: 1850),
            descriptionFR: "Piste hivernale mythique en altitude pour maîtriser la glisse sur glace et neige."
        ),
    ]
}
