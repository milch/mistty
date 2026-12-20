// swift-tools-version: 6.0
import Foundation
import PackageDescription

let vtSlice = "vendor/ghostty/zig-out/lib/ghostty-vt.xcframework/macos-arm64_x86_64"
let vtPath = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(vtSlice).path
let vtHeaders: [SwiftSetting] = [.unsafeFlags(["-Xcc", "-I\(vtPath)/Headers"])]

let package = Package(
    name: "Mistty",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "misttyd", targets: ["MisttyDaemon"]),
    ],
    dependencies: [
        .package(url: "https://github.com/LebJe/TOMLKit", from: "0.6.0"),
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.3.0"),
        .package(url: "https://github.com/pointfreeco/swift-snapshot-testing", from: "1.17.0"),
    ],
    targets: [
        .systemLibrary(
            name: "GhosttyVt",
            path: "\(vtSlice)/Headers"
        ),
        .target(
            name: "MisttyPTY", path: "MisttyPTY"
        ),
        .target(
            name: "MisttyDaemonCore",
            dependencies: ["GhosttyVt", "MisttyShared", "MisttyPTY"],
            path: "MisttyDaemonCore",
            swiftSettings: vtHeaders,
            linkerSettings: [
                .unsafeFlags(["\(vtPath)/libghostty-vt.a"]),
            ]
        ),
        .executableTarget(
            name: "MisttyDaemon",
            dependencies: ["MisttyDaemonCore", "MisttyShared"],
            path: "MisttyDaemon",
            swiftSettings: vtHeaders
        ),
        .target(
            name: "MisttyShared",
            dependencies: [
                .product(name: "TOMLKit", package: "TOMLKit"),
            ],
            path: "MisttyShared"
        ),
        .executableTarget(
            name: "Mistty",
            dependencies: [
                "GhosttyKit",
                "MisttyShared",
                .product(name: "TOMLKit", package: "TOMLKit"),
            ],
            path: "Mistty",
            exclude: ["Resources/Info.plist", "Resources/AppIcon.icns"],
            resources: [
                .process("Resources/Fonts"),
            ],
            linkerSettings: [
                .linkedLibrary("c++"),
                .linkedFramework("Carbon"),
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Mistty/Resources/Info.plist",
                ]),
            ]
        ),
        .binaryTarget(
            name: "GhosttyKit",
            path: "vendor/ghostty/macos/GhosttyKit.xcframework"
        ),
        .executableTarget(
            name: "MisttyCLI",
            dependencies: [
                "MisttyShared",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            path: "MisttyCLI",
            linkerSettings: [
                // Embed Mistty's Info.plist into the mach-o `__TEXT,__info_plist`
                // section so `mistty-cli version` can report a version number
                // even when the binary is invoked from outside the .app (e.g.
                // a bare copy on $PATH, or `.build/debug/MisttyCLI`).
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Mistty/Resources/Info.plist",
                ]),
            ]
        ),
        .testTarget(
            name: "MisttyTests",
            dependencies: [
                "Mistty",
                "MisttyShared",
                .product(name: "SnapshotTesting", package: "swift-snapshot-testing"),
            ],
            path: "MisttyTests",
            exclude: ["Snapshots/__Snapshots__"]
        )
    ]
)
