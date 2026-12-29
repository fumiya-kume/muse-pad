// swift-tools-version: 5.9
import PackageDescription

// This package exercises portable domain logic on Linux and macOS.
// The iPad app and its iOS-only tests use the Xcode project.
let package = Package(
    name: "MuseRooms",
    platforms: [.macOS(.v13), .iOS(.v17)],
    targets: [
        .target(name: "MuseRooms", path: "MuseRooms", sources: ["Core"]),
        .testTarget(name: "MuseRoomsTests", dependencies: ["MuseRooms"], path: "Tests", sources: ["Core"])
    ]
)
