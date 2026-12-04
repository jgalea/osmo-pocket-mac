// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "osmo-pocket-mac",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "PocketKit", targets: ["PocketKit"]),
        .executable(name: "pocket", targets: ["pocket"]),
    ],
    dependencies: [
        .package(url: "https://github.com/erik-sutton95/OpenCine.git",
                 revision: "cb2c8653cdbe084fab6d3dd41fa4c36b7a3715d2"),
    ],
    targets: [
        .target(
            name: "PocketKit",
            dependencies: [.product(name: "OpenCineDJI", package: "OpenCine")]
        ),
        .executableTarget(
            name: "pocket",
            dependencies: ["PocketKit"],
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                    "-Xlinker", "Support/Info.plist",
                ])
            ]
        ),
        .testTarget(
            name: "PocketKitTests",
            dependencies: ["PocketKit", .product(name: "OpenCineDJI", package: "OpenCine")]
        ),
    ]
)
