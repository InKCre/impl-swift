// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "InKCre", platforms: [.macOS(.v15)],
    products: [.executable(name: "InKCre", targets: ["InKCreApp"])],
    dependencies: [
        .package(path: "Packages/PeerCore"),
        .package(path: "extensions/local-files"),
    ],
    targets: [
        .executableTarget(
            name: "InKCreApp",
            dependencies: [
                .product(name: "PeerCore", package: "PeerCore"),
                .product(name: "PeerMacUI", package: "PeerCore"),
                .product(name: "LocalFilesMac", package: "local-files"),
            ]),
        .testTarget(
            name: "LocalFilesTests",
            dependencies: [
                .product(name: "LocalFiles", package: "local-files"),
                .product(name: "LocalFilesMac", package: "local-files"),
                .product(name: "PeerCore", package: "PeerCore"),
            ], path: "Tests/LocalFilesTests"),
        .testTarget(name: "HostTests", dependencies: ["InKCreApp"], path: "Tests/HostTests"),
    ]
)
