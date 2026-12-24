import Foundation
import Testing

@testable import XcodeLinuxCloudCore

/// Builds a valid artifact that a test can then break in one place.
struct ArtifactFixture {
  var files = [
    "Tests.xctestrun", "Debug-iphoneos/App.app/Info.plist", "Debug-iphoneos/App.app/App",
    "Debug-iphoneos/AppUITests-Runner.app/Info.plist",
    "Debug-iphoneos/App.app/PlugIns/AppTests.xctest/Info.plist",
    "Debug-iphoneos/App.app/PlugIns/App-Tests.xctest/Info.plist",
    "Debug-iphoneos/AppUITests-Runner.app/PlugIns/AppUITests.xctest/Info.plist",
  ]
  var bundles = [
    ("Debug-iphoneos/App.app", "com.example.App"),
    ("Debug-iphoneos/AppUITests-Runner.app", "com.example.AppUITests.xctrunner"),
  ]
  var xctestrun = "Tests.xctestrun"
  var sizes: [Int64]?
  var limits = ArtifactManifest.Limits(
    manifestBytes: 1 << 20, fileCount: 100, fileBytes: 1000, totalBytes: 5000)
  var overrides: [String: Any] = [:]

  static let digest = ContentDigest(of: Data())

  /// The JSON as a client could send it, including values that our own types cannot express.
  func json() throws -> Data {
    var object: [String: Any] = [
      "formatVersion": 1,
      "kind": "ios-device-tests",
      "files": files.enumerated().map { index, path in
        [
          "path": path, "size": sizes?[index] ?? 10, "sha256": Self.digest.hexadecimal,
          "isExecutable": false,
        ] as [String: Any]
      },
      "xctestrun": xctestrun,
      "bundles": bundles.map { ["path": $0.0, "bundleIdentifier": $0.1] },
      "xcodeVersion": "27.0", "sdkVersion": "27.0", "minimumIOSVersion": "18.0",
    ]
    object.merge(overrides) { $1 }
    return try JSONSerialization.data(withJSONObject: object)
  }

  func manifest() throws -> ArtifactManifest {
    let data = try json()
    return try ArtifactManifest(untrusted: data, id: ContentDigest(of: data), limits: limits)
  }

  func expectRejection(
    _ rejection: ArtifactManifest.Rejection, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    #expect(throws: rejection, sourceLocation: sourceLocation) { try manifest() }
  }
}
