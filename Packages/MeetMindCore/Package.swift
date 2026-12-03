// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MeetMindCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "MeetMindCore", targets: ["MeetMindCore"]),
    ],
    targets: [
        .target(
            name: "MeetMindCore",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .testTarget(
            name: "MeetMindCoreTests",
            dependencies: ["MeetMindCore"]
        ),
    ]
)
