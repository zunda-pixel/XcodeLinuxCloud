// swift-tools-version: 6.4

import PackageDescription

let package = Package(
  name: "XcodeLinuxCloud",
  platforms: [.macOS(.v14)],
  products: [
    .executable(name: "xlc", targets: ["xlc"]),
    .executable(name: "xlc-coordinator", targets: ["xlc-coordinator"]),
    .executable(name: "xlc-runner", targets: ["xlc-runner"]),
    .library(name: "XcodeLinuxCloudCore", targets: ["XcodeLinuxCloudCore"]),
  ],
  dependencies: [
    .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.8.2"),
    .package(url: "https://github.com/apple/swift-certificates.git", from: "1.23.1"),
    .package(url: "https://github.com/apple/swift-crypto.git", from: "5.4.0"),
    .package(url: "https://github.com/apple/swift-http-types.git", from: "1.9.0"),
    .package(url: "https://github.com/apple/swift-log.git", from: "1.18.0"),
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.106.1"),
    .package(url: "https://github.com/apple/swift-nio-extras.git", from: "1.35.5"),
    .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.39.1"),
    .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.29.0"),
    .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.37.1"),
    .package(url: "https://github.com/swift-server/swift-service-lifecycle.git", from: "2.13.0"),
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
    .executableTarget(
      name: "xlc-coordinator",
      dependencies: [
        "XcodeLinuxCloudCommandLine",
        "XcodeLinuxCloudCoordinator",
        "XcodeLinuxCloudCore",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
        .product(name: "Logging", package: "swift-log"),
      ]
    ),
    .target(name: "XcodeLinuxCloudFiles"),
    .target(
      name: "XcodeLinuxCloudClient",
      dependencies: [
        "XcodeLinuxCloudCore",
        "XcodeLinuxCloudFiles",
        .product(name: "AsyncHTTPClient", package: "async-http-client"),
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOFoundationCompat", package: "swift-nio"),
        .product(name: "NIOHTTP1", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "NIOSSL", package: "swift-nio-ssl"),
      ]
    ),
    .executableTarget(
      name: "xlc",
      dependencies: [
        "XcodeLinuxCloudClient",
        "XcodeLinuxCloudCommandLine",
        "XcodeLinuxCloudCore",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
      ]
    ),
    .target(
      name: "XcodeLinuxCloudCommandLine",
      dependencies: [
        "XcodeLinuxCloudClient",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
      ]
    ),
    .executableTarget(
      name: "xlc-runner",
      dependencies: [
        "XcodeLinuxCloudClient",
        "XcodeLinuxCloudCommandLine",
        "XcodeLinuxCloudCore",
        "XcodeLinuxCloudFiles",
        "XcodeLinuxCloudRunner",
        .product(name: "ArgumentParser", package: "swift-argument-parser"),
        .product(name: "Logging", package: "swift-log"),
      ]
    ),
    .target(
      name: "XcodeLinuxCloudRunner",
      dependencies: [
        "XcodeLinuxCloudCore",
        "XcodeLinuxCloudFiles",
        .product(name: "AsyncHTTPClient", package: "async-http-client"),
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOFoundationCompat", package: "swift-nio"),
        .product(name: "NIOHTTP1", package: "swift-nio"),
        .product(name: "NIOPosix", package: "swift-nio"),
      ]
    ),
    .testTarget(
      name: "XcodeLinuxCloudRunnerTests",
      dependencies: [
        "XcodeLinuxCloudClient",
        "XcodeLinuxCloudCoordinator",
        "XcodeLinuxCloudRunner",
        .product(name: "Logging", package: "swift-log"),
      ]
    ),
    .target(
      name: "XcodeLinuxCloudCoordinator",
      dependencies: [
        "XcodeLinuxCloudCore",
        "XcodeLinuxCloudFiles",
        .product(name: "AsyncHTTPClient", package: "async-http-client"),
        .product(name: "Crypto", package: "swift-crypto"),
        .product(name: "HTTPTypes", package: "swift-http-types"),
        .product(name: "Hummingbird", package: "hummingbird"),
        .product(name: "HummingbirdCore", package: "hummingbird"),
        .product(name: "HummingbirdTLS", package: "hummingbird"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOFoundationCompat", package: "swift-nio"),
        .product(name: "NIOHTTP1", package: "swift-nio"),
        .product(name: "NIOHTTPTypes", package: "swift-nio-extras"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "NIOSSL", package: "swift-nio-ssl"),
        .product(name: "ServiceLifecycle", package: "swift-service-lifecycle"),
        .product(name: "X509", package: "swift-certificates"),
      ]
    ),
    .testTarget(
      name: "XcodeLinuxCloudCoordinatorTests",
      dependencies: [
        "XcodeLinuxCloudClient",
        "XcodeLinuxCloudCoordinator",
        "XcodeLinuxCloudFiles",
        "XcodeLinuxCloudRunner",
        .product(name: "AsyncHTTPClient", package: "async-http-client"),
        .product(name: "Logging", package: "swift-log"),
        .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
        .product(name: "NIOCore", package: "swift-nio"),
        .product(name: "NIOEmbedded", package: "swift-nio"),
        .product(name: "NIOFoundationCompat", package: "swift-nio"),
        .product(name: "NIOHTTP1", package: "swift-nio"),
        .product(name: "NIOHTTPTypes", package: "swift-nio-extras"),
        .product(name: "NIOPosix", package: "swift-nio"),
        .product(name: "ServiceLifecycleTestKit", package: "swift-service-lifecycle"),
        .product(name: "X509", package: "swift-certificates"),
        .product(name: "NIOSSL", package: "swift-nio-ssl"),
      ]
    ),
  ]
)
