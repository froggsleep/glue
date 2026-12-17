// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "CoreHost",
    platforms: [.macOS("15.0")],
    dependencies: [.package(name: "glue", path: "../..")],
    targets: [.executableTarget(name: "CoreHost", dependencies: [.product(name: "GlueCore", package: "glue")])]
)
