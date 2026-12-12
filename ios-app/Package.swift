// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ExcalidrawStudioIOS",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(name: "ExcalidrawCore", targets: ["ExcalidrawCore"]),
        .library(name: "ExcalidrawRenderer", targets: ["ExcalidrawRenderer"]),
        .library(name: "ExcalidrawSync", targets: ["ExcalidrawSync"]),
        .library(name: "ExcalidrawAI", targets: ["ExcalidrawAI"]),
        .library(name: "ExcalidrawApp", targets: ["ExcalidrawApp"]),
        .executable(name: "ExcalidrawStudioMac", targets: ["ExcalidrawStudioMac"])
    ],
    targets: [
        .target(
            name: "ExcalidrawCore",
            dependencies: []
        ),
        .target(
            name: "ExcalidrawRenderer",
            dependencies: ["ExcalidrawCore"]
        ),
        .target(
            name: "ExcalidrawSync",
            dependencies: ["ExcalidrawCore"]
        ),
        .target(
            name: "ExcalidrawAI",
            dependencies: ["ExcalidrawCore", "ExcalidrawRenderer", "ExcalidrawSync"]
        ),
        .target(
            name: "ExcalidrawApp",
            dependencies: ["ExcalidrawCore", "ExcalidrawRenderer", "ExcalidrawSync", "ExcalidrawAI"]
        ),
        .executableTarget(
            name: "ExcalidrawStudioMac",
            dependencies: ["ExcalidrawApp", "ExcalidrawCore", "ExcalidrawRenderer", "ExcalidrawSync", "ExcalidrawAI"]
        ),
        .testTarget(
            name: "ExcalidrawCoreTests",
            dependencies: ["ExcalidrawCore"]
        ),
        .testTarget(
            name: "ExcalidrawRendererTests",
            dependencies: ["ExcalidrawRenderer", "ExcalidrawCore"]
        ),
        .testTarget(
            name: "ExcalidrawSyncTests",
            dependencies: ["ExcalidrawSync", "ExcalidrawCore"]
        ),
        .testTarget(
            name: "ExcalidrawAITests",
            dependencies: ["ExcalidrawAI", "ExcalidrawCore", "ExcalidrawRenderer", "ExcalidrawSync"]
        ),
        .testTarget(
            name: "ExcalidrawAppTests",
            dependencies: ["ExcalidrawApp", "ExcalidrawCore", "ExcalidrawSync", "ExcalidrawAI"]
        )
    ]
)
