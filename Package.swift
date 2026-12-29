// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "MusePad",
    platforms: [.iOS(.v17), .macOS(.v14)],
    targets: [
        .target(name: "MusePad", path: "MusePad",
                exclude: ["Art.xcassets", "ja.lproj", "en.lproj", "PrivacyInfo.xcprivacy"]),
        .testTarget(name: "MusePadTests", dependencies: ["MusePad"], path: "MusePadTests")
    ]
)
