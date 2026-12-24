// swift-tools-version: 6.4

import PackageDescription

let package = Package(
  name: "XcodeLinuxCloud",
  platforms: [.macOS(.v14)],
  products: [
    .library(name: "XcodeLinuxCloudCore", targets: ["XcodeLinuxCloudCore"])
  ],
  dependencies: [
    .package(url: "https://github.com/apple/swift-crypto.git", from: "5.4.0")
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
      ]
    ),
    .testTarget(
      name: "XcodeLinuxCloudCoordinatorTests",
      dependencies: ["XcodeLinuxCloudCoordinator"]
    ),
  ]
)
