// swift-tools-version:5.9
import PackageDescription
import Foundation

// A regular SwiftPM build (including library consumers) has no Rust dependency.
let rust = ProcessInfo.processInfo.environment["GLUE_WITH_RUST"] == "1"
let archive = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("RustCore/target/release/libglue_core.a").path
let panelFlags: [SwiftSetting] = rust ? [.define("GLUE_RUST")] : []

let package = Package(
    name: "glue",
    platforms: [.macOS("15.0")],
    products: [.library(name: "GlueCore", targets: ["GlueCore"])],
    targets: [
        .target(name: "GlueBridge"),
        .target(name: "GlueCore", dependencies: rust ? ["GlueBridge"] : [],
                swiftSettings: panelFlags, linkerSettings: rust ? [.unsafeFlags([archive])] : []),
        .testTarget(name: "GlueCoreTests", dependencies: ["GlueCore"], swiftSettings: panelFlags),
        // Sparkle's own package clones its whole history; the release zip is the same framework.
        .binaryTarget(
            name: "Sparkle",
            url: "https://github.com/sparkle-project/Sparkle/releases/download/2.10.0/Sparkle-for-Swift-Package-Manager.zip",
            checksum: "17e28312b8e18ab7cdbbe09a6fb28cc55a5479ec6c371dbc07cdecd2a14fd959"
        ),
        .executableTarget(name: "glue", dependencies: ["Sparkle", "GlueCore"], path: "Sources/glue", swiftSettings: panelFlags,
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
        .testTarget(name: "glueTests", dependencies: ["glue", "GlueCore"], swiftSettings: panelFlags)
    ]
)
