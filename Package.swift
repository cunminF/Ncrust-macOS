// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "NcrustMacOS",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "NcrustCrypto", targets: ["NcrustCrypto"]),
        .library(name: "NcrustCore", targets: ["NcrustCore"]),
        .library(name: "NcrustNetwork", targets: ["NcrustNetwork"]),
        .library(name: "NcrustPlaylist", targets: ["NcrustPlaylist"]),
        .executable(name: "NcrustApp", targets: ["NcrustApp"])
    ],
    targets: [
        .target(
            name: "NcrustCrypto",
            dependencies: []
        ),
        .target(
            name: "NcrustCore",
            dependencies: []
        ),
        .target(
            name: "NcrustNetwork",
            dependencies: ["NcrustCrypto", "NcrustCore"]
        ),
        .target(
            name: "NcrustOffline",
            dependencies: ["NcrustCore", "NcrustCrypto", "NcrustNetwork"]
        ),
        .target(
            name: "NcrustAudioMatch",
            dependencies: ["NcrustCore", "NcrustCrypto", "NcrustNetwork"]
        ),
        .target(
            name: "NcrustPlaylist",
            dependencies: ["NcrustCore", "NcrustNetwork"]
        ),
        .executableTarget(
            name: "NcrustApp",
            dependencies: ["NcrustCore", "NcrustCrypto", "NcrustNetwork", "NcrustOffline", "NcrustAudioMatch", "NcrustPlaylist"],
            resources: [
                .copy("Resources/audio_match")
            ]
        ),
        .testTarget(
            name: "NcrustCryptoTests",
            dependencies: ["NcrustCrypto"]
        ),
        .testTarget(
            name: "NcrustCoreTests",
            dependencies: ["NcrustCore"]
        ),
        .testTarget(
            name: "NcrustNetworkTests",
            dependencies: ["NcrustNetwork"]
        ),
        .testTarget(
            name: "NcrustOfflineTests",
            dependencies: ["NcrustOffline"]
        ),
        .testTarget(
            name: "NcrustAudioMatchTests",
            dependencies: ["NcrustAudioMatch"]
        ),
        .testTarget(
            name: "NcrustAppTests",
            dependencies: ["NcrustApp"]
        ),
        .testTarget(
            name: "NcrustPlaylistTests",
            dependencies: ["NcrustPlaylist", "NcrustCore", "NcrustNetwork", "NcrustCrypto"]
        )
    ],
    swiftLanguageModes: [.v5]
)
