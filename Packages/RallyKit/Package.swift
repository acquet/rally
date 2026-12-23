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
    ],
    targets: [
        // Phase 1: Pure-Swift Geodesy, Smoothing & Versioned Data Models
        .target(
            name: "CoreGeo",
            dependencies: []
        ),
        // Phase 1: Mathematical Curvature, Segmentation, Elevation, Speed Solver & Custom Waypoints
        .target(
            name: "PaceNoteEngine",
            dependencies: ["CoreGeo"]
        ),
        // Phase 2: Mode 2 Multi-Source Enrichment DAG, Providers, Fusion, Editor & Dry-Run Simulator
        .target(
            name: "Enrichment",
            dependencies: ["CoreGeo", "PaceNoteEngine"]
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
    ]
)
