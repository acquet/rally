// swift-tools-version: 6.0
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "RallyKit",
    defaultLocalization: "fr",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "CoreGeo", targets: ["CoreGeo"]),
        .library(name: "PaceNoteEngine", targets: ["PaceNoteEngine"]),
        .library(name: "Enrichment", targets: ["Enrichment"]),
        .library(name: "SensorFusion", targets: ["SensorFusion"]),
        .library(name: "AudioCoDriver", targets: ["AudioCoDriver"]),
        .library(name: "Telemetry", targets: ["Telemetry"]),
        .library(name: "RecceIMU", targets: ["RecceIMU"]),
    ],
    targets: [
        // Phase 1: Pure-Swift Geodesy, Smoothing, Versioned Models & Projects
        .target(
            name: "CoreGeo",
            dependencies: []
        ),
        // Phase 1: Curvature, Segmentation, Elevation, Speed Solver & Custom Waypoints
        .target(
            name: "PaceNoteEngine",
            dependencies: ["CoreGeo"]
        ),
        // Phase 2: Mode 2 Multi-Source Enrichment DAG, Providers, Fusion, Editor & Dry-Run
        .target(
            name: "Enrichment",
            dependencies: ["CoreGeo", "PaceNoteEngine"]
        ),
        // Phase 3: 6-State EKF, Axis Calibration, NMEA 0183, HMM Map-Matching & Free Ride MPP
        .target(
            name: "SensorFusion",
            dependencies: ["CoreGeo", "PaceNoteEngine"]
        ),
        // Phase 4: Adaptive Anticipation, BT Compensation, Chunking, Priority Queue & Too Late Guard
        .target(
            name: "AudioCoDriver",
            dependencies: ["CoreGeo", "PaceNoteEngine"]
        ),
        // Phase 5: Geodesic Oriented Gates, Sub-Second Interpolation, Live Delta, PB/Theoretical & Exports
        .target(
            name: "Telemetry",
            dependencies: ["CoreGeo"]
        ),
        // Phase 6: Dual-Band IMU Shock Detection, Rolling IRI Roughness Proxy & Multi-Pass DBSCAN
        .target(
            name: "RecceIMU",
            dependencies: ["CoreGeo"]
        ),
        // Unit Tests
        .testTarget(
            name: "CoreGeoTests",
            dependencies: ["CoreGeo"]
        ),
        .testTarget(
            name: "PaceNoteEngineTests",
            dependencies: ["CoreGeo", "PaceNoteEngine"],
            resources: [
                .copy("Fixtures"),
            ]
        ),
        .testTarget(
            name: "EnrichmentTests",
            dependencies: ["CoreGeo", "PaceNoteEngine", "Enrichment"]
        ),
        .testTarget(
            name: "SensorFusionTests",
            dependencies: ["CoreGeo", "PaceNoteEngine", "SensorFusion"]
        ),
        .testTarget(
            name: "AudioCoDriverTests",
            dependencies: ["CoreGeo", "PaceNoteEngine", "AudioCoDriver"]
        ),
        .testTarget(
            name: "TelemetryTests",
            dependencies: ["CoreGeo", "Telemetry"]
        ),
        .testTarget(
            name: "RecceIMUTests",
            dependencies: ["CoreGeo", "RecceIMU"]
        ),
        .testTarget(
            name: "PerformanceBenchmarks",
            dependencies: [
                "CoreGeo",
                "PaceNoteEngine",
                "Enrichment",
                "SensorFusion",
                "AudioCoDriver",
                "Telemetry",
                "RecceIMU",
            ]
        ),
    ]
)
