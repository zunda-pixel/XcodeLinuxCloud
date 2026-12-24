// swift-tools-version: 6.4

import PackageDescription

let package = Package(
  name: "XcodeLinuxCloud",
  platforms: [.macOS(.v14)],
  products: [
    .library(name: "XcodeLinuxCloudCore", targets: ["XcodeLinuxCloudCore"])
  ],
  dependencies: [
    .package(url: "https://github.com/apple/swift-certificates.git", from: "1.23.1"),
    .package(url: "https://github.com/apple/swift-crypto.git", from: "5.4.0"),
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.106.1"),
    .package(url: "https://github.com/apple/swift-nio-extras.git", from: "1.35.5"),
    .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.39.1"),
    .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.29.0"),
    .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.37.1"),
  ],
  targets: [
    .target(
      name: "XcodeLinuxCloudCore",
      dependencies: [.product(name: "Crypto", package: "swift-crypto")]
    ),
    .testTarget(
      name: "XcodeLinuxCloudCoreTests",
      dependencies: ["XcodeLinuxCloudCore"]
    ),
    .target(
      name: "XcodeLinuxCloudCoordinator",
      dependencies: [
        "XcodeLinuxCloudCore",
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "Hummingbird", package: "hummingbird"),
        .product(name: "HummingbirdCore", package: "hummingbird"),
        .product(name: "HummingbirdTLS", package: "hummingbird"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOFoundationCompat", package: "swift-nio"),
        .product(name: "NIOHTTPTypes", package: "swift-nio-extras"),
        .product(name: "NIOSSL", package: "swift-nio-ssl"),
        .product(name: "X509", package: "swift-certificates"),
      ]
    ),
    .testTarget(
      name: "XcodeLinuxCloudCoordinatorTests",
      dependencies: [
        "XcodeLinuxCloudCoordinator",
        .product(name: "AsyncHTTPClient", package: "async-http-client"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "NIOSSL", package: "swift-nio-ssl"),
      ]
    ),
  ]
)
