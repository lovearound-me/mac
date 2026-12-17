// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Needed",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.4")
    ],
    targets: [
        // The signal handlers: C, so they do only async-signal-safe work (Crash.swift).
        .target(name: "CrashGuard", path: "Sources/CrashGuard"),
        .executableTarget(
            name: "Needed",
            dependencies: ["CrashGuard", .product(name: "Sparkle", package: "Sparkle")],
            path: "Sources/Needed",
            // build.sh puts Sparkle.framework in Contents/Frameworks.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        // Only `swift test` builds it, never build.sh.
        .testTarget(name: "NeededTests", dependencies: ["Needed"], path: "Tests/NeededTests")
    ]
)
