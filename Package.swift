// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Guffy",
    platforms: [.macOS("13.3")],
    targets: [
        // Reads files, checks the fit, runs the engine. No window code, so it also builds on Linux.
        .target(name: "GuffyCore"),
        // The Mac app. Started with a command (`Guffy look file.gguf`) it works in a terminal instead.
        .executableTarget(name: "Guffy", dependencies: ["GuffyCore"], exclude: ["ui"]),
        .testTarget(name: "GuffyCoreTests", dependencies: ["GuffyCore"]),
    ]
)
