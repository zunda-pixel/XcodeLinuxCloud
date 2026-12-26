import Foundation
import Testing

@testable import XcodeLinuxCloudCore

@Suite("Artifact manifest")
struct ArtifactManifestTests {
  @Test("A valid manifest is read, and keeps its identity when it is sent again")
  func valid() throws {
    let manifest = try ArtifactFixture().manifest()
    #expect(manifest.files.count == ArtifactFixture().files.count)
    #expect(manifest.bundles.first?.bundleIdentifier.string == "com.example.App")
    let (data, id) = try manifest.encoded()
    let copy = try ArtifactManifest(untrusted: data, id: id, limits: ArtifactFixture().limits)
    #expect(copy == manifest)
    #expect(try copy.encoded().id == id)
  }

  @Test("Data that does not match the digest of the job is rejected")
  func wrongDigest() throws {
    let data = try ArtifactFixture().json()
    #expect(throws: ArtifactManifest.Rejection.digestMismatch) {
      try ArtifactManifest(
        untrusted: data, id: ArtifactFixture.digest, limits: ArtifactFixture().limits)
    }
  }

  @Test("A manifest over the size limit is rejected before its digest or content is read")
  func tooLarge() {
    var limits = ArtifactFixture().limits
    limits.manifestBytes = 10
    #expect(throws: ArtifactManifest.Rejection.manifestTooLarge) {
      try ArtifactManifest(
        untrusted: Data(repeating: 0, count: 11), id: ArtifactFixture.digest, limits: limits)
    }
  }

  @Test("Another format version is reported as such, whatever its fields are")
  func formatVersion() {
    var fixture = ArtifactFixture()
    fixture.overrides = ["formatVersion": 2, "files": "something new"]
    fixture.expectRejection(.unknownFormatVersion(2))
  }

  @Test(
    "Values outside the format are rejected",
    arguments: [
      (#""ios-device-tests""#, #""macos-tests""#), (#""18.0""#, #""latest""#),
      (#""com.example.App""#, #""--udid=x""#), (#""isExecutable":false"#, #""isExecutable":"no""#),
      (ArtifactFixture.digest.hexadecimal, "ABC"), (#""xcodeVersion""#, #""other""#),
    ])
  func malformed(original: String, replacement: String) throws {
    let json = String(decoding: try ArtifactFixture().json(), as: UTF8.self)
    try #require(json.contains(original))
    let data = Data(json.replacing(original, with: replacement).utf8)
    #expect(throws: ArtifactManifest.Rejection.malformed) {
      try ArtifactManifest(
        untrusted: data, id: ContentDigest(of: data), limits: ArtifactFixture().limits)
    }
  }

  @Test(
    "Input that is not valid JSON or UTF-8 is rejected",
    arguments: [
      Data(), Data("[]".utf8), Data([0xFF, 0xFE]),
      Data(#"{"formatVersion":1,"xctestrun":"\#u{0}"}"#.utf8),
      Data(String(repeating: "[", count: 100_000).utf8),
    ])
  func notJSON(data: Data) {
    #expect(throws: ArtifactManifest.Rejection.malformed) {
      try ArtifactManifest(
        untrusted: data, id: ContentDigest(of: data), limits: ArtifactFixture().limits)
    }
  }

  @Test("A file name with invalid UTF-8 or a lone surrogate is rejected")
  func invalidUnicode() throws {
    let text = String(decoding: try ArtifactFixture().json(), as: UTF8.self)
    let name = Data("Tests.xctestrun".utf8)
    for replacement in [Data([0x54, 0xFF, 0x54]), Data(#"T\ud800T"#.utf8)] {
      var data = Data(text.utf8)
      while let range = data.range(of: name) { data.replaceSubrange(range, with: replacement) }
      #expect(throws: ArtifactManifest.Rejection.malformed) {
        try ArtifactManifest(
          untrusted: data, id: ContentDigest(of: data), limits: ArtifactFixture().limits)
      }
    }
  }

  @Test("An unsafe path is rejected wherever it appears")
  func unsafePath() {
    var file = ArtifactFixture()
    file.files.append("../outside")
    file.expectRejection(.unsafePath(.dotComponent))
    var testRun = ArtifactFixture()
    testRun.xctestrun = "/Tests.xctestrun"
    testRun.expectRejection(.unsafePath(.absolute))
    var bundle = ArtifactFixture()
    bundle.bundles[0].0 = "../App.app"
    bundle.expectRejection(.unsafePath(.dotComponent))
  }

  @Test("Limits on the number and size of files are enforced")
  func limits() throws {
    var count = ArtifactFixture()
    count.limits.fileCount = count.files.count - 1
    count.expectRejection(.tooManyFiles)
    var size = ArtifactFixture()
    size.sizes = [10, 1001, 10, 10, 10, 10, 10]
    size.expectRejection(.invalidSize(try RelativePath("Debug-iphoneos/App.app/Info.plist")))
    var negative = ArtifactFixture()
    negative.sizes = [-1, 10, 10, 10, 10, 10, 10]
    negative.expectRejection(.invalidSize(try RelativePath("Tests.xctestrun")))
    var total = ArtifactFixture()
    total.limits.totalBytes = 69
    total.expectRejection(.totalTooLarge)
    total.limits.totalBytes = 70
    #expect(throws: Never.self) { try total.manifest() }
  }

  @Test("Sizes whose sum overflows are rejected instead of crashing")
  func overflow() {
    var fixture = ArtifactFixture()
    fixture.limits.fileBytes = .max
    fixture.limits.totalBytes = .max
    fixture.sizes = fixture.files.map { _ in .max }
    fixture.expectRejection(.totalTooLarge)
  }

  @Test(
    "Two paths for the same file are rejected",
    arguments: [
      ("a.txt", "a.txt"), ("a.txt", "A.TXT"), ("caf\u{E9}", "cafe\u{301}"), ("É/x", "e\u{301}/x"),
      ("straße", "STRASSE"), ("a", "a/b"), ("b", "b/c/d/e"), ("A/b", "a"),
      ("x/caf\u{E9}", "x/CAFE\u{301}/y/z"),
    ])
  func conflicts(first: String, second: String) throws {
    for pair in [[first, second], [second, first]] {
      var fixture = ArtifactFixture()
      fixture.files += pair
      let error = #expect(throws: ArtifactManifest.Rejection.self) { try fixture.manifest() }
      guard case .conflictingPaths = error else {
        Issue.record("Unexpected rejection \(String(describing: error))")
        continue
      }
    }
  }

  @Test("A conflict is found among names that sort between the two paths")
  func hiddenConflict() {
    var fixture = ArtifactFixture()
    fixture.files += ["a", "a!", "a!/b", "a-", "a.b", "a/b"]
    #expect(throws: ArtifactManifest.Rejection.self) { try fixture.manifest() }
    fixture.files = ArtifactFixture().files + ["x", "x!", "x-/b", "x.b", "x/b"]
    #expect(throws: ArtifactManifest.Rejection.self) { try fixture.manifest() }
  }

  @Test("Names that only look alike do not conflict")
  func similarNames() throws {
    var fixture = ArtifactFixture()
    // "!" and "-" sort before "/", so they come between "a" and "z/b" in byte order.
    fixture.files += ["a", "a.b/c", "ab/c", "a-b", "a!", "z/b", "z-"]
    #expect(throws: Never.self) { try fixture.manifest() }
  }

  @Test("Many files with deep paths are checked quickly", .timeLimit(.minutes(1)))
  func deepPaths() throws {
    var fixture = ArtifactFixture()
    let directory = String(repeating: "a/", count: RelativePath.maximumComponents - 1)
    fixture.files += (0..<5_000).map { "\(directory)\($0)" }
    fixture.limits.fileCount = .max
    fixture.limits.totalBytes = .max
    fixture.limits.manifestBytes = .max
    let start = ContinuousClock.now
    #expect(throws: Never.self) { try fixture.manifest() }
    #expect(ContinuousClock.now - start < .seconds(10))
  }

  @Test("The .xctestrun file must be one of the files")
  func missingTestRun() {
    var fixture = ArtifactFixture()
    fixture.xctestrun = "Other.xctestrun"
    fixture.expectRejection(.missingXCTestRun)
  }

  @Test("Every bundle must be a distinct app directory in the artifact")
  func bundles() throws {
    var none = ArtifactFixture()
    none.bundles = []
    none.expectRejection(.noBundles)

    var samePath = ArtifactFixture()
    samePath.bundles.append(("Debug-iphoneos/App.app", "com.example.Other"))
    samePath.expectRejection(.duplicateBundle(try RelativePath("Debug-iphoneos/App.app")))

    var sameIdentifier = ArtifactFixture()
    sameIdentifier.bundles[1].1 = "com.example.App"
    sameIdentifier.expectRejection(
      .duplicateBundle(try RelativePath("Debug-iphoneos/AppUITests-Runner.app")))
  }

  @Test(
    "A bundle that is a file, is missing, or has another extension is rejected",
    arguments: ["Archive.app", "Missing.app", "Plugin.xctest", ".app", "a/.app"])
  func notAnApp(path: String) throws {
    var fixture = ArtifactFixture()
    // go-ios would treat a regular file as a zip archive and install its content.
    fixture.files += [
      "Archive.app", "Plugin.xctest/Info.plist", ".app/Info.plist", "a/.app/Info.plist",
    ]
    fixture.bundles.append((path, "com.example.Extra"))
    fixture.expectRejection(.notAnAppBundle(try RelativePath(path)))
  }

  @Test("Received files must match the manifest exactly")
  func receivedFiles() throws {
    let manifest = try ArtifactFixture().manifest()
    let path = manifest.files[0].path
    var received: [RelativePath: ArtifactManifest.Measurement] = [:]
    for file in manifest.files { received[file.path] = .init(size: 10, sha256: file.sha256) }
    #expect(throws: Never.self) { try manifest.check(received) }

    var changed = received
    changed[path] = nil
    #expect(throws: ArtifactManifest.ContentProblem.missingFile(path)) {
      try manifest.check(changed)
    }
    changed[path] = .init(size: 11, sha256: ArtifactFixture.digest)
    #expect(throws: ArtifactManifest.ContentProblem.sizeMismatch(path)) {
      try manifest.check(changed)
    }
    changed[path] = .init(size: 10, sha256: ContentDigest(of: Data("x".utf8)))
    #expect(throws: ArtifactManifest.ContentProblem.digestMismatch(path)) {
      try manifest.check(changed)
    }
    let extra = try RelativePath("extra")
    received[extra] = .init(size: 1, sha256: ArtifactFixture.digest)
    #expect(throws: ArtifactManifest.ContentProblem.unlistedFile(extra)) {
      try manifest.check(received)
    }
  }

  @Test("The names of an app are read only if its identifier matches the manifest")
  func infoPlist() throws {
    let manifest = try ArtifactFixture().manifest()
    let bundle = manifest.bundles[0]
    func plist(_ content: [String: Any]) throws -> Data {
      try PropertyListSerialization.data(fromPropertyList: content, format: .binary, options: 0)
    }
    let names = try manifest.appNames(
      infoPlist: plist(["CFBundleIdentifier": "com.example.App", "CFBundleName": "App"]),
      of: bundle)
    #expect(names.bundleIdentifier == bundle.bundleIdentifier)
    #expect(names.bundleName == "App")
    #expect(throws: ArtifactManifest.ContentProblem.bundleIdentifierMismatch(bundle.path)) {
      try manifest.appNames(
        infoPlist: plist(["CFBundleIdentifier": "com.example.Mail"]), of: bundle)
    }
    let identifier: [String: Any] = ["CFBundleIdentifier": "com.example.App"]
    // go-ios could not list the apps while one of the last four is installed.
    for data in [
      try plist([:]), Data("not a plist".utf8),
      try plist(identifier.merging(["CFBundleName": 5]) { $1 }),
      try plist(identifier.merging(["Size": Double.nan]) { $1 }),
      try plist(identifier.merging(["Sizes": [["Width": Double.infinity]]]) { $1 }),
      try plist(identifier.merging(["Day": Date(timeIntervalSince1970: 1e12)]) { $1 }),
    ] {
      #expect(throws: ArtifactManifest.ContentProblem.unreadableInfoPlist(bundle.path)) {
        try manifest.appNames(infoPlist: data, of: bundle)
      }
    }
  }

  @Test("A digest is the lowercase SHA-256 of the data")
  func digest() {
    let known = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    #expect(ContentDigest(of: Data("abc".utf8)).hexadecimal == known)
    #expect(ContentDigest(hexadecimal: known) != nil)
    #expect(ContentDigest(hexadecimal: known.uppercased()) == nil)
    #expect(ContentDigest(hexadecimal: String(known.dropLast())) == nil)
    #expect(ContentDigest(hexadecimal: String(known.dropLast()) + "g") == nil)
  }
}
