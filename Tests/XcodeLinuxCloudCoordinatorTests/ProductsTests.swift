import Foundation
import NIOConcurrencyHelpers
import Testing
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

@testable import XcodeLinuxCloudClient

/// A directory like `Build/Products`. The settings imitate the sample files in go-ios. No products
/// of a current Xcode were available.
final class ProductsFixture: Sendable {
  let root = FileManager.default.temporaryDirectory.appending(path: "products-\(UUID())")
  static let app = "Debug-iphoneos/App.app"
  static let runner = "Debug-iphoneos/AppUITests-Runner.app"

  init() throws {
    try write("App.xctestrun", Self.settings([Self.uiTest]))
    try write("\(Self.app)/Info.plist", Self.info("com.example.App", minimum: "18.0"))
    try write("\(Self.app)/App", Data("program".utf8), mode: 0o755)
    // The same content twice. The coordinator needs it only once.
    // Only the right of the owner makes a file executable.
    try write("\(Self.app)/en.lproj/Text.strings", Data("text".utf8), mode: 0o655)
    try write("\(Self.app)/ja.lproj/Text.strings", Data("text".utf8))
    let identifier = "com.example.AppUITests.xctrunner"
    try write("\(Self.runner)/Info.plist", Self.info(identifier, minimum: "18.2"))
    try write("\(Self.runner)/PlugIns/AppUITests.xctest/Info.plist", Data("test".utf8))
    // Not part of what the tests need.
    try write("Debug-iphoneos/App.app.dSYM/Contents/Info.plist", Data("symbols".utf8))
    try write("Debug-iphoneos/Other.app/Info.plist", Data("other".utf8))
  }

  deinit { try? FileManager.default.removeItem(at: root) }

  func url(_ path: String) -> URL { root.appending(path: path) }

  func write(_ path: String, _ content: Data, mode: Int = 0o644) throws {
    let url = url(path)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try content.write(to: url)
    try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path())
  }

  func expectProblem(
    _ problem: ProductsProblem, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    #expect(throws: problem, sourceLocation: sourceLocation) { try Products(at: root) }
  }

  static let uiTest: [String: any Sendable] = [
    "IsUITestBundle": true,
    "TestHostBundleIdentifier": "com.example.AppUITests.xctrunner",
    "TestHostPath": "__TESTROOT__/\(runner)",
    "ProductModuleName": "AppUITests",
    "TestBundlePath": "__TESTHOST__/PlugIns/AppUITests.xctest",
    "UITargetAppPath": "__TESTROOT__/\(app)",
  ]

  static func settings(_ targets: [[String: any Sendable]]) throws -> Data {
    try PropertyListSerialization.data(
      fromPropertyList: [
        "__xctestrun_metadata__": ["FormatVersion": 2],
        "TestConfigurations": [
          ["Name": "Default", "TestTargets": targets] as [String: any Sendable]
        ],
      ] as [String: any Sendable], format: .xml, options: 0)
  }

  static func info(
    _ identifier: String, minimum: String, platform: String = "iphoneos"
  ) throws -> Data {
    try PropertyListSerialization.data(
      fromPropertyList: [
        "CFBundleIdentifier": identifier, "MinimumOSVersion": minimum, "DTXcode": "2700",
        "DTPlatformVersion": "27.0", "DTPlatformName": platform,
      ], format: .binary, options: 0)
  }
}

@Suite("Products of Xcode")
struct ProductsTests {
  @Test("The manifest lists only what the tests need")
  func manifest() throws {
    let fixture = try ProductsFixture()
    let manifest = try Products(at: fixture.root).manifest
    #expect(
      Set(manifest.files.map(\.path.string)) == [
        "App.xctestrun", "Debug-iphoneos/App.app/App", "Debug-iphoneos/App.app/Info.plist",
        "Debug-iphoneos/App.app/en.lproj/Text.strings",
        "Debug-iphoneos/App.app/ja.lproj/Text.strings",
        "Debug-iphoneos/AppUITests-Runner.app/Info.plist",
        "Debug-iphoneos/AppUITests-Runner.app/PlugIns/AppUITests.xctest/Info.plist",
      ])
    let program = try #require(manifest.files.first { $0.path.string.hasSuffix("/App") })
    #expect(program.isExecutable)
    #expect(program.size == 7)
    #expect(program.sha256 == ContentDigest(of: Data("program".utf8)))
    #expect(manifest.files.count(where: \.isExecutable) == 1)
    // The app under test comes first.
    #expect(
      manifest.bundles.map(\.bundleIdentifier.string)
        == ["com.example.App", "com.example.AppUITests.xctrunner"])
    #expect(manifest.minimumIOSVersion == Version("18.2"))
    #expect(manifest.xcodeVersion == "2700")
    #expect(manifest.sdkVersion == "27.0")
  }

  @Test("One of several .xctestrun files can be chosen, and its directory is the root")
  func severalFiles() throws {
    let fixture = try ProductsFixture()
    try fixture.write("Second.xctestrun", ProductsFixture.settings([ProductsFixture.uiTest]))
    fixture.expectProblem(.notExactlyOneTestRun(2))
    let products = try Products(at: fixture.url("Second.xctestrun"))
    #expect(products.manifest.xctestrun.string == "Second.xctestrun")
    #expect(!products.manifest.files.contains { $0.path.string == "App.xctestrun" })
    for name in ["App", "Second"] {
      try FileManager.default.removeItem(at: fixture.url("\(name).xctestrun"))
    }
    fixture.expectProblem(.notExactlyOneTestRun(0))
    #expect(throws: ProductsProblem.notFound) { try Products(at: fixture.url("nothing")) }
  }

  @Test("A link is refused, wherever it is")
  func links() throws {
    for path in ["\(ProductsFixture.app)/link", "\(ProductsFixture.app)/en.lproj/link"] {
      let fixture = try ProductsFixture()
      try FileManager.default.createSymbolicLink(
        atPath: fixture.url(path).path(), withDestinationPath: "/etc/hostname")
      fixture.expectProblem(.link(try RelativePath(path)))
    }
    // Also in place of an app, or of the directory that contains it.
    for path in [ProductsFixture.app, "Debug-iphoneos"] {
      let fixture = try ProductsFixture()
      try FileManager.default.moveItem(at: fixture.url(path), to: fixture.url("moved"))
      try FileManager.default.createSymbolicLink(
        atPath: fixture.url(path).path(), withDestinationPath: fixture.url("moved").path())
      fixture.expectProblem(.link(try RelativePath(path)))
    }
  }

  @Test("Products that the runner would refuse are refused at once")
  func refusals() throws {
    let fixture = try ProductsFixture()
    func change(_ changes: [String: any Sendable]) throws {
      let target = ProductsFixture.uiTest.merging(changes) { $1 }
      try fixture.write("App.xctestrun", ProductsFixture.settings([target]))
    }
    // An unknown setting of a new Xcode is noticed here too.
    try change(["TestLanguage": "ja"])
    fixture.expectProblem(.settings(.unsupportedSetting("TestLanguage")))
    try change(["UITargetAppPath": "__TESTROOT__/../App.app"])
    fixture.expectProblem(.settings(.invalidValue("UITargetAppPath")))
    try change(["UITargetAppPath": "__TESTROOT__/Missing.app"])
    fixture.expectProblem(.missing(try RelativePath("Missing.app")))
    try change(["UITargetAppPath": "__TESTROOT__/Debug-iphoneos/Other.app"])
    fixture.expectProblem(.unreadableApp(try RelativePath("Debug-iphoneos/Other.app")))
    try change(["UITargetAppPath": "__TESTROOT__/Debug-iphoneos"])
    fixture.expectProblem(.contents(.notAnAppBundle(try RelativePath("Debug-iphoneos"))))
    try fixture.write(
      "App.xctestrun",
      ProductsFixture.settings([ProductsFixture.uiTest, ProductsFixture.uiTest]))
    fixture.expectProblem(.settings(.notExactlyOneTarget(2)))
  }

  @Test("An app for something else than an iPhone is refused")
  func otherPlatform() throws {
    let app = try RelativePath(ProductsFixture.app)
    let fixture = try ProductsFixture()
    let info = "\(ProductsFixture.app)/Info.plist"
    try fixture.write(
      info, ProductsFixture.info("com.example.App", minimum: "18.0", platform: "iphonesimulator"))
    fixture.expectProblem(.notForDevice(app))
    // An app for a Mac has it in another directory.
    try FileManager.default.removeItem(at: fixture.url(info))
    fixture.expectProblem(.notForDevice(app))
  }

  @Test("A file that cannot be read is named")
  func unreadable() throws {
    // The rights of a file mean nothing to root.
    guard geteuid() != 0 else { return }
    let fixture = try ProductsFixture()
    let path = "\(ProductsFixture.app)/App"
    try fixture.write(path, Data("program".utf8), mode: 0)
    let problem = try #require(throws: ProductsProblem.self) { try Products(at: fixture.root) }
    guard case .unreadable(try RelativePath(path), _) = problem else {
      Issue.record("Unexpected problem \(problem)")
      return
    }
    #expect(problem.description.contains(path))
  }

  @Test("The argument may be a link, because the user chose it")
  func linkAsArgument() throws {
    let fixture = try ProductsFixture()
    let link = fixture.url("link")
    for target in ["App.xctestrun", ""] {
      try FileManager.default.createSymbolicLink(
        atPath: link.path(), withDestinationPath: fixture.url(target).path())
      #expect(try Products(at: link).manifest.files.count == 7)
      try FileManager.default.removeItem(at: link)
    }
    // The system goes to the target of the link first.
    try FileManager.default.createSymbolicLink(
      atPath: link.path(), withDestinationPath: fixture.url(ProductsFixture.app).path())
    let path = link.path() + "/../../App.xctestrun"
    #expect(try Products(at: URL(filePath: path)).manifest.files.count == 7)
    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(
      atPath: link.path(), withDestinationPath: fixture.url("nothing").path())
    #expect(throws: ProductsProblem.notFound) { try Products(at: link) }
    #expect(throws: ProductsProblem.notExactlyOneTestRun(0)) {
      try Products(at: fixture.url("\(ProductsFixture.app)/App"))
    }
  }

  @Test("A file that is too large is noticed before it is read")
  func largeFile() throws {
    let fixture = try ProductsFixture()
    let path = "\(ProductsFixture.app)/App"
    // It takes no space on the disk, but reading it would take minutes.
    let file = try FileHandle(forWritingTo: fixture.url(path))
    try file.truncate(atOffset: 1 << 40)
    try file.close()
    let start = ContinuousClock.now
    fixture.expectProblem(.contents(.invalidSize(try RelativePath(path))))
    #expect(ContinuousClock.now - start < .seconds(20))
  }

  @Test("Tests that would not run on the PC are refused")
  func swiftTesting() throws {
    let fixture = try ProductsFixture()
    let bundle = "\(ProductsFixture.runner)/PlugIns/AppUITests.xctest"
    try fixture.write("\(bundle)/AppUITests", Data("@rpath/XCTest.framework/XCTest\0".utf8))
    #expect(throws: Never.self) { try Products(at: fixture.root) }
    for name in ["@rpath/Testing.framework/Testing", "__swift5_tests"] {
      try fixture.write("\(bundle)/AppUITests", Data("text\(name)\0".utf8))
      fixture.expectProblem(.usesSwiftTesting(try RelativePath(bundle)))
    }
  }

  @Test("Too many files are noticed without reading them all")
  func limits() throws {
    let fixture = try ProductsFixture()
    var limits = ArtifactManifest.Limits.standard
    limits.fileCount = 6
    #expect(throws: ProductsProblem.contents(.tooManyFiles)) {
      try Products(at: fixture.root, limits: limits)
    }
    limits.fileCount = 7
    #expect(try Products(at: fixture.root, limits: limits).manifest.files.count == 7)
  }

  #if os(Linux)
    @Test("A name that is not valid UTF-8 is an error and not left out")
    func invalidName() throws {
      let fixture = try ProductsFixture()
      let path = fixture.url(ProductsFixture.app).path().utf8CString.dropLast() + [0x2F, -1, 0]
      // Nothing in Foundation can create such a file.
      let result = Array(path).withUnsafeBufferPointer { mkdir($0.baseAddress!, 0o700) }
      try #require(result == 0)
      let problem = try #require(throws: ProductsProblem.self) { try Products(at: fixture.root) }
      guard case .unreadable(try RelativePath(ProductsFixture.app), _) = problem else {
        Issue.record("Unexpected problem \(problem)")
        return
      }
    }
  #endif
}

@Suite("Upload of products", .timeLimit(.minutes(1)))
struct ProductsUploadTests {
  func withServer(_ test: (ServerFixture) async throws -> Void) async throws {
    try await CoordinatorServerTests().withServer({ _ in }, test)
  }

  /// Uploads the products and returns the ID and what was sent.
  func upload(
    _ products: Products, to server: ServerFixture
  ) async throws -> (id: ContentDigest, parts: [UploadPart]) {
    let token = server.token
    return try await CoordinatorConnection.withConnection(to: server.coordinator) {
      var parts: [UploadPart] = []
      let id = try await $0.upload(products, token: token) { parts.append($0) }
      return (id, parts)
    }
  }

  @Test("Tests are uploaded once and submitted as a job")
  func wholeWay() async throws {
    let fixture = try ProductsFixture()
    try await withServer { server async throws in
      let products = try Products(at: fixture.root)
      let first = try await upload(products, to: server)
      #expect(first.id == (try products.manifest.encoded().id))
      // Seven files, but two have the same content.
      #expect(first.parts.map(\.files) == [6])
      #expect(try await upload(products, to: server).parts.isEmpty)

      let request = JobRequest(work: .iOSDeviceTests(artifact: first.id, deviceRequirements: [:]))
      let token = server.token
      let coordinator = server.coordinator
      let status = try await CoordinatorConnection.withConnection(to: coordinator) {
        try await $0.submit(request, token: token)
      }
      #expect(status.job.request == request)
      let jobs = try await CoordinatorConnection.withConnection(to: coordinator) {
        try await $0.jobs(token: token)
      }
      #expect(jobs.map(\.id) == [status.job.id])

      // The next build changes one file.
      try fixture.write("\(ProductsFixture.app)/App", Data("new".utf8), mode: 0o755)
      let second = try await upload(try Products(at: fixture.root), to: server)
      #expect(second.parts == [UploadPart(files: 1, bytes: 3)])
      #expect(second.id != first.id)
    }
  }

  @Test(
    "A file that changed during the upload is named", arguments: ["PROGRAM", "longer program", ""])
  func changedFile(content: String) async throws {
    let fixture = try ProductsFixture()
    let path = "\(ProductsFixture.app)/App"
    try await withServer { server async throws in
      let products = try Products(at: fixture.root)
      try fixture.write(path, Data(content.utf8))
      let problem = ProductsProblem.changed(try RelativePath(path))
      await #expect(throws: problem) { try await upload(products, to: server) }
      // The next attempt sends the rest.
      let result = try await upload(try Products(at: fixture.root), to: server)
      #expect(result.parts.count == 1)
    }
  }

  @Test("A file that disappears during the upload is named")
  func deletedFile() async throws {
    let fixture = try ProductsFixture()
    let path = "\(ProductsFixture.app)/App"
    try await withServer { server async throws in
      let products = try Products(at: fixture.root)
      try FileManager.default.removeItem(at: fixture.url(path))
      let problem = ProductsProblem.changed(try RelativePath(path))
      await #expect(throws: problem) { try await upload(products, to: server) }
    }
  }

  @Test("A job for an artifact that is not there is refused")
  func unknownArtifact() async throws {
    try await withServer { server async throws in
      let token = server.token
      let work = JobRequest.Work.iOSDeviceTests(
        artifact: ContentDigest(of: Data()), deviceRequirements: [:])
      await #expect(throws: ClientFailure.refused(APIError(.unknownArtifact))) {
        try await CoordinatorConnection.withConnection(to: server.coordinator) {
          try await $0.submit(JobRequest(work: work), token: token)
        }
      }
    }
  }

  /// Uploads the products to a coordinator that gives these answers to the manifest, one after the
  /// other. The last one repeats.
  private func upload(
    _ products: Products, answers: [APIError?], fileAnswers: [APIError?] = [nil],
    files paths: NIOLockedValueBox<[String]> = .init([]),
    otherUploads: Duration = .seconds(50)
  ) async throws -> (parts: [UploadPart], files: [String]) {
    let manifests = NIOLockedValueBox(answers)
    let files = NIOLockedValueBox(fileAnswers)
    @Sendable func next(_ answers: NIOLockedValueBox<[APIError?]>) -> FakeCoordinator.Reply {
      let error = answers.withLockedValue { $0.count > 1 ? $0.removeFirst() : $0[0] }
      guard let error else { return (.ok, Data()) }
      return (.conflict, (try? APICoding.encode(error)) ?? Data())
    }
    let server = try await FakeCoordinator { path in
      guard path.hasPrefix("/v1/files/") else { return next(manifests) }
      paths.withLockedValue { $0.append(path) }
      return next(files)
    }
    var parts: [UploadPart] = []
    try await server.use { coordinator in
      var limits = CoordinatorConnection.TimeLimits()
      limits.otherUploads = otherUploads
      limits.pauseBetweenAttempts = .milliseconds(10)
      parts = try await CoordinatorConnection.withConnection(to: coordinator, limits: limits) {
        var parts: [UploadPart] = []
        _ = try await $0.upload(products, token: Secret()) { parts.append($0) }
        return parts
      }
    }
    return (parts, paths.withLockedValue { $0 })
  }

  private func missing(_ digests: [ContentDigest]) -> APIError {
    APIError(.missingFiles, missingFiles: digests)
  }

  @Test("A coordinator can report the missing files in several parts")
  func severalParts() async throws {
    let fixture = try ProductsFixture()
    let products = try Products(at: fixture.root)
    let digests = Array(Set(products.manifest.files.map(\.sha256)))
    let result = try await upload(
      products, answers: [missing(Array(digests[..<4])), missing(Array(digests[4...])), nil])
    #expect(result.parts.map(\.files) == [4, 2])
    #expect(Set(result.files) == Set(digests.map { "/v1/files/\($0)" }))
    #expect(result.files.count == 6)
  }

  @Test("A coordinator cannot keep a client busy or ask for something else")
  func strangeFiles() async throws {
    let fixture = try ProductsFixture()
    let products = try Products(at: fixture.root)
    let digest = products.manifest.files[0].sha256
    for (answer, count) in [
      ([], 0), ([ContentDigest(of: Data("strange".utf8))], 0), ([digest, digest], 0),
      // The same answer again after the file was sent.
      ([digest], 1),
    ] {
      let files = NIOLockedValueBox<[String]>([])
      await #expect(throws: ClientFailure.unexpectedAnswer) {
        try await upload(products, answers: [missing(answer)], files: files)
      }
      #expect(files.withLockedValue { $0.count } == count)
    }
  }

  @Test("A client waits while other commands upload, but not forever")
  func otherUploads() async throws {
    let fixture = try ProductsFixture()
    let products = try Products(at: fixture.root)
    let digest = products.manifest.files[0].sha256
    let busy = APIError(.limitReached, limit: .uploads)
    let result = try await upload(
      products, answers: [busy, missing([digest]), nil], fileAnswers: [busy, busy, nil])
    #expect(result.files.count == 3)
    for (answers, fileAnswers) in [([busy], [nil]), ([missing([digest])], [busy])] {
      await #expect(throws: ClientFailure.refused(busy)) {
        try await upload(
          products, answers: answers, fileAnswers: fileAnswers, otherUploads: .milliseconds(200))
      }
    }
    let attempts = NIOLockedValueBox(0)
    let id = try products.manifest.encoded().id
    let server = try await FakeCoordinator { _ in
      attempts.withLockedValue { $0 += 1 }
      return (.tooManyRequests, (try? APICoding.encode(busy)) ?? Data())
    }
    try await server.use { coordinator in
      var limits = CoordinatorConnection.TimeLimits()
      limits.otherUploads = .seconds(1)
      limits.pauseBetweenAttempts = .milliseconds(10)
      let request = JobRequest(work: .iOSDeviceTests(artifact: id, deviceRequirements: [:]))
      await #expect(throws: ClientFailure.refused(busy)) {
        try await CoordinatorConnection.withConnection(to: coordinator, limits: limits) {
          try await $0.submit(request, token: Secret())
        }
      }
    }
    #expect(attempts.withLockedValue { $0 } > 1)
    // Waiting does not help here.
    let full = APIError(.limitReached, limit: .space)
    await #expect(throws: ClientFailure.refused(full)) {
      try await upload(products, answers: [full, nil])
    }
  }
}
