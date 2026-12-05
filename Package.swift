// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "Blend",
    products: [
        .library(name: "BlendCore", targets: ["BlendCore"]),
        .executable(name: "blend-audio", targets: ["BlendCLI"]),
        .executable(name: "blend-gui", targets: ["BlendGUI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/makoni/swift-adwaita.git", exact: "2.1.1"),
    ],
    targets: [
        .target(name: "BlendCore"),
        .executableTarget(name: "BlendCLI", dependencies: ["BlendCore"]),
        .executableTarget(
            name: "BlendGUI",
            dependencies: ["BlendCore", .product(name: "Adwaita", package: "swift-adwaita")]
        ),
        .testTarget(name: "BlendCoreTests", dependencies: ["BlendCore"]),
    ],
    swiftLanguageModes: [.v6]
)
