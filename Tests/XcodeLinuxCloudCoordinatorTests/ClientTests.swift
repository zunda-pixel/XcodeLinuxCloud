import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import Testing
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

@testable import XcodeLinuxCloudClient
@testable import XcodeLinuxCloudCoordinator

extension ServerFixture {
  var coordinator: PairedCoordinator {
    PairedCoordinator(
      address: PrivateAddress("127.0.0.1")!, port: port, certificate: identity.certificate)
  }
}

/// The library of `xlc` against a real coordinator.
@Suite("Client", .timeLimit(.minutes(1)))
struct ClientTests {
  func withServer(_ test: (ServerFixture) async throws -> Void) async throws {
    try await CoordinatorServerTests().withServer({ _ in }, test)
  }

  @Test("A client pairs, and its token works")
  func pairing() async throws {
    try await withServer { server async throws in
      let offer = try await server.pairing.open()
      let (codes, code) = AsyncStream<PairingCode>.makeStream()
      async let owner = {
        _ = try await server.pairing.request(for: offer)
        for await code in codes {
          do { return try await server.pairing.accept(offer, code: code.description) } catch {
            // The client would otherwise wait until the test runs out of time.
            try await server.pairing.decline(offer)
            throw error
          }
        }
        throw CancellationError()
      }()
      let jobs = try await CoordinatorConnection.withConnection(to: server.coordinator) {
        let token = try await $0.pair(offer.secret, name: MachineName("Mac")!) { code.yield($0) }
        return try await $0.jobs(token: token)
      }
      #expect(jobs.isEmpty)
      #expect(try await owner.name.description == "Mac")
    }
  }

  @Test("A client hears why a pairing ended")
  func failedPairing() async throws {
    try await withServer { server async throws in
      let coordinator = server.coordinator
      @Sendable func pair(_ secret: Secret) async throws -> Secret {
        try await CoordinatorConnection.withConnection(to: coordinator) {
          try await $0.pair(secret, name: MachineName("Mac")!) { _ in }
        }
      }
      await #expect(throws: ClientFailure.pairing(.unauthorized)) { try await pair(Secret()) }
      let declined = try await server.pairing.open()
      let first = Task { try await pair(declined.secret) }
      _ = try await server.pairing.request(for: declined)
      try await server.pairing.decline(declined)
      await #expect(throws: ClientFailure.pairing(.pairingDeclined)) { try await first.value }
      await #expect(throws: ClientFailure.pairing(.pairingAlreadyUsed)) {
        try await pair(declined.secret)
      }
    }
  }

  @Test("A client lists, reads, and cancels its jobs")
  func jobs() async throws {
    try await withServer { server async throws in
      for content in StoreFixture.contents { _ = try await server.upload(content) }
      let (manifest, id) = try StoreFixture.manifest()
      try await server.store.acceptManifest(manifest, id: id, from: server.client)
      let request = JobRequest(work: .iOSDeviceTests(artifact: id, deviceRequirements: [:]))
      let job = try await server.store.submit(request, from: server.client).job.id
      let token = server.token
      try await CoordinatorConnection.withConnection(to: server.coordinator) {
        client async throws in
        #expect(try await client.jobs(token: token).map(\.id) == [job])
        #expect(try await client.job(job, token: token).job.request == request)
        #expect(try await client.cancel(job, token: token) == .cancelled)
        #expect(try await client.cancel(job, token: token) == .tooLate)
        #expect(try await client.jobs(token: token).map(\.outcome) == [.cancelled])
        await #expect(throws: ClientFailure.refused(APIError(.unknownJob))) {
          try await client.job(JobID(), token: token)
        }
        await #expect(throws: ClientFailure.refused(APIError(.unauthorized))) {
          try await client.jobs(token: Secret())
        }
      }
    }
  }

  @Test("A client does not talk to another machine that answers")
  func impostor() async throws {
    try await withServer { server async throws in
      let directory = server.root.appending(path: "other")
      let other = try CoordinatorIdentity.create(in: directory)
      let coordinator = PairedCoordinator(
        address: PrivateAddress("127.0.0.1")!, port: server.port, certificate: other.certificate)
      let token = server.token
      let error = await #expect(throws: ClientFailure.self) {
        try await CoordinatorConnection.withConnection(to: coordinator) {
          try await $0.jobs(token: token)
        }
      }
      guard case .unreachable = error else {
        Issue.record("Unexpected error \(String(describing: error))")
        return
      }
    }
  }

  @Test("Only failed tests end with 1")
  func exitCodes() throws {
    #expect(JobOutcome.allCases.filter { CommandStatus.code(for: $0) == 0 } == [.passed])
    #expect(JobOutcome.allCases.filter { CommandStatus.code(for: $0) == 1 } == [.testsFailed])
    let coordinator = PairedCoordinator(
      address: PrivateAddress("127.0.0.1")!, port: 1, certificate: "")
    for failure in [
      ClientFailure.unreachable(coordinator, reason: ""), .refused(APIError(.unavailable)),
      .pairing(.limitReached),
    ] { #expect(CommandStatus.code(for: failure) == 69) }
    for failure in [
      ClientFailure.notPaired, .alreadyPaired, .damagedCertificate, .unexpectedAnswer,
      .refused(APIError(.unauthorized)), .refused(APIError(.unknownJob)),
      .pairing(.pairingDeclined),
    ] { #expect(CommandStatus.code(for: failure) == 70) }
    #expect(CommandStatus.code(for: CancellationError()) == 130)
    let path = try RelativePath("a")
    #expect(CommandStatus.code(for: ProductsProblem.changed(path)) == 69)
    #expect(CommandStatus.code(for: ProductsProblem.missing(path)) == 70)
    #expect(CommandStatus.code(for: PairingStoreError.keychain(1)) == 70)
  }
}

/// Has the pinned certificate, but answers whatever a test wants.
struct FakeCoordinator {
  let root = FileManager.default.temporaryDirectory.appending(path: "fake-\(UUID())")
  let coordinator: PairedCoordinator
  private let channel: any Channel

  private final class Answer: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer
    private let text: String
    private var hasAnswered = false

    init(_ text: String) { self.text = text }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
      guard !hasAnswered else { return }
      hasAnswered = true
      context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: text)), promise: nil)
    }

    /// The client closes the connection when it refuses the certificate.
    func errorCaught(context: ChannelHandlerContext, error: any Error) {
      context.close(promise: nil)
    }
  }

  /// Answers every connection with the same lines, whose answer never ends.
  init(
    lines: [String], hostName: String = PairingText.hostName, maximumTLS: TLSVersion? = nil
  ) async throws {
    let body = lines.map { $0 + "\n" }.joined()
    let text = "HTTP/1.1 200 OK\r\nContent-Length: 1000000\r\n\r\n" + body
    try await self.init(hostName: hostName, maximumTLS: maximumTLS) {
      try $0.addHandler(Answer(text))
    }
  }

  typealias Reply = (status: HTTPResponseStatus, body: Data)

  /// Answers every complete request.
  init(reply: @escaping @Sendable (_ path: String) -> Reply) async throws {
    try await self.init {
      try $0.configureHTTPServerPipeline()
      try $0.addHandler(Requests(reply))
    }
  }

  private final class Requests: ChannelInboundHandler {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    private let reply: @Sendable (String) -> Reply
    private var path = ""

    init(_ reply: @escaping @Sendable (String) -> Reply) { self.reply = reply }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
      switch unwrapInboundIn(data) {
      case .head(let head): path = head.uri
      case .body: break
      case .end:
        let (status, body) = reply(path)
        let headers = HTTPHeaders([("Content-Length", "\(body.count)")])
        let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(ByteBuffer(bytes: body)))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
      }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
      context.close(promise: nil)
    }
  }

  private init(
    hostName: String = PairingText.hostName, maximumTLS: TLSVersion? = nil,
    addHandlers: @escaping @Sendable (ChannelPipeline.SynchronousOperations) throws -> Void
  ) async throws {
    let identity = try CoordinatorIdentity.create(in: root, now: Date(), hostName: hostName)
    var tls = TLSConfiguration.makeServerConfiguration(
      certificateChain: [
        .certificate(try NIOSSLCertificate(bytes: Array(identity.certificate.utf8), format: .pem))
      ],
      privateKey: .privateKey(
        try NIOSSLPrivateKey(bytes: Array(identity.privateKey.utf8), format: .pem)))
    tls.maximumTLSVersion = maximumTLS
    let context = try NIOSSLContext(configuration: tls)
    channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .childChannelInitializer { channel in
        channel.eventLoop.makeCompletedFuture {
          try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: context))
          try addHandlers(channel.pipeline.syncOperations)
        }
      }
      .bind(host: "127.0.0.1", port: 0).get()
    coordinator = PairedCoordinator(
      address: PrivateAddress("127.0.0.1")!, port: channel.localAddress!.port!,
      certificate: identity.certificate)
  }

  /// Runs the test and stops the server afterwards.
  func use(_ test: (PairedCoordinator) async throws -> Void) async throws {
    let result: Result<Void, any Error>
    do { result = .success(try await test(coordinator)) } catch { result = .failure(error) }
    try await channel.close()
    try FileManager.default.removeItem(at: root)
    try result.get()
  }
}

/// The library of `xlc` against a coordinator that does not behave.
@Suite("Client of a hostile coordinator", .timeLimit(.minutes(1)))
struct HostileCoordinatorTests {
  /// So long that no test reaches them.
  var limits = CoordinatorConnection.TimeLimits(pairing: .seconds(50), answer: .seconds(50))
  let nonce = #"{"nonce":"\#(PairingNonce().text)"}"#
  let token = #"{"token":"\#(Secret().text)"}"#

  func failure(
    _ coordinator: PairedCoordinator,
    _ operation: @Sendable (CoordinatorConnection) async throws -> Void
  ) async -> ClientFailure? {
    await #expect(throws: ClientFailure.self) {
      try await CoordinatorConnection.withConnection(to: coordinator, limits: limits, operation)
    }
  }

  @Test(
    "The pinned certificate alone is not enough",
    arguments: [("other.internal", nil), (PairingText.hostName, TLSVersion.tlsv12)])
  func verification(hostName: String, maximumTLS: TLSVersion?) async throws {
    try await FakeCoordinator(lines: [nonce, token], hostName: hostName, maximumTLS: maximumTLS)
      .use { coordinator in
        let failure = await failure(coordinator) {
          _ = try await $0.pair(Secret(), name: MachineName("Mac")!) { _ in }
        }
        guard case .unreachable = failure else {
          Issue.record("Unexpected failure \(String(describing: failure))")
          return
        }
      }
  }

  @Test("A pairing accepts a token only after one nonce")
  func order() async throws {
    // Shows that the answers below fail only because of their order.
    try await FakeCoordinator(lines: [nonce, token]).use { coordinator in
      try await CoordinatorConnection.withConnection(to: coordinator, limits: limits) {
        _ = try await $0.pair(Secret(), name: MachineName("Mac")!) { _ in }
      }
    }
    for lines in [[token], [nonce, nonce, token], ["{}"], ["no JSON"]] {
      try await FakeCoordinator(lines: lines).use { coordinator in
        let failure = await failure(coordinator) {
          _ = try await $0.pair(Secret(), name: MachineName("Mac")!) { _ in }
        }
        #expect(failure == .unexpectedAnswer, "\(lines.count) lines")
      }
    }
  }

  @Test("Nothing waits forever for the rest of an answer")
  func silence() async throws {
    var tests = self
    // Long enough for a slow machine to receive the answer.
    tests.limits = .init(pairing: .seconds(3), answer: .seconds(3))
    try await FakeCoordinator(lines: [nonce]).use { coordinator in
      let failure = await tests.failure(coordinator) {
        _ = try await $0.pair(Secret(), name: MachineName("Mac")!) { _ in }
      }
      #expect(failure == .pairing(.pairingExpired))
    }
    try await FakeCoordinator(lines: ["["]).use { coordinator in
      let failure = await tests.failure(coordinator) { _ = try await $0.jobs(token: Secret()) }
      guard case .unreachable(_, let reason) = failure else {
        Issue.record("Unexpected failure \(String(describing: failure))")
        return
      }
      #expect(reason == "The answer did not end in time")
    }
  }
}

@Suite("Stored pairing of a client")
struct PairingStoreTests {
  /// The parent is missing too, like `~/.config` on a new machine.
  let parent = FileManager.default.temporaryDirectory.appending(path: "pairing-\(UUID())")
  var directory: URL { parent.appending(path: "config/xlc") }
  let coordinator = PairedCoordinator(
    address: PrivateAddress("192.168.1.5")!, port: 7443, certificate: "certificate")

  func open() -> PairingStore {
    PairingStore(directory: directory, tokens: FileTokenStore())
  }

  @Test("A pairing is private to the user and can be forgotten")
  func persistence() throws {
    defer { try? FileManager.default.removeItem(at: parent) }
    #expect(try open().load() == nil)
    #expect(throws: ClientFailure.notPaired) { try open().beginChange().remove() }
    let token = Secret()
    try open().beginChange().save(coordinator, token: token)
    let loaded = try #require(try open().load())
    #expect(loaded.coordinator == coordinator)
    #expect(loaded.token.text == token.text)
    for (path, mode) in [
      ("", 0o700), ("pairing", 0o700), ("pairing/coordinator.json", 0o600),
    ] {
      let attributes = try FileManager.default.attributesOfItem(
        atPath: directory.appending(path: path).path())
      #expect(attributes[.posixPermissions] as? Int == mode)
    }
    let content = try String(
      contentsOf: directory.appending(path: "pairing/coordinator.json"), encoding: .utf8)
    #expect(!content.contains(token.text))
    try open().beginChange().remove()
    #expect(try open().load() == nil)
    let files = directory.appending(path: "pairing").path()
    #expect(try FileManager.default.contentsOfDirectory(atPath: files).isEmpty)
  }

  @Test("An address that is not private is refused, also from the file")
  func changedAddress() throws {
    defer { try? FileManager.default.removeItem(at: parent) }
    try open().beginChange().save(coordinator, token: Secret())
    let file = directory.appending(path: "pairing/coordinator.json")
    let content = try String(contentsOf: file, encoding: .utf8)
    try Data(content.replacing("192.168.1.5", with: "8.8.8.8").utf8).write(to: file)
    #expect(throws: PairingStoreError.damaged) { try open().load() }
    // Whatever is there can be removed.
    try open().beginChange().remove()
    #expect(try open().load() == nil)
    #expect(throws: ClientFailure.notPaired) { try open().beginChange().remove() }
  }

  @Test("A token without its coordinator can be removed, and never reaches another one")
  func partialStates() throws {
    defer { try? FileManager.default.removeItem(at: parent) }
    let files = directory.appending(path: "pairing")
    try open().beginChange().save(coordinator, token: Secret())
    let names = try FileManager.default.contentsOfDirectory(atPath: files.path())
    #expect(names.count == 2)
    for name in names where name.hasPrefix("token") {
      let mode = try FileManager.default.attributesOfItem(
        atPath: files.appending(path: name).path())[.posixPermissions]
      #expect(mode as? Int == 0o600)
    }
    let old = try Data(contentsOf: files.appending(path: "coordinator.json"))
    // An interruption between the two steps of saving leaves only a token.
    try FileManager.default.removeItem(at: files.appending(path: "coordinator.json"))
    #expect(try open().load() == nil)
    try open().beginChange().remove()
    #expect(try FileManager.default.contentsOfDirectory(atPath: files.path()).isEmpty)

    let other = PairedCoordinator(
      address: PrivateAddress("192.168.1.6")!, port: 7443, certificate: "other")
    try open().beginChange().save(other, token: Secret())
    try old.write(to: files.appending(path: "coordinator.json"))
    #expect(try open().load() == nil)
  }

  /// Fails like a Keychain that the user does not unlock.
  struct LockedTokenStore: TokenStore {
    struct Locked: Error {}
    func load(for coordinator: PairedCoordinator, in directory: StorageDirectory) -> Secret? { nil }
    func save(
      _ token: Secret, for coordinator: PairedCoordinator, in directory: StorageDirectory
    ) throws { throw Locked() }
    func removeAll(in directory: StorageDirectory) -> Bool { false }
  }

  @Test("Without its token, a coordinator is not stored")
  func lockedKeychain() throws {
    defer { try? FileManager.default.removeItem(at: parent) }
    let store = PairingStore(directory: directory, tokens: LockedTokenStore())
    #expect(throws: LockedTokenStore.Locked.self) {
      try store.beginChange().save(coordinator, token: Secret())
    }
    let files = directory.appending(path: "pairing").path()
    #expect(try FileManager.default.contentsOfDirectory(atPath: files).isEmpty)
  }

  @Test("A pairing of a newer version is recognized, whatever else it contains")
  func newerVersion() throws {
    defer { try? FileManager.default.removeItem(at: parent) }
    try open().beginChange().save(coordinator, token: Secret())
    let file = directory.appending(path: "pairing/coordinator.json")
    try Data(#"{"formatVersion":2,"coordinators":[]}"#.utf8).write(to: file)
    #expect(throws: PairingStoreError.unknownFormatVersion(2)) { try open().load() }
    let content = try String(contentsOf: file, encoding: .utf8)
    #expect(content.contains("coordinators"))
  }

  @Test("The usual place follows the environment, but never the current directory")
  func standard() throws {
    defer { try? FileManager.default.removeItem(at: parent) }
    // The store of the platform could be the real Keychain, so nothing is stored here.
    for (environment, path) in [
      (["XDG_CONFIG_HOME": "/a", "HOME": "/b"], "/a/xlc"), (["HOME": "/b"], "/b/.config/xlc"),
      (["XDG_CONFIG_HOME": "a", "HOME": "/b"], "/b/.config/xlc"),
    ] {
      #expect(PairingStore.standard(environment: environment).url.path() == path)
    }
    #expect(PairingStore.standard(environment: ["HOME": ""]).url.path().hasPrefix("/"))
    #expect(
      PairingStore.standard(environment: ["HOME": ""]).url
        == PairingStore.standard(environment: [:]).url)
  }

  @Test("A directory in one that others can write to is refused")
  func openParent() throws {
    defer { try? FileManager.default.removeItem(at: parent) }
    try open().beginChange().save(coordinator, token: Secret())
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o777], ofItemAtPath: directory.deletingLastPathComponent().path())
    #expect(throws: PairingStoreError.self) { try open().load() }
    #expect(throws: PairingStoreError.self) { try open().beginChange() }
  }

  @Test("A command that reads does not disturb one that writes, and only one can write")
  func simultaneous() throws {
    defer { try? FileManager.default.removeItem(at: parent) }
    let change = try open().beginChange()
    // The file that the other command is writing right now.
    let temporary = directory.appending(path: "pairing/tmp-other")
    try Data().write(to: temporary)
    #expect(try open().load() == nil)
    #expect(FileManager.default.fileExists(atPath: temporary.path()))
    #expect(throws: PairingStoreError.alreadyChanging) { try open().beginChange() }
    try change.save(coordinator, token: Secret())
    #expect(try open().load()?.coordinator == coordinator)
  }

  @Test("A directory that others can enter is refused")
  func openDirectory() throws {
    defer { try? FileManager.default.removeItem(at: parent) }
    try open().beginChange().save(coordinator, token: Secret())
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: directory.path())
    #expect(throws: StorageError.self) { try open().load() }
  }
}
