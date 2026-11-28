// swift-tools-version:5.9
// Home Server for Mac, built with SwiftPM (./build-app.sh) — no Xcode project
// needed. The iPhone/iPad app is built from project.yml (XcodeGen) instead.
import PackageDescription

let package = Package(
    name: "HomeServer",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "HomeServer",
            path: "Sources",
            exclude: ["iOS"]
        ),
    ]
)
