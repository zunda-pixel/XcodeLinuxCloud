// swift-tools-version: 6.0

import PackageDescription

let package = Package(
  name: "XcodeLinuxCloud",
  products: [
    .library(name: "XcodeLinuxCloudCore", targets: ["XcodeLinuxCloudCore"])
  ],
  targets: [
    .target(name: "XcodeLinuxCloudCore"),
    .testTarget(
      name: "XcodeLinuxCloudCoreTests",
      dependencies: ["XcodeLinuxCloudCore"]
    ),
  ]
)
