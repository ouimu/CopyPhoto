// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CopyPhoto",
    platforms: [.macOS(.v14)],
    products: [.library(name: "CopyPhotoCore", targets: ["CopyPhotoCore"])],
    targets: [
        .target(name: "CopyPhotoCore"),
        .target(name: "CopyPhotoPlatform", dependencies: ["CopyPhotoCore"]),
        .executableTarget(name: "CopyPhotoApp", dependencies: ["CopyPhotoCore", "CopyPhotoPlatform"]),
        .testTarget(name: "CopyPhotoCoreTests", dependencies: ["CopyPhotoCore"]),
        .testTarget(
            name: "CopyPhotoPlatformTests",
            dependencies: ["CopyPhotoCore", "CopyPhotoPlatform"]
        )
    ]
)
