// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Dockside",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Dockside",
            path: "Sources/Dockside",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        .testTarget(
            name: "DocksideTests",
            dependencies: ["Dockside"],
            path: "Tests/DocksideTests"
        ),
    ]
)
