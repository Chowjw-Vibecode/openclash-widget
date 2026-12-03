// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "OpenClashWidget",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "OpenClashWidget", targets: ["OpenClashWidget"]),
        .executable(name: "OpenClashWidgetExtension", targets: ["OpenClashWidgetExtension"])
    ],
    targets: [
        .target(
            name: "SharedKit",
            path: "Sources/Shared"
        ),
        .executableTarget(
            name: "OpenClashWidget",
            dependencies: ["SharedKit"],
            path: "Sources/OpenClashWidget",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Security"),
                .linkedFramework("Network"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("WidgetKit")
            ]
        ),
        .executableTarget(
            name: "OpenClashWidgetExtension",
            dependencies: ["SharedKit"],
            path: "Sources/OpenClashWidgetExtension",
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("WidgetKit"),
                .linkedFramework("AppKit"),
                .unsafeFlags(["-Xlinker", "-e", "-Xlinker", "_NSExtensionMain"])
            ]
        )
    ]
)
