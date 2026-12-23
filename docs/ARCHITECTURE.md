# Architecture Technique — RallyCopilot iOS (Étape 0)

> **Vision produit** : Application iOS native (Swift 6 / SwiftUI) de copilote de rallye assisté par calcul haute précision, articulée autour de deux modes complémentaires :
> 1. **Mode 1 — Free Ride** : prédiction temps réel à faible latence de la trajectoire la plus probable (*Most Probable Path*) sans destination.
> 2. **Mode 2 — Trajet Enrichi** : pré-calcul haute précision multi-sources (géométrie $C^2$ globale, altimétrie fine / LiDAR, visibilité 3D, contexte météo/ensoleillement, historique Recce IMU, audio préparé), livré sous forme de paquet versionné et utilisable hors réseau.

---

## 1. Améliorations & Compromis d'Ingénierie (vs Spécification Initiale)

Avant l'implémentation, une revue d'architecture senior a permis d'affiner plusieurs choix critiques :

| Sujet | Hypothèse initiale | Amélioration / Compromis retenu | Justification |
| :--- | :--- | :--- | :--- |
| **Découpage SPM** | 9 Swift Packages locaux séparés | **1 Swift Package local (`RallyKit`) contenant des targets découplées** (`CoreGeo`, `PaceNoteEngine`, `SensorFusion`, `Enrichment`, `AudioCoDriver`, `Telemetry`, `RecceIMU`) + 1 cible App iOS (`RallyCopilotApp`) | Évite la friction de graphes multi-packages dans Xcode tout en gardant une isolation stricte des dépendances. Les targets pure-Swift (`CoreGeo`, `PaceNoteEngine`, `Telemetry`) compilent sans UIKit/iOS SDK et sont testables sur macOS/Linux/CI. |
| **Pipeline IMU 100 Hz** | `Actor` Swift pur sur chaque sample `CoreMotion` | **Boucle chaude synchrone** sur `OperationQueue` dédié + ring-buffer protégé par `OSAllocatedUnfairLock` (zéro allocation par tick), publiant des snapshots 10–20 Hz aux `Actor`s / `@MainActor` | Un hop `async` d'actor à 100 Hz génère de la gigue d'ordonnancement et de la pression mémoire sous stress thermique. |
| **Lissage géométrique Mode 2** | Clothoïde / arc par morceaux (optimisation non-linéaire) | **Lissage de Whittaker-Henderson d'ordre 3 ($D_3$) adaptatif à la courbure** ($O(N)$ heptadiagonal SPD) + **dérivation Savitzky-Golay du cap déroulé $\theta(s)$** | Une clothoïde a $\theta(s)$ quadratique et un arc a $\theta(s)$ linéaire : dériver $\theta(s)$ par polynôme cubique est **exact sans biais sur les arcs ET les clothoïdes**, élimine 98 % du bruit OSM tout en préservant les épingles $R=10\text{ m}$ à $<2\,\%$ d'erreur en $<2\text{ ms}$ pour 20 km. |
| **Physique du modèle vitesse** | Formule avec signe `- g sin(α)` au freinage et dépendance circulaire dans `g_eff` | **Correction du signe de pente (`+ g sin(α)` au freinage : la montée aide, la descente pénalise)** + **résolution analytique fermée de $v_{\text{lat}}$ couplée à $z''(s)$** + **plafonnement de $g_{\text{eff}} \le 1.3\,g$** en compression | Évite un bug physique majeur en descente (freinage annoncé trop tard !) et stabilise le solveur sur crêtes/compressions fortes. |
| **Notation 6→1 & micro-courbes** | Seuil basé uniquement sur $R_{\min}$ | **Rayon effectif corrigé par marge de voie** $R_{\text{eff}} = R_{90} + \frac{e}{1-\cos(\Delta\theta/2)}$ (pour $\Delta\theta < 45^\circ$) + filtre d'angle minimal ($\Delta\theta \ge 12^\circ$) | Empêche une inflexion de $14^\circ$ ($R=45\text{ m}$) d'être annoncée « Droite 3 » alors qu'elle se passe à fond en restant dans sa voie. |
| **Détection dos-d'âne / crêtes** | Un seul filtrage altimétrique | **Analyse altimétrique multi-échelle** : échelle macro ($L_c \approx 34\text{ m}$) pour crêtes/délestages/compressions/ruptures de pente + résidu passe-haut micro-échelle (activé uniquement si résolution altimétrique $\le 3\text{ m}$) pour dos-d'âne/bosses | Un seul filtre soit laisse passer le bruit SRTM 30 m (faux dos-d'âne), soit efface les vrais dos-d'âne de 6 m en LiDAR HD. |
| **Backend Mode 2** | Gros cluster FastAPI + PostGIS + GDAL + PDAL + Celery + Valhalla dès le jour 1 | **Architecture progressive 2 niveaux partageant le même contrat `EnrichedRoutePackage`** : **Niveau 1 (MVP autonome sur iPhone)** via `BGProcessingTask` + APIs ouvertes (IGN Géoplateforme MNT/MNS 1 m, OSM/Valhalla public ou cache, Open-Meteo, géométrie solaire locale) → **Niveau 2 (Production serveur optionnel)** FastAPI + worker `arq` + COG IGN/Copernicus + Panoramax VLM | Démarre à 0 € d'infrastructure sans réécriture future. Exploite les MNT/MNS dérivés LiDAR HD (COG 0,5–1 m) plutôt que de streamer des gigaoctets de nuages `.laz` bruts. Dévers transversal marqué expérimental (exige LiDAR haute densité $\ge 10\text{ pts/m}^2$). |
| **Audio copilote** | TTS neuronal pré-généré par trajet en Mode 2 | **Banque embarquée de ~120 clips vocaux français haute qualité** (2 intensités prosodiques : normal / urgent, ~6 Mo AAC/Opus) assemblés sans latence par `AVAudioEngine` (Mode 1 & 2) + pré-synthèse optionnelle uniquement pour les notes personnalisées / noms de lieux + fallback `AVSpeechSynthesizer` | Zéro coût cloud TTS, zéro latence, cadence rallye authentique, et compression instantanée pour le *Too Late Guard*. |
| **Conformité App Store & CarPlay** | CarPlay + chronométrage en direct | **Séparation stricte UI Route Ouverte (lecture de route défensive, delta chrono masqué par défaut)** vs **Mode Session / Circuit** + architecture prête CarPlay derrière protocole (entitlement Apple soumis à validation) | Réduit le risque de rejet App Store Review (sécurité routière) tout en répondant aux besoins piste/spéciale fermée. |
| **Appels personnalisés par Waypoints GPS** | Notes générées + édition simple | **Système dédié `CustomCallWaypoint` + `CustomCallTriggerEngine`** : l'utilisateur dépose un ou plusieurs waypoints sur la carte, rédige librement un ou plusieurs calls vocaux par waypoint, choisit la directionnalité (tout sens ou sens d'approche ±55°), le déclenchement (anticipation dynamique liée à la vitesse + latence BT, distance fixe ou rayon) et la portée (**Global** actif en Free Ride + Mode 2, ou **Spécifique au trajet** exporté dans `.rallypack`) | Rend l'app immédiatement personnalisable comme un vrai carnet de notes de copilote, sans faux déclenchements sur routes parallèles ni lacets superposés. |

---

## 2. Arborescence du Projet

```text
RallyApp/
├── docs/
│   └── ARCHITECTURE.md                     # Ce document (Étape 0)
├── .github/
│   └── workflows/
│       └── swift-ci.yml                    # CI macOS exécutant `swift test` automatiquement
├── Packages/
│   └── RallyKit/                           # Package Swift 6.0 modulaire (Multi-targets)
│       ├── Package.swift
│       ├── Sources/
│       │   ├── CoreGeo/                    # [Phase 1] WGS84<->ENU, rééchantillonnage, lissage SG & Whittaker D3, modèles Codable versionnés, parseur GPX
│       │   ├── PaceNoteEngine/             # [Phase 1] Courbure, segmentation 6->1, modificateurs, altimétrie multi-échelle, solveur vitesse Kamm, formateur FR/i18n
│       │   ├── Enrichment/                 # [Phase 2] DAG asynchrone, connecteurs OSM / Elevation (IGN/Copernicus) / Contexte (Météo/Soleil) / Vision, fusion & confiance, simulation
│       │   ├── SensorFusion/               # [Phase 3] EKF 6-états, calibration R_{phone->car}, HMM map-matching, PositionSource (CoreLocation + BLE NMEA/UBX), FreeRide MPP
│       │   ├── AudioCoDriver/              # [Phase 4] Anticipation dynamique + compensation BT, chunker, file P0-P3, Too Late Guard, ClipStitcher + AVSpeech fallback
│       │   ├── Telemetry/                  # [Phase 5] Portes géodésiques orientées, interpolation sous-seconde, delta recalé par distance, stats PB/Théorique, export CSV/GPX/VBO
│       │   └── RecceIMU/                   # [Phase 6] Filtres passe-bande/passe-bas, proxy IRI, rejet faux positifs, clustering spatial DBSCAN multi-passages
│       └── Tests/
│           ├── CoreGeoTests/               # Tests projections, rééchantillonnage, GPX, précision lissage
│           ├── PaceNoteEngineTests/        # Courbes synthétiques + fixture GPX réaliste (Col de Turini)
│           ├── EnrichmentTests/            # [Phase 2]
│           ├── SensorFusionTests/          # [Phase 3]
│           ├── AudioCoDriverTests/         # [Phase 4]
│           ├── TelemetryTests/             # [Phase 5]
│           └── RecceIMUTests/              # [Phase 6]
├── App/                                    # [Phases 4–6] Cible Xcode iOS (SwiftUI OLED, LiveActivity, CarPlay)
│   ├── RallyCopilotApp/
│   ├── RallyLiveActivityExtension/
│   └── Resources/
│       └── AudioPacks/fr-FR/               # Clips prosodiques normal / urgent
└── Backend/                                # [Optionnel Niveau 2] Service d'enrichissement lourd
    ├── app/                                # Python FastAPI + arq worker
    ├── providers/                          # Rasterio COG (IGN LiDAR MNT/MNS), Valhalla, Panoramax
    └── docker-compose.yml                  # API + Redis + Valhalla (PostGIS uniquement si agrégation multi-utilisateurs)
```

---

## 3. Diagramme des Flux : Mode 1 (Free Ride) vs Mode 2 (Trajet Enrichi)

```text
====================================================================================================
MODE 1 : FREE RIDE (Temps réel / Latence cible < 150 ms)
====================================================================================================

[CoreLocation 1Hz / BLE GPS 10-25Hz] + [CoreMotion 50-100Hz]
                         │
                         ▼ (Lock-free ring buffer -> EKF 6-états + Calibration Axes)
            [VehicleKinematicState] (p_x, p_y, v, ψ, a_long, a_lat, a_vert, incertitude)
                 │                                              │
                 ├──► [RecceIMU Passif]                         ▼
                 │    (détection bosses -> GRDB)   [LocalGraphCache (Tuiles H3/Slippy 2-5 km)]
                 │                                              │
                 │                                              ▼
                 │                                 [MostProbablePath (MPP 400-800 m)]
                 │                                  (score: ref, classe, déflexion, historique)
                 │                                              │
                 │                                              ▼
                 │                                 [PaceNotePipeline (.fast / Savitzky-Golay)]
                 │                                  + fusion bosses locales Recce
                 │                                              │
                 └─────────────────────────┬────────────────────┘
                                           ▼
                   [CoDriverAudioEngine] (d_call + comp. BT + File P0..P3 + Too Late Guard)
                                           │
                                           ▼
                      [AVAudioEngine ClipStitcher] + [HUD OLED / Dynamic Island]


====================================================================================================
MODE 2 : TRAJET ENRICHI (Pré-calcul haute précision / Hors-ligne natif)
====================================================================================================

[Entrée: A->B / Boucle sinueuse / GPX / Trace Free Ride]
                         │
                         ▼
               [EnrichmentOrchestrator] (DAG asynchrone local BGProcessingTask ou Backend FastAPI)
        ┌────────────────┼────────────────┬────────────────────┬──────────────────────┐
        ▼                ▼                ▼                    ▼                      ▼
  [OSMProvider]   [ElevationProvider] [ContextProvider] [RecceLocalStore]    [VisionProvider*]
  Tags route,     IGN MNT/MNS 1m ->   Open-Meteo +      Bosses/chocs IMU     Panoramax/Mapillary
  surface,        Copernicus 30m ->   Azimut solaire +  clusterisés DBSCAN   (*optionnel serveur)
  largeur, ponts  Raycasting 3D LOS   Ombrage sous-bois (multi-passages)     panneaux/bords
        └────────────────┼────────────────┴────────────────────┴──────────────────────┘
                         ▼
          [PaceNotePipeline (.highPrecision / Whittaker D3 adaptatif + Multi-échelle Z)]
           -> Courbure C², Segmentation 6->1, Solveur Vitesse Forward-Backward (Kamm)
                         ▼
          [HazardFusionEngine] (Déduplication spatiale 8-20 m + Score de confiance + SourceStatus)
                         ▼
          [EnrichedRoutePackage v1] (Signé SHA-256, stocké GRDB + binaire local)
                         │
        ┌────────────────┴──────────────────────┐
        ▼                                       ▼
 [Écran Briefing & Édition]              [Mode Simulation / Dry Run]
 (Verrou isManuallyEdited,               (Lecture virtuelle à 1x-4x
  tableau complétude sources)             pour valider timing & calls)
        │
        ▼ (Départ réel — 100 % autonome sans réseau)
 [EKF + Map-Matching 1D sur s(t)] ──► [CoDriverAudioEngine] + [TelemetrySegments (Portes & Delta)]
```

---

## 4. Bibliothèques Recommandées & Formats de Stockage

### Côté iOS (`RallyKit` + `RallyCopilotApp`)
| Besoin | Bibliothèque recommandée | Raison |
| :--- | :--- | :--- |
| **Base locale & spatiale** | `GRDB.swift` (SQLite + R-Tree + FTS) | Transactions rapides, requêtes spatiales R-Tree pour les tuiles/dangers Recce, migrations propres, compatible Swift 6. |
| **Cartographie vectorielle** | `MapLibre Native for iOS` (abstraction `MapProvider`) | Rendu GPU fluide, styles sombres OLED personnalisables, polylignes colorées par sévérité, cache offline MBTiles/PMTiles. `MapKit` en fallback rapide. |
| **Calcul numérique (optionnel)** | `Accelerate` (`vDSP`) côté Apple | Accélération SIMD sur iPhone tout en gardant des implémentations pure-Swift dans `CoreGeo`/`PaceNoteEngine` pour portabilité tests. |
| **Crypto / Checksums** | `CryptoKit` (SHA-256) sur Apple + fallback pure-Swift SHA-256 | Vérification d'intégrité des `EnrichedRoutePackage`. |
| **GPS Externe BLE** | `CoreBluetooth` + parseur NMEA 0183 / UBX natif | Zéro dépendance tierce, contrôle fin de la latence (RaceBox Mini / u-blox 10–25 Hz). |
| **Formats de paquet** | `.rallypack` (archive ZIP contenant `manifest.json`, `route.json` ou Protobuf/CBOR binaire compressé zlib, `audio/` optionnel) | Ouvert, versionné (`schemaVersion`), facilement partageable via AirDrop/Fichiers. |

### Côté Backend Optionnel (Niveau 2)
- **API & Worker** : Python 3.12+ / FastAPI + `arq` (Redis) avec suivi SSE (`Server-Sent Events`, plus simple et résilient sur mobile que WebSockets).
- **Routage** : Valhalla (natif pour coût personnalisé « route sinueuse » et map-matching Meili HMM).
- **Altimétrie & Visibilité 3D** : `rasterio` sur Cloud Optimized GeoTIFFs (IGN MNT/MNS 1 m en France, Copernicus GLO-30 ailleurs) + `numpy`/`scipy`.

---

## 5. Stratégie APIs, Licences & Fallbacks

| Couche | Source primaire | Fallback 1 | Fallback 2 | Contraintes / Licences |
| :--- | :--- | :--- | :--- | :--- |
| **Graphe routier** | Instance Valhalla / extrait Geofabrik (ou Overpass dédié) | Overpass public avec rate-limit + cache disque agressif (TTL 14 j) | Tracé GPX brut sans attributs | Attribution obligatoire **© OpenStreetMap contributors (ODbL)**. Jamais de polling continu sur Overpass public. |
| **Altimétrie (FR)** | IGN Géoplateforme MNT/MNS LiDAR HD (0,5–1 m) / RGE ALTI 1 m | Copernicus DEM GLO-30 (30 m) | Altimétrie GPX / GPS lissée | Licence Ouverte Etalab 2.0 (IGN) — attribution IGN requise. |
| **Altimétrie (Monde)** | Copernicus GLO-30 / Mapzen Terrarium tiles | SRTM 30 m | Altimétrie GPX / GPS | Cache par tuile altimétrique pour éviter les re-téléchargements. |
| **Météo** | Open-Meteo API (gratuit non-commercial / plan pro) | Cache météo récent (< 3 h) | Profil d'adhérence manuel | Prévoir timeout court (4 s) : une panne météo ne bloque jamais la compilation. |
| **Street-Level** | Panoramax (FR) / Mapillary (Monde) *(backend niveau 2)* | Désactivé (statut `.unavailable`) | — | Conserver `capturedAt` sur chaque détection ; dépondération linéaire au-delà de 12 mois, rejet au-delà de 4 ans. |

---

## 6. Gestion Thermique, Batterie & Sécurité Routière

1. **Dégradation gracieuse thermique (`ProcessInfo.thermalState`)** :
   - `.nominal` / `.fair` : carte 60 fps, recalcul complet.
   - `.serious` : carte bridée à 20 fps, désactivation des animations secondaires / graphiques télémétriques temps réel, baisse luminosité HUD recommandée.
   - `.critical` : bascule en mode **HUD minimaliste noir OLED** (flèche + note géante + distance uniquement, carte coupée), **GPS + EKF + Audio 100 % préservés**.
2. **Avertissement & Responsabilité** :
   - Écran d'avertissement explicite au premier lancement + distinction visuelle claire **Route Ouverte** (priorité sécurité/visibilité, delta chrono masqué par défaut) vs **Session / Circuit**.

---

## 7. Estimation de Complexité par Module & Plan Incrémental

| Phase | Modules | Complexité | Statut |
| :--- | :--- | :--- | :--- |
| **Étape 0** | Architecture, contrats de données, CI | Moyenne | **Livrée** |
| **Phase 1** | `CoreGeo` + `PaceNoteEngine` + tests unitaires + GPX réaliste | Élevée (cœur mathématique) | **Livrée** |
| **Phase 2** | `Enrichment` (DAG, OSM, IGN/Copernicus, Soleil/Météo, Vision, Fusion, Éditeur, Dry-Run) | Élevée | **Livrée** |
| **Phase 3** | `SensorFusion` (EKF, calibration axes, NMEA 0183, HMM, FreeRide MPP) | Très élevée | **Livrée** |
| **Phase 4** | `AudioCoDriver` + `App/RallyCopilotApp` (Anticipation BT, Chunker, HUD OLED, Carte & Waypoints, `.ipa` CI) | Élevée | **Livrée** |
| **Phase 5** | `Telemetry` (Portes géodésiques, interpolation sous-seconde, delta, PB/Théorique, exports CSV/GPX/VBO) | Moyenne | **Livrée** |
| **Phase 6** | `RecceIMU` (DSP bi-bande bosses, proxy IRI, DBSCAN multi-passages, tags rapides) | Moyenne-Élevée | **Livrée** |

> **Note environnement de développement** : Les cibles algorithmiques pure-Swift (`CoreGeo`, `PaceNoteEngine`, `Telemetry`, `RecceIMU`) sont 100 % indépendantes d'UIKit/iOS SDK et exécutables via `swift test` sur macOS, Linux, Windows (avec la toolchain Swift 6) ou via le workflow GitHub Actions fourni (`.github/workflows/swift-ci.yml`). La compilation de l'application iOS complète (`RallyCopilotApp`) nécessitera Xcode 16+ sur macOS.
