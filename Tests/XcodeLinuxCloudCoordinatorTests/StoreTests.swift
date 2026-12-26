import Foundation
import Testing
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

@testable import XcodeLinuxCloudCoordinator

/// A store in a directory of its own, with a clock that the test controls.
final class StoreFixture: Sendable {
  let directory: URL
  let client = ClientID()

  /// Every small file takes one block.
  static let block: Int64 = 4096

  static let limits = StoreLimits(
    manifest: .init(manifestBytes: 100_000, fileCount: 100, fileBytes: 1000, totalBytes: 10_000),
    client: .init(bytes: 10 * block, files: 8, manifests: 2, jobs: 3, uploads: 20),
    totalBytes: 100 * block, uploads: 25, jobRequestBytes: 2000, freeBytes: 1000,
    attemptsPerJob: 3)

  static func limits(_ change: (inout StoreLimits) -> Void) -> StoreLimits {
    var limits = limits
    change(&limits)
    return limits
  }

  init() {
    directory = FileManager.default.temporaryDirectory.appending(path: "store-\(UUID())")
  }

  deinit {
    try? FileManager.default.removeItem(at: directory)
  }

  func open(
    at date: Date = Date(), limits: StoreLimits = StoreFixture.limits, freeBytes: Int64 = .max
  ) throws -> Store {
    try Store(directory: directory, limits: limits, now: { date }, freeBytes: { freeBytes })
  }

  func url(_ path: String) -> URL { directory.appending(path: path) }

  func url(of content: Data) -> URL {
    url("clients/\(client)/files/\(ContentDigest(of: content))")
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

  /// Starts an upload that ends only when the returned continuation does. Returns as soon as the
  /// store has reserved its space.
  static func startUpload(_ content: Data, to store: Store, from client: ClientID) async -> (
    Task<Store.UploadResult, any Error>, AsyncStream<Data>.Continuation
  ) {
    let used = await store.usedBytes(by: client)
    let (body, continuation) = AsyncStream<Data>.makeStream()
    let task = Task {
      try await store.upload(
        ContentDigest(of: content), size: Int64(content.count), from: client, body: body)
    }
    while await store.usedBytes(by: client) == used { await Task.yield() }
    return (task, continuation)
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
    #expect(await store.usedBytes(by: fixture.client) == StoreFixture.block)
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
    (1001, [], .limitReached(.fileSize)),
    (-1, [], .limitReached(.fileSize)),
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

  /// Uploads files with different contents until the store refuses one.
  func fill(_ store: Store, _ client: ClientID, start: UInt8 = 0) async -> (Int, StoreError?) {
    for count in 0..<100 {
      do {
        _ = try await StoreFixture.upload(
          Data([start, UInt8(count)]), to: store, from: client)
      } catch {
        return (count, error as? StoreError)
      }
    }
    return (100, nil)
  }

  @Test("Small files count as whole blocks, for one client and for all")
  func space() async throws {
    let limits = StoreFixture.limits {
      $0.client.bytes = 5 * StoreFixture.block
      $0.totalBytes = 7 * StoreFixture.block
    }
    let store = try fixture.open(limits: limits)
    #expect(await fill(store, fixture.client) == (5, .limitReached(.space)))
    #expect(await fill(store, ClientID()) == (2, .limitReached(.space)))
  }

  @Test("The number of files is limited, whatever their size")
  func fileCount() async throws {
    let store = try fixture.open()
    #expect(await fill(store, fixture.client) == (8, .limitReached(.files)))
    #expect(await fill(store, ClientID()) == (8, .limitReached(.files)))
  }

  @Test("Uploads stop before the disk is full")
  func freeSpace() async throws {
    let enough = try fixture.open(freeBytes: StoreFixture.block + 1000)
    #expect(try await StoreFixture.upload(content, to: enough, from: fixture.client) == .stored)
    let other = StoreFixture()
    let short = try other.open(freeBytes: StoreFixture.block + 999)
    await #expect(throws: StoreError.limitReached(.freeSpace)) {
      try await StoreFixture.upload(content, to: short, from: other.client)
    }
  }

  @Test("Uploads that never end cannot take the place of other clients")
  func openUploads() async throws {
    let store = try fixture.open(limits: StoreFixture.limits { $0.client.uploads = 2 })
    let (body, continuation) = AsyncStream<Data>.makeStream()
    let empty = ContentDigest(of: Data())
    try await withThrowingTaskGroup(of: Void.self) { group async throws in
      for _ in 0..<2 {
        group.addTask { [fixture] in
          _ = try await store.upload(empty, size: 0, from: fixture.client, body: body)
        }
      }
      while await store.usedBytes(by: fixture.client) < 2 * StoreFixture.block {
        await Task.yield()
      }
      await #expect(throws: StoreError.limitReached(.uploads)) {
        try await StoreFixture.upload(content, to: store, from: fixture.client)
      }
      #expect(try await StoreFixture.upload(content, to: store, from: ClientID()) == .stored)
      continuation.finish()
      group.cancelAll()
      while await group.nextResult() != nil {}
    }
    #expect(try await StoreFixture.upload(content, to: store, from: fixture.client) == .stored)
  }

  @Test("Announced uploads count toward free space and the number of files until they end")
  func announcedUploads() async throws {
    let limits = StoreFixture.limits { $0.client.files = 2 }
    let store = try fixture.open(limits: limits, freeBytes: 2 * StoreFixture.block + 1000)
    let other = ClientID()
    // Repeated, because a reservation that is not released would stop the next round.
    for round in 0..<3 {
      let first = await StoreFixture.startUpload(
        Data("a\(round)".utf8), to: store, from: fixture.client)
      let second = await StoreFixture.startUpload(
        Data("b\(round)".utf8), to: store, from: fixture.client)
      await #expect(throws: StoreError.limitReached(.freeSpace)) {
        try await StoreFixture.upload(content, to: store, from: other)
      }
      await #expect(throws: StoreError.limitReached(.files)) {
        try await StoreFixture.upload(Data("c".utf8), to: store, from: fixture.client)
      }
      for (task, continuation) in [first, second] {
        continuation.finish()
        await #expect(throws: StoreError.sizeMismatch) { try await task.value }
      }
      #expect(await store.usedBytes(by: fixture.client) == 0)
    }
  }

  @Test("The number of uploads of all clients is limited")
  func totalUploads() async throws {
    let limits = StoreFixture.limits { ($0.client.uploads, $0.uploads) = (1, 2) }
    let store = try fixture.open(limits: limits)
    let first = await StoreFixture.startUpload(content, to: store, from: ClientID())
    let second = await StoreFixture.startUpload(content, to: store, from: ClientID())
    await #expect(throws: StoreError.limitReached(.uploads)) {
      try await StoreFixture.upload(content, to: store, from: fixture.client)
    }
    for (task, continuation) in [first, second] {
      continuation.finish()
      await #expect(throws: StoreError.sizeMismatch) { try await task.value }
    }
    #expect(try await StoreFixture.upload(content, to: store, from: fixture.client) == .stored)
  }

  @Test("A cancelled upload is reported as cancelled and leaves nothing behind")
  func cancelledUpload() async throws {
    let store = try fixture.open()
    let (task, continuation) = await StoreFixture.startUpload(
      content, to: store, from: fixture.client)
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
    continuation.finish()
    #expect(await store.usedBytes(by: fixture.client) == 0)
    #expect(try fixture.files(of: fixture.client).isEmpty)
  }

  @Test("Two uploads of one file at the same time count once")
  func overlapping() async throws {
    let store = try fixture.open()
    let digest = ContentDigest(of: content)
    let streams = [AsyncStream<Data>.makeStream(), AsyncStream<Data>.makeStream()]
    async let first = store.upload(
      digest, size: 7, from: fixture.client, body: streams[0].stream)
    async let second = store.upload(
      digest, size: 7, from: fixture.client, body: streams[1].stream)
    // Both are past the check for a stored file as soon as both have reserved space.
    while await store.usedBytes(by: fixture.client) < 2 * StoreFixture.block {
      await Task.yield()
    }
    for (_, continuation) in streams {
      continuation.yield(content)
      continuation.finish()
    }
    #expect(Set([try await first, try await second]) == [.stored, .alreadyStored])
    #expect(await store.usedBytes(by: fixture.client) == StoreFixture.block)
    #expect(try fixture.files(of: fixture.client).count == 1)
  }

  @Test("A client can repair a file that was damaged between two runs", arguments: 0..<3)
  func repair(kind: Int) async throws {
    do {
      let store = try fixture.open()
      _ = try await fixture.request(to: store)
    }
    let damaged = StoreFixture.contents[0]
    switch kind {
    case 0: try Data("p".utf8).write(to: fixture.url(of: damaged))
    case 1: try Data("PLIST".utf8).write(to: fixture.url(of: damaged))
    default: try FileManager.default.removeItem(at: fixture.url(of: damaged))
    }
    let store = try fixture.open()
    #expect(try await StoreFixture.upload(damaged, to: store, from: fixture.client) == .stored)
    #expect(try Data(contentsOf: fixture.url(of: damaged)) == damaged)
    let intact = StoreFixture.contents[1]
    #expect(
      try await StoreFixture.upload(intact, to: store, from: fixture.client) == .alreadyStored)
    _ = try await store.submit(fixture.request(to: store), from: fixture.client)
    #expect(await store.usedBytes(by: fixture.client) == 5 * StoreFixture.block)
  }

  @Test("A file that disappears while the store is open can be sent again")
  func disappearedFile() async throws {
    let store = try fixture.open()
    _ = try await StoreFixture.upload(content, to: store, from: fixture.client)
    try FileManager.default.removeItem(at: fixture.url(of: content))
    #expect(try await StoreFixture.upload(content, to: store, from: fixture.client) == .stored)
    #expect(await store.usedBytes(by: fixture.client) == StoreFixture.block)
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

  @Test("A manifest with a wrong file size is not accepted")
  func wrongListedSize() async throws {
    let store = try fixture.open()
    _ = try await fixture.request(to: store)
    let (data, _) = try StoreFixture.manifest()
    let changed = Data(
      String(decoding: data, as: UTF8.self).replacing("\"size\":6", with: "\"size\":7").utf8)
    #expect(changed != data)
    let digest = ContentDigest(of: Data("binary".utf8))
    await #expect(throws: StoreError.missingFiles([digest])) {
      try await store.acceptManifest(
        changed, id: ContentDigest(of: changed), from: fixture.client)
    }
  }

  @Test("A known manifest is not accepted while one of its files is missing", arguments: 0..<3)
  func knownManifest(kind: Int) async throws {
    let (data, id) = try StoreFixture.manifest()
    let damaged = StoreFixture.contents[0]
    var store: Store? = try fixture.open()
    let request = try await fixture.request(to: store!)
    switch kind {
    case 0: try FileManager.default.removeItem(at: fixture.url(of: damaged))
    default:
      store = nil
      try Data("PLIST".utf8).write(to: fixture.url(of: damaged))
      store = try fixture.open()
      if kind == 2 {
        // A failed repair removes the damaged file, but the manifest is still known.
        await #expect(throws: StoreError.digestMismatch) {
          try await store!.upload(
            ContentDigest(of: damaged), size: 5, from: fixture.client,
            body: StoreFixture.parts(Data("wrong".utf8)))
        }
        await #expect(throws: StoreError.unknownArtifact) {
          try await store!.submit(request, from: fixture.client)
        }
      }
    }
    await #expect(throws: StoreError.missingFiles([ContentDigest(of: damaged)])) {
      try await store!.acceptManifest(data, id: id, from: fixture.client)
    }
    #expect(
      try await StoreFixture.upload(damaged, to: store!, from: fixture.client) == .stored)
    try await store!.acceptManifest(data, id: id, from: fixture.client)
    _ = try await store!.submit(request, from: fixture.client)
    #expect(await store!.usedBytes(by: fixture.client) == 5 * StoreFixture.block)
  }

  @Test("A complete artifact can be used again when no space is left")
  func reuseWithoutSpace() async throws {
    let (data, id) = try StoreFixture.manifest()
    do {
      let store = try fixture.open()
      _ = try await fixture.request(to: store)
    }
    let store = try fixture.open(
      limits: StoreFixture.limits { ($0.client.bytes, $0.client.manifests) = (1, 1) },
      freeBytes: 0)
    let request = try await fixture.request(to: store)
    try await store.acceptManifest(data, id: id, from: fixture.client)
    _ = try await store.submit(request, from: fixture.client)
  }

  @Test("A new manifest replaces the oldest one that no job needs")
  func manifestCount() async throws {
    let store = try fixture.open(limits: StoreFixture.limits { $0.client.manifests = 1 })
    let request = try await fixture.request(to: store)
    let job = try await store.submit(request, from: fixture.client)
    let changed = Data(
      String(decoding: try StoreFixture.manifest().data, as: UTF8.self)
        .replacing("\"sdkVersion\":\"27.1\"", with: "\"sdkVersion\":\"27.2\"").utf8)
    let id = ContentDigest(of: changed)
    await #expect(throws: StoreError.limitReached(.manifests)) {
      try await store.acceptManifest(changed, id: id, from: fixture.client)
    }
    _ = try await store.cancel(job.id, of: fixture.client)
    try await store.acceptManifest(changed, id: id, from: fixture.client)
    #expect(try await store.manifestData(ArtifactKey(client: fixture.client, id: id)) == changed)
    await #expect(throws: StoreError.unknownArtifact) {
      try await store.manifestData(job.artifact)
    }
  }

  @Test("A new manifest without space does not delete the old one")
  func manifestWithoutSpace() async throws {
    let used: Int64
    let artifact: ArtifactKey
    do {
      let store = try fixture.open()
      let request = try await fixture.request(to: store)
      let job = try await store.submit(request, from: fixture.client)
      _ = try await store.cancel(job.id, of: fixture.client)
      artifact = job.artifact
      used = await store.usedBytes(by: fixture.client)
    }
    let store = try fixture.open(
      limits: StoreFixture.limits {
        $0.client.manifests = 1
        $0.client.bytes = used
      })
    let changed = Data(
      String(decoding: try StoreFixture.manifest().data, as: UTF8.self)
        .replacing("\"sdkVersion\":\"27.1\"", with: "\"sdkVersion\":\"27.2\"").utf8)
    await #expect(throws: StoreError.limitReached(.space)) {
      try await store.acceptManifest(
        changed, id: ContentDigest(of: changed), from: fixture.client)
    }
    _ = try await store.manifestData(artifact)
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
  func openFile() async throws {
    let store = try fixture.open()
    _ = try await fixture.request(to: store)
    _ = try await StoreFixture.upload(content, to: store, from: fixture.client)
    let key = ArtifactKey(client: fixture.client, id: try StoreFixture.manifest().id)
    let listed = StoreFixture.contents[0]
    let file = try await store.open(ContentDigest(of: listed), in: key)
    #expect(file.size == Int64(listed.count))
    // An open file stays readable even if it is deleted.
    try FileManager.default.removeItem(at: fixture.url(of: listed))
    #expect(try file.handle.readToEnd() == listed)
    await #expect(throws: StoreError.unknownArtifact) {
      try await store.open(ContentDigest(of: content), in: key)
    }
    await #expect(throws: StoreError.unknownArtifact) {
      try await store.open(
        ContentDigest(of: listed), in: ArtifactKey(client: ClientID(), id: key.id))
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
      before = await store.allJobs()
      used = await store.usedBytes(by: fixture.client)
    }
    let store = try fixture.open()
    #expect(await store.allJobs() == before)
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
    #expect(await store.allJobs().isEmpty)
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
    #expect(try await store.job(stored.job.id, of: fixture.client) == stored)
    await #expect(throws: StoreError.unknownJob) {
      try await store.job(JobID(), of: fixture.client)
    }
  }

  @Test("A client sees and cancels only its own jobs")
  func foreignJob() async throws {
    let store = try fixture.open()
    let id = try await store.submit(fixture.request(to: store), from: fixture.client).job.id
    let other = ClientID()
    await #expect(throws: StoreError.unknownJob) { try await store.job(id, of: other) }
    await #expect(throws: StoreError.unknownJob) { try await store.cancel(id, of: other) }
    #expect(await store.jobs(of: other).isEmpty)
    #expect(await store.jobs(of: fixture.client).count == 1)
    #expect(try await store.cancel(id, of: fixture.client) == .cancelled)
  }

  @Test("A new job replaces the oldest finished one, but never an unfinished one")
  func jobCount() async throws {
    let store = try fixture.open()
    let request = try await fixture.request(to: store)
    var ids: [JobID] = []
    for _ in 0..<3 { ids.append(try await store.submit(request, from: fixture.client).job.id) }
    await #expect(throws: StoreError.limitReached(.jobs)) {
      try await store.submit(request, from: fixture.client)
    }
    _ = try await store.cancel(ids[1], of: fixture.client)
    let new = try await store.submit(request, from: fixture.client).job.id
    #expect(await Set(store.allJobs().map(\.job.id)) == [ids[0], ids[2], new])
  }

  @Test("The job that ended first is replaced, and only after the new one is stored")
  func replacement() async throws {
    let limits = StoreFixture.limits { $0.client.jobs = 2 }
    let start = Date(timeIntervalSince1970: 1_000_000_000)
    var ids: [JobID] = []
    do {
      let store = try fixture.open(at: start, limits: limits)
      let request = try await fixture.request(to: store)
      for _ in 0..<2 { ids.append(try await store.submit(request, from: fixture.client).job.id) }
      _ = try await store.cancel(ids[1], of: fixture.client)
      #expect(try await store.cancel(ids[1], of: fixture.client) == .tooLate)
    }
    let store = try fixture.open(at: start + 1, limits: limits)
    let request = try await fixture.request(to: store)
    _ = try await store.cancel(ids[0], of: fixture.client)
    let before = await store.allJobs()
    try FileManager.default.moveItem(at: fixture.url("jobs"), to: fixture.url("moved"))
    await #expect(throws: (any Error).self) {
      try await store.submit(request, from: fixture.client)
    }
    #expect(await store.allJobs() == before)
    try FileManager.default.moveItem(at: fixture.url("moved"), to: fixture.url("jobs"))
    let new = try await store.submit(request, from: fixture.client).job.id
    #expect(await Set(store.allJobs().map(\.job.id)) == [ids[0], new])
  }

  @Test("A client cannot remove the record that a job may still use the iPhone")
  func abandonedJob() async throws {
    let store = try fixture.open(limits: StoreFixture.limits { $0.client.jobs = 1 })
    let request = try await fixture.request(to: store)
    let id = try await store.submit(request, from: fixture.client).job.id
    try await store.update(id) { [runner] job in
      _ = try job.assign(to: runner, placement: .device(DeviceID()))
      _ = try job.requestStart(attempt: 1, runner: runner)
      try job.loseRunner(attempt: 1, runner: runner)
    }
    await #expect(throws: StoreError.limitReached(.jobs)) {
      try await store.submit(request, from: fixture.client)
    }
    _ = try await store.update(id) { [runner] in
      try $0.acceptLateReport(ContentDigest(of: Data()), attempt: 1, runner: runner)
    }
    let new = try await store.submit(request, from: fixture.client).job.id
    #expect(await store.allJobs().map(\.job.id) == [new])
  }

  @Test(
    "Limits that let one client use up everything or that end the process are refused",
    arguments: [
      StoreFixture.limits { $0.client.bytes = $0.totalBytes },
      StoreFixture.limits { $0.client.uploads = $0.uploads },
      StoreFixture.limits { $0.totalBytes = .max },
      StoreFixture.limits { $0.manifest.fileBytes = .max },
      StoreFixture.limits { $0.manifest.fileBytes = -1 },
      StoreFixture.limits { $0.attemptsPerJob = 0 },
    ])
  func inconsistentLimits(limits: StoreLimits) {
    #expect(throws: StoreError.inconsistentLimits) { try fixture.open(limits: limits) }
  }

  @Test("The standard limits are consistent")
  func standardLimits() {
    #expect(StoreLimits.standard.areConsistent)
  }

  @Test("A large job request is refused")
  func largeRequest() async throws {
    let store = try fixture.open()
    var request = try await fixture.request(to: store)
    request.hostRequirements[CapabilityKey("os")!] = .equals(
      .text(String(repeating: "x", count: 2000)))
    await #expect(throws: StoreError.limitReached(.jobRequestSize)) {
      try await store.submit(request, from: fixture.client)
    }
  }

  @Test("The times of the current attempt are recorded and survive a restart")
  func times() async throws {
    let start = Date(timeIntervalSince1970: 1_000_000_000)
    let id: JobID
    do {
      let store = try fixture.open(at: start)
      id = try await store.submit(fixture.request(to: store), from: fixture.client).job.id
    }
    do {
      let store = try fixture.open(at: start + 1)
      try await store.update(id) { [runner] job in
        _ = try job.assign(to: runner, placement: .device(DeviceID()))
      }
    }
    do {
      let store = try fixture.open(at: start + 2)
      _ = try await store.update(id) { [runner] in
        try $0.requestStart(attempt: 1, runner: runner)
      }
    }
    do {
      let store = try fixture.open(at: start + 3)
      try await store.update(id) { [runner] in try $0.loseRunner(attempt: 1, runner: runner) }
    }
    let store = try fixture.open(at: start + 4)
    // A late report changes the job, but not the time when it ended.
    _ = try await store.update(id) { [runner] in
      try $0.acceptLateReport(ContentDigest(of: Data()), attempt: 1, runner: runner)
    }
    let stored = try await store.job(id, of: fixture.client)
    #expect(stored.submittedAt == start)
    #expect(stored.assignedAt == start + 1)
    #expect(stored.startedAt == start + 2)
    #expect(stored.finishedAt == start + 3)
  }

  @Test("If a change cannot be written, the job stays as it was")
  func unwritable() async throws {
    let store = try fixture.open()
    let stored = try await store.submit(fixture.request(to: store), from: fixture.client)
    // Replaces the directory, because permissions do not stop a test that runs as root.
    try FileManager.default.moveItem(at: fixture.url("jobs"), to: fixture.url("moved"))
    try Data().write(to: fixture.url("jobs"))
    await #expect(throws: (any Error).self) {
      try await store.cancel(stored.job.id, of: fixture.client)
    }
    #expect(try await store.job(stored.job.id, of: fixture.client) == stored)
    try FileManager.default.removeItem(at: fixture.url("jobs"))
    try FileManager.default.moveItem(at: fixture.url("moved"), to: fixture.url("jobs"))
    #expect(try await store.cancel(stored.job.id, of: fixture.client) == .cancelled)
  }

  @Test("The store does not open with a job that it cannot read")
  func damagedJob() async throws {
    let name: String
    do {
      let store = try fixture.open()
      let stored = try await store.submit(fixture.request(to: store), from: fixture.client)
      name = "\(stored.job.id).json"
    }
    let url = fixture.url("jobs/\(name)")
    let data = try Data(contentsOf: url)
    func expectUnreadable(_ url: URL) {
      let error = #expect(throws: StoreError.self) { try fixture.open() }
      guard case .unreadableFile(url.path(), _) = error else {
        Issue.record("Unexpected error \(String(describing: error))")
        return
      }
    }
    try data.dropLast(10).write(to: url)
    expectUnreadable(url)
    // A copy under another name would be a second job.
    try data.write(to: url)
    let copy = fixture.url("jobs/\(JobID()).json")
    try data.write(to: copy)
    expectUnreadable(copy)
    try FileManager.default.removeItem(at: copy)
    // A link could lead to a file that somebody else controls.
    try FileManager.default.moveItem(at: url, to: fixture.url("elsewhere"))
    try FileManager.default.createSymbolicLink(
      at: url, withDestinationURL: fixture.url("elsewhere"))
    expectUnreadable(url)
  }

  @Test("A job file from a newer version is reported as such")
  func newerFormat() async throws {
    let url: URL
    do {
      let store = try fixture.open()
      let stored = try await store.submit(fixture.request(to: store), from: fixture.client)
      url = fixture.url("jobs/\(stored.job.id).json")
    }
    try Data(#"{"formatVersion":2,"new":true}"#.utf8).write(to: url)
    #expect(throws: StoreError.unknownFormatVersion(url.path(), 2)) { try fixture.open() }
  }

  /// If this test fails, a change in Core altered the format on disk. Keep reading the old format,
  /// or use a new format version.
  @Test("Jobs from the first version can still be read and are written the same way")
  func formatOnDisk() throws {
    let sample = #"""
      {"content":{"assignedAt":1,"client":"00000000-0000-0000-0000-000000000001","job":{"attemptCount":1,"id":"00000000-0000-0000-0000-000000000002","maximumAttempts":3,"request":{"hostRequirements":{"os":{"equals":{"_0":{"text":{"_0":"linux"}}}}},"limits":{"run":60},"work":{"iOSDeviceTests":{"artifact":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855","deviceRequirements":{"ios.version":{"atLeast":{"_0":"18"}}}}}},"state":{"running":{"_0":{"conclusion":{"outcome":"testsFailed","reason":"Why"},"hasStarted":true,"isCancellationRequested":true,"number":1,"placement":{"device":{"_0":"00000000-0000-0000-0000-000000000003"}},"runner":"00000000-0000-0000-0000-000000000004"}}}},"startedAt":2,"submittedAt":0},"formatVersion":1}
      """#
    let stored = try RecordDirectory<StoredJob>.decode(Data(sample.utf8), path: "sample")
    #expect(stored.job.attemptCount == 1)
    #expect(String(decoding: try RecordDirectory.encode(stored), as: UTF8.self) == sample)
  }

  @Test("Lower limits do not make stored data unreadable")
  func lowerLimits() async throws {
    let request: JobRequest
    do {
      let store = try fixture.open()
      request = try await fixture.request(to: store)
    }
    let limits = StoreFixture.limits {
      $0.manifest = .init(manifestBytes: 1, fileCount: 1, fileBytes: 1, totalBytes: 1)
      $0.client = .init(bytes: 1, files: 1, manifests: 1, jobs: 1, uploads: 1)
    }
    let store = try fixture.open(limits: limits)
    #expect(store.droppedArtifacts.isEmpty)
    #expect(try await store.submit(request, from: fixture.client).job.state == .queued)
  }

  @Test("A damaged or incomplete artifact is dropped without stopping the start", arguments: 0..<2)
  func droppedArtifact(kind: Int) async throws {
    let request: JobRequest
    do {
      let store = try fixture.open()
      request = try await fixture.request(to: store)
    }
    let id = try StoreFixture.manifest().id
    if kind == 0 {
      try Data("{}".utf8).write(to: fixture.url("clients/\(fixture.client)/manifests/\(id)"))
    } else {
      try FileManager.default.removeItem(at: fixture.url(of: StoreFixture.contents[0]))
    }
    let store = try fixture.open()
    #expect(
      store.droppedArtifacts == [
        DroppedArtifact(
          artifact: ArtifactKey(client: fixture.client, id: id),
          reason: kind == 0
            ? .damaged(.digestMismatch)
            : .missingFiles([ContentDigest(of: StoreFixture.contents[0])]))
      ])
    let path = fixture.url("clients/\(fixture.client)/manifests/\(id)").path()
    #expect(!FileManager.default.fileExists(atPath: path))
    await #expect(throws: StoreError.unknownArtifact) {
      try await store.submit(request, from: fixture.client)
    }
    _ = try await store.submit(fixture.request(to: store), from: fixture.client)
  }

  @Test("A manifest that cannot be read or is from a newer version is kept and stops the start")
  func unreadableManifest() async throws {
    do {
      let store = try fixture.open()
      _ = try await fixture.request(to: store)
    }
    let directory = fixture.url("clients/\(fixture.client)/manifests")
    let intact = directory.appending(path: "\(try StoreFixture.manifest().id)")
    let moved = fixture.url("moved")
    // A link cannot be read. Permissions would not stop a test that runs as root.
    try FileManager.default.moveItem(at: intact, to: moved)
    try FileManager.default.createSymbolicLink(at: intact, withDestinationURL: moved)
    let error = #expect(throws: StoreError.self) { try fixture.open() }
    guard case .unreadableFile(intact.path(), _) = error else {
      Issue.record("Unexpected error \(String(describing: error))")
      return
    }
    try FileManager.default.removeItem(at: intact)
    try FileManager.default.moveItem(at: moved, to: intact)

    let newer = Data(#"{"formatVersion":99}"#.utf8)
    let url = directory.appending(path: "\(ContentDigest(of: newer))")
    try newer.write(to: url)
    #expect(throws: StoreError.unknownFormatVersion(url.path(), 99)) { try fixture.open() }
    #expect(try Data(contentsOf: url) == newer)
  }

  @Test("A manifest that disappears while the store is open can be sent again")
  func disappearedManifest() async throws {
    let store = try fixture.open()
    let request = try await fixture.request(to: store)
    let used = await store.usedBytes(by: fixture.client)
    let id = try StoreFixture.manifest().id
    try FileManager.default.removeItem(
      at: fixture.url("clients/\(fixture.client)/manifests/\(id)"))
    await #expect(throws: StoreError.unknownArtifact) {
      try await store.submit(request, from: fixture.client)
    }
    _ = try await store.submit(fixture.request(to: store), from: fixture.client)
    #expect(await store.usedBytes(by: fixture.client) == used)
  }

  @Test("A directory that others can enter is refused", arguments: ["", "jobs", "clients"])
  func unsafeDirectory(path: String) throws {
    do { _ = try fixture.open() }
    let url = path.isEmpty ? fixture.directory : fixture.url(path)
    try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: url.path())
    #expect(throws: StorageError.unsafeDirectory(url.path())) { try fixture.open() }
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
      #expect(throws: StorageError.alreadyInUse) { try fixture.open() }
      withExtendedLifetime(store) {}
    }
    #expect(throws: Never.self) { try fixture.open() }
  }
}

@Suite("Expiry", .serialized)
struct ExpiryTests {
  let fixture = StoreFixture()
  /// In the past, so that a real modification time would be too new.
  let start = Date(timeIntervalSince1970: 1_000_000_000)
  let expiry = Store.Expiry(jobs: 100, manifests: 10, files: 10)

  @Test("An artifact stays while a job needs it and for a while after the job")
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
      _ = try await store.cancel(id, of: fixture.client)
    }
    do {
      let store = try fixture.open(at: start + 1009)
      try await store.expire(expiry)
      #expect(try fixture.files(of: fixture.client).count == 5)
    }
    do {
      let store = try fixture.open(at: start + 1011)
      try await store.expire(expiry)
      #expect(try fixture.files(of: fixture.client).isEmpty)
      #expect(await store.usedBytes(by: fixture.client) == 0)
      #expect(await store.allJobs().count == 1)
    }
    let store = try fixture.open(at: start + 1101)
    try await store.expire(expiry)
    #expect(await store.allJobs().isEmpty)
  }

  @Test("A file without a manifest stays until its period is over, also after a restart")
  func unlistedFile() async throws {
    let content = Data("content".utf8)
    for (offset, result) in [(0, Store.UploadResult.stored), (9, .alreadyStored)] {
      let store = try fixture.open(at: start + Double(offset))
      #expect(try await StoreFixture.upload(content, to: store, from: fixture.client) == result)
      try await store.expire(expiry)
    }
    for (offset, count) in [(18, 1), (20, 0)] {
      let store = try fixture.open(at: start + Double(offset))
      try await store.expire(expiry)
      #expect(try fixture.files(of: fixture.client).count == count)
    }
  }

  @Test("Sending a manifest again keeps the artifact")
  func resentManifest() async throws {
    let (data, id) = try StoreFixture.manifest()
    do {
      let store = try fixture.open(at: start)
      _ = try await fixture.request(to: store)
    }
    do {
      let store = try fixture.open(at: start + 1000)
      try await store.acceptManifest(data, id: id, from: fixture.client)
    }
    let store = try fixture.open(at: start + 1009)
    try await store.expire(expiry)
    #expect(try fixture.files(of: fixture.client).count == 5)
  }

  @Test("Files stay while the client sends the missing ones")
  func missingFilesKeepOthers() async throws {
    let (data, id) = try StoreFixture.manifest()
    do {
      let store = try fixture.open(at: start)
      for content in StoreFixture.contents.dropLast() {
        _ = try await StoreFixture.upload(content, to: store, from: fixture.client)
      }
    }
    let store = try fixture.open(at: start + 1000)
    let last = StoreFixture.contents.last!
    await #expect(throws: StoreError.missingFiles([ContentDigest(of: last)])) {
      try await store.acceptManifest(data, id: id, from: fixture.client)
    }
    try await store.expire(expiry)
    _ = try await StoreFixture.upload(last, to: store, from: fixture.client)
    try await store.acceptManifest(data, id: id, from: fixture.client)
  }

  @Test("Submitting a job renews the artifact")
  func submissionRenews() async throws {
    let request: JobRequest
    do {
      let store = try fixture.open(at: start)
      request = try await fixture.request(to: store)
    }
    let store = try fixture.open(at: start + 1000)
    _ = try await store.submit(request, from: fixture.client)
    let id = try StoreFixture.manifest().id
    let attributes = try FileManager.default.attributesOfItem(
      atPath: fixture.url("clients/\(fixture.client)/manifests/\(id)").path())
    #expect(attributes[.modificationDate] as? Date == start + 1000)
  }

  @Test("A file that cannot be deleted does not stop the expiry of the others")
  func failedExpiry() async throws {
    let contents = (0..<5).map { Data([UInt8($0)]) }
    do {
      let store = try fixture.open(at: start)
      for content in contents {
        _ = try await StoreFixture.upload(content, to: store, from: fixture.client)
      }
    }
    let store = try fixture.open(at: start + 1000)
    // A directory in place of the file cannot be deleted like a file, not even by root.
    let url = fixture.url(of: contents[2])
    try FileManager.default.removeItem(at: url)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    await #expect(throws: (any Error).self) { try await store.expire(expiry) }
    #expect(try fixture.files(of: fixture.client) == ["files/\(url.lastPathComponent)"])
    #expect(await store.usedBytes(by: fixture.client) == StoreFixture.block)
  }

  @Test("The period of a file starts at the end of its upload, also after a restart")
  func slowUpload() async throws {
    let content = Data("content".utf8)
    // The clock moves when this file appears. `Mutex` would need macOS 15.
    let marker = fixture.url("later")
    do {
      let store = try Store(
        directory: fixture.directory, limits: StoreFixture.limits,
        now: { [start] in
          FileManager.default.fileExists(atPath: marker.path()) ? start + 1000 : start
        }, freeBytes: { .max })
      let (task, continuation) = await StoreFixture.startUpload(
        content, to: store, from: fixture.client)
      try Data().write(to: marker)
      continuation.yield(content)
      continuation.finish()
      #expect(try await task.value == .stored)
    }
    let store = try fixture.open(at: start + 1009)
    try await store.expire(expiry)
    #expect(try fixture.files(of: fixture.client).count == 1)
  }

  @Test("Expiry does not touch an upload that is still running")
  func runningUpload() async throws {
    let store = try fixture.open(at: start)
    let content = Data("content".utf8)
    let (body, continuation) = AsyncStream<Data>.makeStream()
    async let result = store.upload(
      ContentDigest(of: content), size: 7, from: fixture.client, body: body)
    while await store.usedBytes(by: fixture.client) == 0 { await Task.yield() }
    try await store.expire(Store.Expiry(jobs: -1, manifests: -1, files: -1))
    continuation.yield(content)
    continuation.finish()
    #expect(try await result == .stored)
  }
}
