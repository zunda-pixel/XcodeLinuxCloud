import Foundation
import Testing
import XcodeLinuxCloudCore

@testable import XcodeLinuxCloudCoordinator

/// A store in a directory of its own, with a clock that the test controls.
final class StoreFixture: Sendable {
  let directory: URL
  let client = ClientID()

  static let limits = Store.Limits(
    manifest: .init(manifestBytes: 100_000, fileCount: 100, fileBytes: 1000, totalBytes: 10_000),
    bytesPerClient: 5000, attemptsPerJob: 3)

  init() {
    directory = FileManager.default.temporaryDirectory.appending(path: "store-\(UUID())")
  }

  deinit {
    try? FileManager.default.removeItem(at: directory)
  }

  func open(at date: Date = Date(), limits: Store.Limits = StoreFixture.limits) throws -> Store {
    try Store(directory: directory, limits: limits, now: { date })
  }

  /// Every file below the directory of the client.
  func files(of client: ClientID) throws -> [String] {
    let path = directory.appending(path: "clients/\(client)").path()
    return try FileManager.default.subpathsOfDirectory(atPath: path)
      .filter { $0.contains("/") }.sorted()
  }

  static let contents = ["plist", "binary", "info", "test"].map { Data($0.utf8) }

  static func manifest() throws -> (data: Data, id: ContentDigest) {
    let paths = [
      "Tests.xctestrun", "App.app/App", "App.app/Info.plist",
      "App.app/PlugIns/AppTests.xctest/Info.plist",
    ]
    return try ArtifactManifest(
      kind: .iOSDeviceTests,
      files: zip(paths, contents).map { path, content in
        .init(
          path: try RelativePath(path), size: Int64(content.count),
          sha256: ContentDigest(of: content), isExecutable: false)
      },
      xctestrun: RelativePath("Tests.xctestrun"),
      bundles: [
        .init(path: RelativePath("App.app"), bundleIdentifier: BundleIdentifier("com.example.App")!)
      ],
      xcodeVersion: "27.1", sdkVersion: "27.1", minimumIOSVersion: Version("18")!,
      limits: limits.manifest
    ).encoded()
  }

  static func upload(_ content: Data, to store: Store, from client: ClientID) async throws
    -> Store.UploadResult
  {
    try await store.upload(
      ContentDigest(of: content), size: Int64(content.count), from: client, body: parts(content))
  }

  static func parts(_ contents: Data...) -> AsyncStream<Data> {
    AsyncStream { continuation in
      for content in contents { continuation.yield(content) }
      continuation.finish()
    }
  }

  /// Uploads a complete artifact and returns a request that uses it.
  func request(to store: Store) async throws -> JobRequest {
    for content in Self.contents { _ = try await Self.upload(content, to: store, from: client) }
    let (data, id) = try Self.manifest()
    try await store.acceptManifest(data, id: id, from: client)
    return JobRequest(work: .iOSDeviceTests(artifact: id, deviceRequirements: [:]))
  }
}

@Suite("Uploads")
struct UploadTests {
  let fixture = StoreFixture()
  let content = Data("content".utf8)

  @Test("A file is stored once and is private to its client")
  func upload() async throws {
    let store = try fixture.open()
    let other = ClientID()
    #expect(
      try await StoreFixture.upload(content, to: store, from: fixture.client) == .stored)
    #expect(
      try await StoreFixture.upload(content, to: store, from: fixture.client) == .alreadyStored)
    #expect(await store.usedBytes(by: fixture.client) == 7)
    // The result for another client must not reveal that the file exists.
    #expect(try await StoreFixture.upload(content, to: store, from: other) == .stored)
  }

  @Test("Only the user of the coordinator can read what is stored")
  func permissions() async throws {
    let store = try fixture.open()
    _ = try await fixture.request(to: store)
    let root = fixture.directory.path()
    for path in try FileManager.default.subpathsOfDirectory(atPath: root) + ["."] {
      let attributes = try FileManager.default.attributesOfItem(atPath: "\(root)/\(path)")
      let mode = try #require(attributes[.posixPermissions] as? NSNumber).intValue
      #expect(mode & 0o077 == 0, "\(path)")
    }
  }

  static let wrongBodies: [(size: Int64, parts: [Data], error: StoreError)] = [
    (7, [Data("conten".utf8)], .sizeMismatch),
    (7, [Data("content".utf8), Data("s".utf8)], .sizeMismatch),
    (6, [Data("content".utf8)], .sizeMismatch),
    (7, [Data("CONTENT".utf8)], .digestMismatch),
    (1001, [], .fileTooLarge),
    (-1, [], .fileTooLarge),
  ]

  @Test("Data that differs from the announcement leaves nothing behind", arguments: 0..<6)
  func wrongBody(index: Int) async throws {
    let (size, parts, error) = Self.wrongBodies[index]
    let store = try fixture.open()
    let body = AsyncStream<Data> { continuation in
      for part in parts { continuation.yield(part) }
      continuation.finish()
    }
    await #expect(throws: error) {
      try await store.upload(
        ContentDigest(of: content), size: size, from: fixture.client, body: body)
    }
    #expect(await store.usedBytes(by: fixture.client) == 0)
    if FileManager.default.fileExists(atPath: fixture.directory.appending(path: "clients").path()),
      size >= 0, size <= 1000
    {
      #expect(try fixture.files(of: fixture.client).isEmpty)
    }
  }

  @Test("An upload that breaks off leaves nothing behind")
  func interrupted() async throws {
    struct Disconnect: Error {}
    let store = try fixture.open()
    let body = AsyncThrowingStream<Data, any Error> { continuation in
      continuation.yield(Data("con".utf8))
      continuation.finish(throwing: Disconnect())
    }
    await #expect(throws: Disconnect.self) {
      try await store.upload(
        ContentDigest(of: content), size: 7, from: fixture.client, body: body)
    }
    #expect(await store.usedBytes(by: fixture.client) == 0)
    #expect(try fixture.files(of: fixture.client).isEmpty)
  }

  @Test("Space is limited for each client, including uploads that are still running")
  func quota() async throws {
    let store = try fixture.open()
    let (body, continuation) = AsyncStream<Data>.makeStream()
    let large = Data(repeating: 1, count: 1000)
    async let running = store.upload(
      ContentDigest(of: large), size: 1000, from: fixture.client, body: body)
    while await store.usedBytes(by: fixture.client) == 0 { await Task.yield() }
    for value in 2...5 {
      _ = try await StoreFixture.upload(
        Data(repeating: UInt8(value), count: 1000), to: store, from: fixture.client)
    }
    await #expect(throws: StoreError.storageFull) {
      try await StoreFixture.upload(Data([0]), to: store, from: fixture.client)
    }
    _ = try await StoreFixture.upload(Data([0]), to: store, from: ClientID())
    continuation.yield(large)
    continuation.finish()
    #expect(try await running == .stored)
    #expect(await store.usedBytes(by: fixture.client) == 5000)
  }

  @Test("Two simultaneous uploads of one file count once")
  func simultaneous() async throws {
    let store = try fixture.open()
    let results = try await withThrowingTaskGroup(of: Store.UploadResult.self) { group in
      for _ in 0..<20 {
        group.addTask { [fixture, content] in
          try await StoreFixture.upload(content, to: store, from: fixture.client)
        }
      }
      return try await group.reduce(into: []) { $0.append($1) }
    }
    #expect(results.count { $0 == .stored } == 1)
    #expect(await store.usedBytes(by: fixture.client) == 7)
    #expect(try fixture.files(of: fixture.client).count == 1)
  }

  @Test("A manifest is accepted only after all of its files from the same client")
  func missingFiles() async throws {
    let store = try fixture.open()
    let (data, id) = try StoreFixture.manifest()
    let digests = Set(StoreFixture.contents.map { ContentDigest(of: $0) })
    for content in StoreFixture.contents {
      _ = try await StoreFixture.upload(content, to: store, from: ClientID())
    }
    await #expect(throws: StoreError.missingFiles(digests)) {
      try await store.acceptManifest(data, id: id, from: fixture.client)
    }
    #expect(await store.usedBytes(by: fixture.client) == 0)
    _ = try await fixture.request(to: store)
    #expect(
      try await store.manifestData(ArtifactKey(client: fixture.client, id: id)) == data)
  }

  @Test("A manifest that breaks the rules is rejected")
  func rejectedManifest() async throws {
    let store = try fixture.open()
    let data = Data("{}".utf8)
    await #expect(throws: StoreError.manifestRejected(.malformed)) {
      try await store.acceptManifest(data, id: ContentDigest(of: data), from: fixture.client)
    }
    #expect(await store.usedBytes(by: fixture.client) == 0)
  }

  @Test("A file can be read only through an artifact that contains it")
  func location() async throws {
    let store = try fixture.open()
    _ = try await fixture.request(to: store)
    _ = try await StoreFixture.upload(content, to: store, from: fixture.client)
    let key = ArtifactKey(client: fixture.client, id: try StoreFixture.manifest().id)
    let listed = StoreFixture.contents[0]
    let url = try await store.location(of: ContentDigest(of: listed), in: key)
    #expect(try Data(contentsOf: url) == listed)
    await #expect(throws: StoreError.unknownArtifact) {
      try await store.location(of: ContentDigest(of: content), in: key)
    }
    await #expect(throws: StoreError.unknownArtifact) {
      try await store.location(
        of: ContentDigest(of: listed), in: ArtifactKey(client: ClientID(), id: key.id))
    }
  }
}

@Suite("Stored jobs")
struct StoredJobTests {
  let fixture = StoreFixture()
  let runner = RunnerID()

  @Test("Jobs and artifacts are the same after a restart")
  func restart() async throws {
    let id: JobID
    let before: [StoredJob]
    let used: Int64
    do {
      let store = try fixture.open()
      id = try await store.submit(fixture.request(to: store), from: fixture.client).job.id
      try await store.update(id) { [runner] job in
        _ = try job.assign(to: runner, placement: .device(DeviceID()))
        _ = try job.requestCancellation()
      }
      before = await store.jobs()
      used = await store.usedBytes(by: fixture.client)
    }
    let store = try fixture.open()
    #expect(await store.jobs() == before)
    #expect(await store.usedBytes(by: fixture.client) == used)
    #expect(
      try await store.update(id) { try $0.requestStart(attempt: 1, runner: runner) } == .refused)
    #expect(
      try await StoreFixture.upload(StoreFixture.contents[0], to: store, from: fixture.client)
        == .alreadyStored)
  }

  @Test("A job needs an artifact of its own client")
  func foreignArtifact() async throws {
    let store = try fixture.open()
    let request = try await fixture.request(to: store)
    await #expect(throws: StoreError.unknownArtifact) {
      try await store.submit(request, from: ClientID())
    }
    #expect(await store.jobs().isEmpty)
  }

  @Test("A change that is not allowed is not stored")
  func rejectedChange() async throws {
    let store = try fixture.open()
    let stored = try await store.submit(fixture.request(to: store), from: fixture.client)
    await #expect(throws: Job.TransitionError.notAllowed) {
      try await store.update(stored.job.id) { job in
        _ = try job.assign(to: RunnerID(), placement: .device(DeviceID()))
        try job.expireInQueue()
      }
    }
    #expect(try await store.job(stored.job.id) == stored)
    await #expect(throws: StoreError.unknownJob) { try await store.job(JobID()) }
  }

  @Test("If a change cannot be written, the job stays as it was")
  func unwritable() async throws {
    let store = try fixture.open()
    let stored = try await store.submit(fixture.request(to: store), from: fixture.client)
    let path = fixture.directory.appending(path: "jobs").path()
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
    }
    await #expect(throws: (any Error).self) {
      try await store.update(stored.job.id) { try $0.requestCancellation() }
    }
    #expect(try await store.job(stored.job.id) == stored)
  }

  @Test("The store does not open with a job that it cannot read")
  func damagedJob() async throws {
    let name: String
    do {
      let store = try fixture.open()
      let stored = try await store.submit(fixture.request(to: store), from: fixture.client)
      name = "\(stored.job.id).json"
    }
    let url = fixture.directory.appending(path: "jobs/\(name)")
    let data = try Data(contentsOf: url)
    try data.dropLast(10).write(to: url)
    #expect(throws: StoreError.unreadableFile(url.path())) { try fixture.open() }
    // A copy under another name would be a second job.
    try data.write(to: url)
    let copy = fixture.directory.appending(path: "jobs/\(JobID()).json")
    try data.write(to: copy)
    #expect(throws: StoreError.unreadableFile(copy.path())) { try fixture.open() }
  }

  @Test("Temporary files of a crash are removed at the start")
  func leftovers() async throws {
    do {
      let store = try fixture.open()
      _ = try await fixture.request(to: store)
    }
    let files = "clients/\(fixture.client)/files"
    for path in ["jobs/tmp-1", "\(files)/tmp-2"] {
      try Data("half".utf8).write(to: fixture.directory.appending(path: path))
    }
    _ = try fixture.open()
    #expect(try fixture.files(of: fixture.client).allSatisfy { !$0.contains("tmp-") })
    let jobs = fixture.directory.appending(path: "jobs").path()
    #expect(try FileManager.default.contentsOfDirectory(atPath: jobs).isEmpty)
  }

  @Test("Only one store can use a directory at a time")
  func lock() throws {
    do {
      let store = try fixture.open()
      #expect(throws: StoreError.alreadyInUse) { try fixture.open() }
      withExtendedLifetime(store) {}
    }
    #expect(throws: Never.self) { try fixture.open() }
  }
}

@Suite("Expiry")
struct ExpiryTests {
  let fixture = StoreFixture()
  let start = Date(timeIntervalSince1970: 1_800_000_000)
  let expiry = Store.Expiry(jobs: 100, manifests: 10, files: 10)

  @Test("An artifact stays while an unfinished job needs it, and goes afterwards")
  func artifactInUse() async throws {
    let id: JobID
    do {
      let store = try fixture.open(at: start)
      id = try await store.submit(fixture.request(to: store), from: fixture.client).job.id
    }
    do {
      let store = try fixture.open(at: start + 1000)
      try await store.expire(expiry)
      #expect(try fixture.files(of: fixture.client).count == 5)
      try await store.update(id) { _ = try $0.requestCancellation() }
      try await store.expire(expiry)
      #expect(try fixture.files(of: fixture.client).isEmpty)
      #expect(await store.usedBytes(by: fixture.client) == 0)
      #expect(await store.jobs().count == 1)
    }
    let store = try fixture.open(at: start + 1200)
    try await store.expire(expiry)
    #expect(await store.jobs().isEmpty)
  }

  @Test("Sending a file or manifest again keeps it")
  func touch() async throws {
    do {
      let store = try fixture.open(at: start)
      _ = try await fixture.request(to: store)
    }
    do {
      let store = try fixture.open(at: start + 1000)
      _ = try await fixture.request(to: store)
    }
    let store = try fixture.open(at: start + 1005)
    try await store.expire(expiry)
    #expect(try fixture.files(of: fixture.client).count == 5)
  }
}
