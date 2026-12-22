// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VOBSmith",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "VOBSmith", targets: ["VOBSmith"])
    ],
    targets: [
        .target(
            name: "CVOBSmithBridge",
            path: "Sources/CVOBSmithBridge",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-I/opt/homebrew/include", "-I/usr/local/include"])
            ],
            linkerSettings: [
                .unsafeFlags(["-L/opt/homebrew/lib", "-L/usr/local/lib"]),
                .linkedLibrary("mpv"),
                .linkedLibrary("dvdread")
            ]
        ),
        .executableTarget(
            name: "VOBSmith",
            dependencies: ["CVOBSmithBridge"],
            path: "Sources/VOBSmith",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags(["-Xcc", "-I/opt/homebrew/include", "-Xcc", "-I/usr/local/include", "-Xcc", "-DGL_SILENCE_DEPRECATION"])
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-L/opt/homebrew/lib",
                    "-L/usr/local/lib",
                    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks",
                    "-Xlinker", "-rpath", "-Xlinker", "/opt/homebrew/lib"
                ]),
                .linkedFramework("OpenGL"),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Vision"),
                .linkedFramework("UserNotifications")
            ]
        )
    ]
)
