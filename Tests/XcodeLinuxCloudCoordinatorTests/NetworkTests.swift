import AsyncHTTPClient
import Foundation
import HTTPTypes
import Logging
import NIOCore
import NIOEmbedded
import NIOFoundationCompat
import NIOHTTPTypes
import NIOPosix
import NIOSSL
import ServiceLifecycleTestKit
import Testing
import X509
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

@testable import XcodeLinuxCloudCoordinator

@Suite("Addresses to listen on")
struct PrivateAddressTests {
  @Test(
    "Private and loopback addresses are accepted",
    arguments: [
      "127.0.0.1", "10.0.0.1", "172.16.0.1", "172.31.255.254", "192.168.1.5", "100.64.0.1",
      "100.127.255.254", "::1", "fd00::1", "fc00::1", "FD12:3456:789a::BCDE",
    ])
  func accepted(text: String) {
    #expect(PrivateAddress(text)?.description == text)
  }

  @Test(
    "Every other address is refused",
    arguments: [
      "0.0.0.0", "::", "8.8.8.8", "172.15.0.1", "172.32.0.1", "192.169.0.1", "100.63.0.1",
      "100.128.0.1", "169.254.1.1", "224.0.0.1", "255.255.255.255", "2001:db8::1", "fe80::1",
      "fe80::1%eth0", "ff02::1", "::ffff:192.168.1.5", "::192.168.1.5", "::ffff:0.0.0.0",
      "localhost", "", " 10.0.0.1", "10.0.0.1 ", "10.1", "010.0.0.1", "10.00.0.1", "0012.0.0.1",
      "+10.0.0.1", "10.0.0.256", "10.0.0.1.", ".10.0.0.1", "10..0.0.1", "10.0.0.0.1", "0x0a000001",
      "10.0.0.1:80", "[::1]", "::1%lo0", "::1%", "fd00::1%lo0", "fd00::1%nosuchif",
      "fd00::010.0.0.1", "fd00::10.0.0.1", "10.0.0.1\0", "*",
    ])
  func refused(text: String) {
    #expect(PrivateAddress(text) == nil)
  }
}

@Suite("Identity of the coordinator")
struct CoordinatorIdentityTests {
  let directory = FileManager.default.temporaryDirectory.appending(path: "identity-\(UUID())")

  @Test("An identity is created once and stays the same")
  func persistence() throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    #expect(throws: CoordinatorIdentity.Failure.missing) {
      try CoordinatorIdentity.load(from: directory)
    }
    let created = try CoordinatorIdentity.create(in: directory)
    let loaded = try CoordinatorIdentity.load(from: directory)
    #expect(loaded.certificate == created.certificate)
    #expect(loaded.privateKey == created.privateKey)
    #expect(throws: CoordinatorIdentity.Failure.alreadyExists) {
      try CoordinatorIdentity.create(in: directory)
    }
    let file = directory.appending(path: "identity/identity.json").path()
    let attributes = try FileManager.default.attributesOfItem(atPath: file)
    #expect(attributes[.posixPermissions] as? Int == 0o600)
  }

  /// https://support.apple.com/en-us/103769 and RFC 5280
  @Test("The certificate has what Apple's systems require")
  func certificate() throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    for index in 0..<20 {
      let identity = try CoordinatorIdentity.create(in: directory.appending(path: "\(index)"))
      let certificate = try Certificate(pemEncoded: identity.certificate)
      // One more byte would come in front of a first byte of 0x80 or more.
      #expect(certificate.serialNumber.bytes.count < 20)
      let days = certificate.notValidAfter.timeIntervalSince(certificate.notValidBefore) / 86400
      #expect(days <= 825)
      #expect(certificate.notValidBefore < Date())
      #expect(
        try certificate.extensions.extendedKeyUsage.map(Array.init) == [.serverAuth])
      #expect(try certificate.extensions.basicConstraints == .notCertificateAuthority)
      #expect(
        try certificate.extensions.subjectAlternativeNames.map(Array.init)
          == [.dnsName(CoordinatorIdentity.hostName)])
    }
  }

  @Test("Of many commands at once, only one creates an identity")
  func concurrentCreation() async throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    // Many rounds, because the commands disturb each other only at certain moments.
    for round in 0..<100 {
      let directory = directory.appending(path: "\(round)")
      let created = await withTaskGroup(of: CoordinatorIdentity?.self) { group in
        for _ in 0..<10 {
          group.addTask { @concurrent in try? CoordinatorIdentity.create(in: directory) }
        }
        return await group.reduce(into: [CoordinatorIdentity]()) {
          if let identity = $1 { $0.append(identity) }
        }
      }
      try #require(created.count == 1)
      let loaded = try CoordinatorIdentity.load(from: directory)
      #expect(loaded.certificate == created.first?.certificate)
    }
  }

  @Test("Replacing an identity makes a new key, also if the old file is damaged")
  func replacement() throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    #expect(throws: CoordinatorIdentity.Failure.missing) {
      try CoordinatorIdentity.replace(in: directory)
    }
    let first = try CoordinatorIdentity.create(in: directory)
    let second = try CoordinatorIdentity.replace(in: directory)
    #expect(second.certificate != first.certificate)
    #expect(second.privateKey != first.privateKey)
    #expect(try CoordinatorIdentity.load(from: directory).certificate == second.certificate)
    try Data().write(to: directory.appending(path: "identity/identity.json"))
    let third = try CoordinatorIdentity.replace(in: directory)
    #expect(try CoordinatorIdentity.load(from: directory).privateKey == third.privateKey)
    #expect(third.privateKey != second.privateKey)
  }

  @Test("Loading needs no lock and deletes nothing")
  func loading() throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let created = try CoordinatorIdentity.create(in: directory)
    // Another command that is writing right now.
    let lock = try DirectoryLock(in: StorageDirectory(directory))
    defer { withExtendedLifetime(lock) {} }
    let temporary = directory.appending(path: "identity/tmp-other")
    try Data().write(to: temporary)
    #expect(try CoordinatorIdentity.load(from: directory).certificate == created.certificate)
    #expect(FileManager.default.fileExists(atPath: temporary.path()))
  }

  @Test("A damaged identity is refused, and the error does not contain the key")
  func damaged() throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let other = FileManager.default.temporaryDirectory.appending(path: "identity-\(UUID())")
    defer { try? FileManager.default.removeItem(at: other) }
    let first = try CoordinatorIdentity.create(in: directory)
    let second = try CoordinatorIdentity.create(in: other)
    let file = directory.appending(path: "identity/identity.json")
    let mixed: [String: Any] = [
      "formatVersion": 1, "certificate": first.certificate, "privateKey": second.privateKey,
    ]
    for content in [
      try JSONSerialization.data(withJSONObject: mixed), try Data(contentsOf: file).dropLast(5),
      Data(),
    ] {
      try Data(content).write(to: file)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path())
      let error = #expect(throws: CoordinatorIdentity.Failure.self) {
        try CoordinatorIdentity.load(from: directory)
      }
      guard case .damaged = error else {
        Issue.record("Unexpected error \(String(describing: error))")
        continue
      }
      #expect(!"\(String(describing: error))".contains("PRIVATE KEY"))
    }
  }

  @Test("The owner is warned 60 days before the end, and the key is never printed")
  func expiry() throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let now = Date(timeIntervalSince1970: 1_000_000_000)
    let day: TimeInterval = 24 * 60 * 60
    let identity = try CoordinatorIdentity.create(in: directory, now: now)
    #expect(!identity.expiresSoon(now: now + 759 * day))
    #expect(identity.expiresSoon(now: now + 761 * day))
    var dumped = ""
    dump(identity, to: &dumped)
    #expect(!dumped.contains("KEY"))
    #expect(!"\(identity)".contains("KEY"))
  }
}

@Suite("Guard of a connection")
struct ConnectionGuardTests {
  /// Stands for TLS and the network. It does not close at once, like TLS, which waits for the other
  /// side.
  final class Network: ChannelDuplexHandler {
    typealias InboundIn = HTTPRequestPart
    typealias OutboundIn = HTTPResponsePart

    var reads = 0
    var closes = 0

    func read(context: ChannelHandlerContext) { reads += 1 }

    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
      closes += 1
    }
  }

  /// A client controls when its requests arrive, so it can send the second one while the first
  /// answer closes the connection.
  @Test(
    "After a request to change the protocol, nothing is read, also while the connection closes",
    arguments: [false, true], [HTTPRequest.Method.connect, .get])
  func protocolChange(isClosing: Bool, method: HTTPRequest.Method) throws {
    let network = Network()
    let channel = EmbeddedChannel(
      handlers: [network, ConnectionGuard(stallTime: .seconds(1))])
    if isClosing {
      try channel.writeInbound(
        HTTPRequestPart.head(.init(method: .post, scheme: nil, authority: "a", path: "/")))
      channel.write(HTTPResponsePart.head(.init(status: .unauthorized)), promise: nil)
      channel.write(HTTPResponsePart.end(nil), promise: nil)
      #expect(network.closes == 1)
      try channel.writeInbound(HTTPRequestPart.end(nil))
    }
    // While an ordinary connection closes, reading goes on, to see the end of the other side.
    network.reads = 0
    channel.read()
    #expect(network.reads == 1)

    let headers: HTTPFields = method == .get ? [.upgrade: "x"] : [:]
    try channel.writeInbound(
      HTTPRequestPart.head(
        .init(method: method, scheme: nil, authority: "a", path: "/", headerFields: headers)))
    channel.read()
    #expect(network.reads == 1)
    #expect(network.closes == (isClosing ? 2 : 1))
  }
}

/// A running coordinator and a client that pins its certificate.
final class ServerFixture: Sendable {
  let root = FileManager.default.temporaryDirectory.appending(path: "server-\(UUID())")
  let store: Store
  let credentials: CredentialStore
  let pairing: PairingDesk
  let identity: CoordinatorIdentity
  let token: Secret
  let client: ClientID
  let port: Int
  private let server: Task<Void, any Error>

  init(_ change: (inout CoordinatorServer.Configuration) -> Void = { _ in }) async throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    store = try Store(directory: root.appending(path: "store"), limits: StoreFixture.limits)
    credentials = try CredentialStore(directory: root.appending(path: "access"))
    pairing = PairingDesk(credentials: credentials)
    identity = try CoordinatorIdentity.create(in: root.appending(path: "identity"))
    client = ClientID()
    token = try await credentials.issue(.client(client), name: MachineName("Mac")!).1
    var configuration = CoordinatorServer.Configuration(
      address: PrivateAddress("127.0.0.1")!, port: 0, limits: StoreFixture.limits,
      failures: .init(free: 1000))
    change(&configuration)
    var logger = Logger(label: "test")
    logger.logLevel = .critical
    let coordinator = CoordinatorServer(
      configuration: configuration, identity: identity, store: store, credentials: credentials,
      pairing: pairing, logger: logger)
    let (ports, continuation) = AsyncStream<Int>.makeStream()
    server = Task {
      defer { continuation.finish() }
      try await coordinator.run { continuation.yield($0) }
    }
    var iterator = ports.makeAsyncIterator()
    port = try #require(await iterator.next())
  }

  /// Waits until the server has ended by itself.
  func waitForEnd() async { _ = await server.result }

  func stop() async {
    server.cancel()
    _ = await server.result
    try? FileManager.default.removeItem(at: root)
  }

  func tls() throws -> TLSConfiguration { try .client(pinning: identity.certificate) }

  struct Answer {
    let status: UInt
    let body: Data
    let headers: [String: String]

    var error: APIError.Code? { try? JSONDecoder().decode(APIError.self, from: body).code }
  }

  /// - Parameter authorization: `nil` sends the token of the paired client.
  func send(
    _ method: String, _ path: String, body: HTTPClientRequest.Body? = nil,
    authorization: [String]? = nil, tls: TLSConfiguration? = nil,
    host: String = CoordinatorIdentity.hostName
  ) async throws -> Answer {
    var configuration = HTTPClient.Configuration(tlsConfiguration: try tls ?? self.tls())
    configuration.dnsOverride = [host: "127.0.0.1"]
    configuration.connectionPool.retryConnectionEstablishment = false
    // Not `.singleton`, which uses Network.framework on macOS. `xlc` does not use that, and it seems
    // to wait after a failed handshake instead of reporting it.
    let http = HTTPClient(
      eventLoopGroupProvider: .shared(MultiThreadedEventLoopGroup.singleton),
      configuration: configuration)
    var request = HTTPClientRequest(url: "https://\(host):\(port)/\(path)")
    request.method = .init(rawValue: method)
    for value in authorization ?? ["Bearer \(token.text)"] {
      request.headers.add(name: "Authorization", value: value)
    }
    request.body = body
    do {
      let response = try await http.execute(request, timeout: .seconds(20))
      let data = Data(try await response.body.collect(upTo: 1 << 20).readableBytesView)
      try await http.shutdown()
      return Answer(
        status: response.status.code, body: data,
        headers: Dictionary(
          response.headers.map { ($0.name.lowercased(), $0.value) }, uniquingKeysWith: { $1 }))
    } catch {
      try await http.shutdown()
      throw error
    }
  }

  /// Opens a TLS connection for tests that only write. A ``RawConnection`` must also be read.
  func connectToWrite() async throws -> any Channel {
    let context = try NIOSSLContext(configuration: tls())
    return try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .channelInitializer { channel in
        channel.eventLoop.makeCompletedFuture {
          try channel.pipeline.syncOperations.addHandler(
            NIOSSLClientHandler(context: context, serverHostname: CoordinatorIdentity.hostName))
        }
      }
      .connect(host: "127.0.0.1", port: port).get()
  }

  /// Opens a TLS connection without any HTTP client that would hide what the server does.
  func connect() async throws -> RawConnection {
    try await RawConnection(
      certificate: identity.certificate, port: port,
      authorization: "Authorization: Bearer \(token.text)")
  }

  func upload(_ content: Data) async throws -> UInt {
    try await send("PUT", "v1/files/\(ContentDigest(of: content))", body: .bytes(content)).status
  }
}

extension TLSConfiguration {
  static func client(pinning certificate: String) throws -> TLSConfiguration {
    var tls = TLSConfiguration.makeClientConfiguration()
    tls.trustRoots = .certificates(try NIOSSLCertificate.fromPEMBytes(Array(certificate.utf8)))
    tls.minimumTLSVersion = .tlsv13
    return tls
  }
}

struct RawConnection {
  let channel: NIOAsyncChannel<ByteBuffer, ByteBuffer>
  /// The header with the token of the paired client.
  let authorization: String

  init(channel: NIOAsyncChannel<ByteBuffer, ByteBuffer>, authorization: String) {
    self.channel = channel
    self.authorization = authorization
  }

  init(certificate: String, port: Int, authorization: String) async throws {
    let context = try NIOSSLContext(configuration: .client(pinning: certificate))
    channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
      .connect(host: "127.0.0.1", port: port) { channel in
        channel.eventLoop.makeCompletedFuture {
          try channel.pipeline.syncOperations.addHandler(
            NIOSSLClientHandler(context: context, serverHostname: CoordinatorIdentity.hostName))
          return try NIOAsyncChannel<ByteBuffer, ByteBuffer>(
            wrappingChannelSynchronously: channel)
        }
      }
    self.authorization = authorization
  }

  /// Sends the text, and collects what arrives until the condition is true or the server closes.
  /// Returns `nil` instead of the time if the server did not close.
  func exchange(
    _ parts: [String], until isDone: @escaping @Sendable (String) -> Bool = { _ in false }
  ) async throws -> (received: String, closedAfter: Duration?) {
    let start = ContinuousClock.now
    return try await channel.executeThenClose { inbound, outbound in
      var received = ""
      var iterator = inbound.makeAsyncIterator()
      do {
        for part in parts { try await outbound.write(ByteBuffer(string: part)) }
        while !isDone(received), let next = try await iterator.next() {
          received += String(buffer: next)
        }
      } catch  where error is IOError || error is NIOSSLError || error is ChannelError {
        // The server may also close with a reset, or before TLS is ready.
      }
      return (received, isDone(received) ? nil : .now - start)
    }
  }
}

/// Sends the same bytes again and again.
struct EndlessBody: AsyncSequence, Sendable {
  let pause: Duration

  struct AsyncIterator: AsyncIteratorProtocol {
    let pause: Duration

    mutating func next() async throws -> ByteBuffer? {
      try await Task.sleep(for: pause)
      return ByteBuffer(repeating: 0, count: 10)
    }
  }

  func makeAsyncIterator() -> AsyncIterator { AsyncIterator(pause: pause) }
}

@Suite("Service for clients", .timeLimit(.minutes(1)))
struct CoordinatorServerTests {
  /// Not in `deinit`, because stopping the server is asynchronous.
  func withServer(
    _ change: (inout CoordinatorServer.Configuration) -> Void = { _ in },
    _ test: (ServerFixture) async throws -> Void
  ) async throws {
    let fixture = try await ServerFixture(change)
    do { try await test(fixture) } catch {
      await fixture.stop()
      throw error
    }
    await fixture.stop()
  }

  @Test("A paired client uploads an artifact, submits a job, reads it, and cancels it")
  func wholeWay() async throws {
    try await withServer { server async throws in
      let (manifest, id) = try StoreFixture.manifest()
      let incomplete = try await server.send(
        "PUT", "v1/artifacts/\(id)", body: .bytes(manifest))
      #expect(incomplete.status == 409)
      let missing = try JSONDecoder().decode(APIError.self, from: incomplete.body).missingFiles
      #expect(Set(missing ?? []) == Set(StoreFixture.contents.map { ContentDigest(of: $0) }))

      for content in StoreFixture.contents { #expect(try await server.upload(content) == 201) }
      #expect(try await server.upload(StoreFixture.contents[0]) == 200)
      #expect(
        try await server.send("PUT", "v1/artifacts/\(id)", body: .bytes(manifest)).status == 204)

      let request = JobRequest(work: .iOSDeviceTests(artifact: id, deviceRequirements: [:]))
      let submitted = try await server.send(
        "POST", "v1/jobs", body: .bytes(JSONEncoder().encode(request)))
      #expect(submitted.status == 201)
      let status = try APICoding.decode(JobStatus.self, from: submitted.body)
      #expect(status.job.request == request)
      let path = "v1/jobs/\(status.job.id)"
      #expect(
        try APICoding.decode(JobStatus.self, from: await server.send("GET", path).body) == status)
      #expect(
        try APICoding.decode([JobSummary].self, from: await server.send("GET", "v1/jobs").body)
          == [JobSummary(status)])
      for decision in [Job.CancellationDecision.cancelled, .tooLate] {
        let answer = try await server.send("POST", path + "/cancellation")
        #expect(try APICoding.decode(JobCancellation.self, from: answer.body).decision == decision)
      }
    }
  }

  @Test("A client reads the results of its own jobs")
  func results() async throws {
    try await withServer { server async throws in
      let artifact = try await RunnerFixture.upload(to: server.store, server.client)
      let request = JobRequest(work: .iOSDeviceTests(artifact: artifact, deviceRequirements: [:]))
      let job = try await server.store.submit(request, from: server.client).id
      for name in ["report", "log"] {
        #expect(try await server.send("GET", "v1/jobs/\(job)/\(name)").error == .noResults)
      }
      let runner = RunnerID()
      _ = try await server.store.update(job) {
        try $0.assign(to: runner, placement: .device(DeviceID()))
      }
      let attempt = AttemptReference(job: job, number: 1)
      try await server.store.saveReport(RunnerTests.report, of: attempt, from: runner)
      let log = Data(repeating: 7, count: 700_000)
      try await server.store.saveLog(
        size: Int64(log.count), of: attempt, from: runner,
        body: AsyncStream {
          $0.yield(log)
          $0.finish()
        })
      let report = try await server.send("GET", "v1/jobs/\(job)/report")
      #expect(report.headers["content-type"] == "application/json")
      #expect(try APICoding.decode(TestReport.self, from: report.body) == RunnerTests.report)
      #expect(try await server.send("GET", "v1/jobs/\(job)/log").body == log)
      let (_, other) = try await server.credentials.issue(
        .client(ClientID()), name: MachineName("Other")!)
      for name in ["report", "log"] {
        let answer = try await server.send(
          "GET", "v1/jobs/\(job)/\(name)", authorization: ["Bearer \(other.text)"])
        #expect(answer.error == .unknownJob)
      }
    }
  }

  @Test("Without a valid token, every request gets the same answer")
  func unauthorized() async throws {
    try await withServer { server async throws in
      let (revoked, token) = try await server.credentials.issue(
        .client(ClientID()), name: MachineName("Old")!)
      try await server.credentials.revoke(revoked.id)
      let valid = server.token.text
      let headers: [[String]] = [
        [], [""], ["Bearer"], ["Bearer "], ["Bearer \(Secret().text)"], ["Bearer \(token.text)"],
        [valid], ["Basic \(valid)"], ["bearer \(valid)"], ["Bearer  \(valid)"],
        ["Bearer \(valid)x"], ["Bearer \(valid.uppercased())"],
        ["Bearer \(valid)", "Bearer \(valid)"],
      ]
      var answers: Set<Data> = []
      for path in ["v1/jobs", "v1/nothing", "", "v1/jobs/\(JobID())"] {
        for header in headers {
          let answer = try await server.send("GET", path, authorization: header)
          #expect(answer.status == 401, "\(header.map { $0.prefix(8) }) \(path)")
          #expect(answer.headers["www-authenticate"] == "Bearer")
          answers.insert(answer.body)
        }
      }
      #expect(answers.count == 1)
    }
  }

  @Test("The token of a runner cannot do the work of a client")
  func wrongRole() async throws {
    try await withServer { server async throws in
      let runner = try await server.credentials.issue(
        .runner(RunnerID()), name: MachineName("PC")!
      ).1
      for (method, path) in [
        ("GET", "v1/jobs"), ("POST", "v1/jobs"), ("PUT", "v1/files/\(ContentDigest(of: Data()))"),
      ] {
        let answer = try await server.send(
          method, path, authorization: ["Bearer \(runner.text)"])
        #expect(answer.status == 403)
        #expect(answer.error == .forbidden)
      }
    }
  }

  @Test("One client learns nothing about the jobs and files of another")
  func otherClient() async throws {
    try await withServer { server async throws in
      for content in StoreFixture.contents { _ = try await server.upload(content) }
      let (manifest, id) = try StoreFixture.manifest()
      _ = try await server.send("PUT", "v1/artifacts/\(id)", body: .bytes(manifest))
      let request = try JSONEncoder().encode(
        JobRequest(work: .iOSDeviceTests(artifact: id, deviceRequirements: [:])))
      let job = try await server.store.submit(
        JSONDecoder().decode(JobRequest.self, from: request), from: server.client)
      let other = try await server.credentials.issue(
        .client(ClientID()), name: MachineName("Other")!
      ).1
      let header = ["Bearer \(other.text)"]
      for job in ["\(job.job.id)", "\(JobID())"] {
        #expect(
          try await server.send("GET", "v1/jobs/\(job)", authorization: header).error
            == .unknownJob)
        #expect(
          try await server.send("POST", "v1/jobs/\(job)/cancellation", authorization: header).error
            == .unknownJob)
      }
      #expect(
        try await server.send("GET", "v1/jobs", authorization: header).body == Data("[]".utf8))
      #expect(
        try await server.send(
          "POST", "v1/jobs", body: .bytes(request), authorization: header
        ).error == .unknownArtifact)
      #expect(
        try await server.send(
          "PUT", "v1/artifacts/\(id)", body: .bytes(manifest), authorization: header
        ).error == .missingFiles)
    }
  }

  @Test("Malformed and oversized requests are refused")
  func malformed() async throws {
    try await withServer { server async throws in
      let digest = ContentDigest(of: Data("content".utf8))
      let content = Data("content".utf8)
      let file = "v1/files/\(digest)"
      let artifact = "v1/artifacts/\(digest)"
      let withoutLength = HTTPClientRequest.Body.stream(
        [ByteBuffer(data: content)].async, length: .unknown)
      let tooLarge = HTTPClientRequest.Body.bytes(Data(count: 100_001))
      let requests: [(String, String, HTTPClientRequest.Body?, APIError.Code)] = [
        ("PUT", file, .bytes(Data("other".utf8)), .digestMismatch),
        ("PUT", file, .bytes(Data(count: 1001)), .limitReached),
        ("PUT", file, withoutLength, .malformedRequest),
        ("PUT", "v1/files/nothing", .bytes(content), .malformedRequest),
        ("PUT", "v1/files/..%2F..%2Fx", .bytes(content), .malformedRequest),
        ("PUT", artifact, .bytes(content), .manifestRejected),
        ("PUT", artifact, tooLarge, .limitReached),
        ("POST", "v1/jobs", .bytes(content), .malformedRequest),
        ("POST", "v1/jobs", .bytes(Data(count: 2001)), .limitReached),
        ("GET", "v1/jobs/nothing", nil, .unknownJob),
        ("GET", "v1/nothing", nil, .notFound),
        ("DELETE", "v1/jobs", nil, .notFound),
      ]
      for (method, path, body, code) in requests {
        #expect(try await server.send(method, path, body: body).error == code, "\(method) \(path)")
      }
      #expect(await server.store.usedBytes(by: server.client) == 0)
      #expect(try await server.upload(content) == 201)

      // A client must be able to tell what it can repeat.
      for (path, body, limit) in [
        (file, HTTPClientRequest.Body.bytes(Data(count: 1001)), APIError.Limit.fileSize),
        (artifact, tooLarge, .bodySize),
      ] {
        let answer = try await server.send("PUT", path, body: body)
        #expect(answer.status == 413)
        #expect(try APICoding.decode(APIError.self, from: answer.body).limit == limit)
      }
      for index in 0..<7 { #expect(try await server.upload(Data("\(index)".utf8)) == 201) }
      let full = try await server.send(
        "PUT", "v1/files/\(ContentDigest(of: Data()))", body: .bytes(Data()))
      #expect(full.status == 507)
      #expect(try APICoding.decode(APIError.self, from: full.body).limit == .files)
    }
  }

  @Test("An upload that is too slow is ended and leaves nothing behind")
  func slowUpload() async throws {
    try await withServer {
      $0.uploadTime = UploadTime(base: .milliseconds(300), bytesPerSecond: 1_000_000)
    } _: { server async throws in
      let start = ContinuousClock.now
      for path in ["files", "artifacts"] {
        let answer = try await server.send(
          "PUT", "v1/\(path)/\(ContentDigest(of: Data()))",
          body: .stream(EndlessBody(pause: .milliseconds(100)), length: .known(Int64(1000))))
        #expect(answer.status == 408)
        #expect(answer.error == .tooSlow)
      }
      #expect(ContinuousClock.now - start < .seconds(10))
      #expect(await server.store.usedBytes(by: server.client) == 0)
    }
  }

  @Test(
    "The server closes a connection when it has answered, although the request goes on",
    arguments: [false, true])
  func endlessBody(isAuthorized: Bool) async throws {
    try await withServer { server async throws in
      let connection = try await server.connect()
      let token = isAuthorized ? connection.authorization + "\r\n" : ""
      let start = ContinuousClock.now
      try? await connection.channel.executeThenClose { inbound, outbound in
        try await outbound.write(
          ByteBuffer(
            string: "GET /v1/jobs HTTP/1.1\r\nHost: a\r\n\(token)"
              + "Transfer-Encoding: chunked\r\n\r\n"))
        // The end of a TLS connection may wait up to 5 seconds for the other side.
        while ContinuousClock.now - start < .seconds(15) {
          try await outbound.write(ByteBuffer(string: "1\r\nx\r\n"))
          try await Task.sleep(for: .milliseconds(5))
        }
      }
      #expect(ContinuousClock.now - start < .seconds(10))
    }
  }

  @Test("One connection serves several requests, also when one of them fails")
  func keepAlive() async throws {
    try await withServer { server async throws in
      let connection = try await server.connect()
      func request(_ path: String, _ header: String) -> String {
        "GET \(path) HTTP/1.1\r\nHost: a\r\n\(header)\r\n\r\n"
      }
      let token = connection.authorization
      let answers = try await connection.exchange([
        request("/v1/jobs", token) + request("/v1/nothing", token) + request("/v1/jobs", "X: y")
          + request("/v1/jobs", token)
      ]) { $0.components(separatedBy: "HTTP/1.1 ").count == 5 && $0.hasSuffix("[]") }
      let statuses = answers.received.components(separatedBy: "HTTP/1.1 ").dropFirst().map {
        $0.prefix(3)
      }
      #expect(statuses == ["200", "404", "401", "200"])
      #expect(answers.closedAfter == nil)
      #expect(!answers.received.lowercased().contains("connection: close"))
    }
  }

  @Test(
    "A connection on which nothing arrives is closed",
    arguments: ["", "GET /v1/jobs HTTP/1.1\r\nHost:"])
  func idle(start: String) async throws {
    try await withServer {
      $0.idleTime = .milliseconds(200)
    } _: { server async throws in
      let answer = try await server.connect().exchange([start])
      #expect(answer.received.isEmpty)
      #expect(answer.closedAfter.map { $0 < .seconds(10) } == true)
    }
  }

  @Test(
    "A request to change the protocol does not let the server collect data without a limit",
    arguments: ["CONNECT a:1 HTTP/1.1", "GET / HTTP/1.1\r\nConnection: upgrade\r\nUpgrade: x"])
  func protocolChange(start: String) async throws {
    try await withServer { server async throws in
      let channel = try await server.connectToWrite()
      let part = ByteBuffer(repeating: 0, count: 1 << 20)
      let begin = ContinuousClock.now
      var sent = 0
      do {
        try await channel.writeAndFlush(ByteBuffer(string: "\(start)\r\nHost: a\r\n\r\n"))
        // Waits until the system has taken the data, and fails when the server has closed.
        while sent < 100 {
          try await channel.writeAndFlush(part)
          sent += 1
        }
      } catch {}
      try? await channel.close()
      #expect(sent < 50)
      #expect(ContinuousClock.now - begin < .seconds(10))
      #expect(try await server.send("GET", "v1/jobs").status == 200)
    }
  }

  @Test("A connection is closed if the client does not read the answers")
  func unreadAnswers() async throws {
    try await withServer {
      $0.idleTime = .milliseconds(200)
    } _: { server async throws in
      let connection = try await server.connect()
      let requests = ByteBuffer(
        string: String(repeating: "GET / HTTP/1.1\r\nHost: a\r\n\r\n", count: 1000))
      let begin = ContinuousClock.now
      try? await connection.channel.executeThenClose { inbound, outbound in
        while ContinuousClock.now - begin < .seconds(20) { try await outbound.write(requests) }
      }
      #expect(ContinuousClock.now - begin < .seconds(15))
    }
  }

  @Test("Unfinished manifests of one client are limited before they arrive")
  func unfinishedManifests() async throws {
    try await withServer { server async throws in
      let connections = try await (0..<6).asyncMap { _ in try await server.connect() }
      let statuses = try await withThrowingTaskGroup(of: Substring.self) { group in
        for connection in connections {
          group.addTask {
            let answer = try await connection.exchange([
              "PUT /v1/artifacts/\(ContentDigest(of: Data())) HTTP/1.1\r\nHost: a\r\n"
                + "\(connection.authorization)\r\nContent-Length: 1000\r\n\r\nx"
            ]) { $0.contains("\r\n\r\n") }
            return answer.received.dropFirst("HTTP/1.1 ".count).prefix(3)
          }
        }
        var statuses: [Substring] = []
        for _ in 0..<4 { if let status = try await group.next() { statuses.append(status) } }
        group.cancelAll()
        return statuses
      }
      #expect(statuses == ["429", "429", "429", "429"])
    }
  }

  @Test("A client cannot end the process with an extreme size")
  func extremeSize() async throws {
    try await withServer {
      $0.uploadTime = UploadTime(base: .seconds(1), bytesPerSecond: 1)
    } _: { server async throws in
      let connection = try await server.connect()
      let answer = try await connection.exchange([
        "PUT /v1/files/\(ContentDigest(of: Data())) HTTP/1.1\r\nHost: a\r\n"
          + "\(connection.authorization)\r\nContent-Length: \(Int64.max)\r\n\r\n"
      ]) { $0.contains("\r\n\r\n") }
      #expect(answer.received.hasPrefix("HTTP/1.1 413"))
    }
  }

  @Test("Headers that are too large are refused")
  func largeHeader() async throws {
    try await withServer { server async throws in
      let connection = try await server.connect()
      let value = String(repeating: "x", count: 20_000)
      let answer = try? await connection.exchange([
        "GET /v1/jobs HTTP/1.1\r\nHost: a\r\n\(connection.authorization)\r\nX: \(value)\r\n\r\n"
      ])
      #expect(answer?.received.contains("200") != true)
      #expect(try await server.send("GET", "v1/jobs").status == 200)
    }
  }

  @Test("More connections than allowed wait until another one ends")
  func connectionLimit() async throws {
    try await withServer {
      $0.connections.total = 1
    } _: { server async throws in
      let first = try await server.connect()
      let request = "GET /v1/jobs HTTP/1.1\r\nHost: a\r\n\(first.authorization)\r\n\r\n"
      let start = ContinuousClock.now
      let second = try await first.channel.executeThenClose { inbound, outbound in
        try await outbound.write(ByteBuffer(string: request))
        var iterator = inbound.makeAsyncIterator()
        _ = try await iterator.next()
        let second = Task {
          (try await server.send("GET", "v1/jobs").status, ContinuousClock.now - start)
        }
        try await Task.sleep(for: .milliseconds(500))
        return second
      }
      let (status, duration) = try await second.value
      #expect(status == 200)
      #expect(duration > .milliseconds(500))
    }
  }

  @Test("An upload that breaks off leaves nothing behind")
  func brokenUpload() async throws {
    try await withServer { server async throws in
      let upload = Task {
        try await server.send(
          "PUT", "v1/files/\(ContentDigest(of: Data()))",
          body: .stream(EndlessBody(pause: .milliseconds(20)), length: .known(Int64(1000))))
      }
      while await server.store.usedBytes(by: server.client) == 0 {
        try await Task.sleep(for: .milliseconds(5))
      }
      upload.cancel()
      _ = await upload.result
      while await server.store.usedBytes(by: server.client) != 0 {
        try await Task.sleep(for: .milliseconds(5))
      }
    }
  }

  @Test("A client connects only to the pinned certificate, by its name, and with TLS 1.3")
  func tls() async throws {
    try await withServer { server async throws in
      let other = server.root.appending(path: "other")
      let impostor = try CoordinatorIdentity.create(in: other)
      var wrongPin = try server.tls()
      wrongPin.trustRoots = .certificates(
        try NIOSSLCertificate.fromPEMBytes(Array(impostor.certificate.utf8)))
      var old = try server.tls()
      old.minimumTLSVersion = .tlsv12
      old.maximumTLSVersion = .tlsv12
      for tls in [wrongPin, old, .makeClientConfiguration()] {
        // Any other error, such as a time limit, would not show that the certificate was refused.
        await #expect(throws: NIOSSLError.self) {
          try await server.send("GET", "v1/jobs", tls: tls)
        }
      }
      await #expect(throws: NIOSSLExtraError.failedToValidateHostname) {
        try await server.send("GET", "v1/jobs", host: "other.internal")
      }
      #expect(try await server.send("GET", "v1/jobs").status == 200)
    }
  }

  @Test("An unexpected error does not reveal anything about the host")
  func internalError() async throws {
    try await withServer { server async throws in
      try FileManager.default.removeItem(at: server.root.appending(path: "store"))
      let content = Data("content".utf8)
      let answer = try await server.send(
        "PUT", "v1/files/\(ContentDigest(of: content))", body: .bytes(content))
      #expect(answer.status == 500)
      #expect(answer.body == Data(#"{"code":"internalError"}"#.utf8))
    }
  }
}

/// The network side of a client that pairs.
struct PairingClient {
  let connection: RawConnection

  static func request(_ body: String) -> String {
    "POST /v1/pairing HTTP/1.1\r\nHost: a\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
  }

  static func answers(in text: String) -> [PairingAnswer] {
    text.split(whereSeparator: \.isNewline).compactMap {
      try? APICoding.decode(PairingAnswer.self, from: Data($0.utf8))
    }
  }

  /// Presents the secret, passes on the code, and returns the last answer.
  func pair(
    _ secret: Secret, onCode: @escaping @Sendable (String) async throws -> Void
  ) async throws -> PairingAnswer? {
    let nonce = PairingNonce()
    let body = try APICoding.encode(
      PairingRequest(secret: secret, nonce: nonce, name: MachineName("New Mac")!))
    return try await connection.channel.executeThenClose { inbound, outbound in
      try await outbound.write(
        ByteBuffer(string: Self.request(String(decoding: body, as: UTF8.self))))
      var received = ""
      var hasCode = false
      for try await part in inbound {
        received += String(buffer: part)
        let answers = Self.answers(in: received)
        if !hasCode, case .nonce(let other) = answers.first {
          hasCode = true
          try await onCode(
            PairingCode(secret: secret, clientNonce: nonce, coordinatorNonce: other).description)
        }
        if answers.count == 2 { return answers[1] }
      }
      return nil
    }
  }
}

@Suite("Strangers, pairing, and revocation over the network", .timeLimit(.minutes(1)))
struct NetworkAccessTests {
  func withServer(
    _ change: (inout CoordinatorServer.Configuration) -> Void = { _ in },
    _ test: (ServerFixture) async throws -> Void
  ) async throws {
    try await CoordinatorServerTests().withServer(change, test)
  }

  @Test("A new client pairs and can use its token")
  func pairing() async throws {
    try await withServer { server async throws in
      let offer = try await server.pairing.open()
      let client = PairingClient(connection: try await server.connect())
      let answer = try await client.pair(offer.secret) { code in
        let request = try await server.pairing.request(for: offer)
        #expect(request == .init(name: MachineName("New Mac")!, address: "127.0.0.1"))
        _ = try await server.pairing.accept(offer, code: code)
      }
      guard case .token(let token) = answer else {
        Issue.record("Unexpected answer \(String(describing: answer))")
        return
      }
      let jobs = try await server.send(
        "GET", "v1/jobs", authorization: ["Bearer \(token.text)"])
      #expect(jobs.status == 200)
    }
  }

  @Test("A client hears that the owner declined")
  func declined() async throws {
    try await withServer { server async throws in
      let offer = try await server.pairing.open()
      let client = PairingClient(connection: try await server.connect())
      let answer = try await client.pair(offer.secret) { _ in
        _ = try await server.pairing.request(for: offer)
        try await server.pairing.decline(offer)
      }
      guard case .failed(.pairingDeclined) = answer else {
        Issue.record("Unexpected answer \(String(describing: answer))")
        return
      }
      #expect(await server.credentials.credentials().count == 1)
    }
  }

  @Test("If a client disconnects, its pairing ends and no token exists")
  func disconnected() async throws {
    try await withServer { server async throws in
      let offer = try await server.pairing.open()
      let client = PairingClient(connection: try await server.connect())
      struct Leave: Error {}
      await #expect(throws: Leave.self) {
        try await client.pair(offer.secret) { _ in
          _ = try await server.pairing.request(for: offer)
          throw Leave()
        }
      }
      // The server notices it without any request.
      while (try? await server.pairing.request(for: offer)) != nil {
        try await Task.sleep(for: .milliseconds(5))
      }
      await #expect(throws: PairingError.clientLeft) {
        try await server.pairing.accept(offer, code: "")
      }
      #expect(await server.credentials.credentials().count == 1)
      // The next pairing is possible at once.
      _ = try await server.pairing.open()
    }
  }

  @Test("Without the right secret, pairing looks like every other path")
  func strangerPairs() async throws {
    try await withServer { server async throws in
      func body(_ secret: Secret) throws -> Data {
        try APICoding.encode(
          PairingRequest(secret: secret, nonce: PairingNonce(), name: MachineName("Mac")!))
      }
      let other = try await server.send("GET", "v1/nothing", authorization: [])
      let offer = try await server.pairing.open()
      for isOpen in [true, false] {
        if !isOpen { await server.pairing.close(offer) }
        for content in [
          try body(Secret()), Data(), Data("{}".utf8), Data(count: 5000),
          try body(offer.secret).dropLast(),
          try body(offer.secret) + Data(repeating: 0x20, count: 5000),
        ] {
          let answer = try await server.send(
            "POST", "v1/pairing", body: .bytes(content), authorization: [])
          #expect(answer.status == 401)
          #expect(answer.body == other.body)
          #expect(answer.headers.keys.sorted() == other.headers.keys.sorted())
        }
        #expect(try await server.send("GET", "v1/pairing", authorization: []).body == other.body)
      }
    }
  }

  @Test("If the secret arrives twice, both machines hear that it was used")
  func usedTwice() async throws {
    try await withServer { server async throws in
      let offer = try await server.pairing.open()
      let client = PairingClient(connection: try await server.connect())
      let answer = try await client.pair(offer.secret) { _ in
        _ = try await server.pairing.request(for: offer)
        let body = try APICoding.encode(
          PairingRequest(
            secret: offer.secret, nonce: PairingNonce(), name: MachineName("Mac")!))
        let second = try await server.send(
          "POST", "v1/pairing", body: .bytes(body), authorization: [])
        #expect(second.status == 409)
        #expect(second.error == .pairingAlreadyUsed)
      }
      guard case .failed(.pairingAlreadyUsed) = answer else {
        Issue.record("Unexpected answer \(String(describing: answer))")
        return
      }
      #expect(await server.credentials.credentials().count == 1)
    }
  }

  @Test("Repeating a used secret is slowed down like every other failure")
  func repeatedSecret() async throws {
    try await withServer {
      $0.failures = .init(free: 3, period: .seconds(600), delay: .zero)
    } _: { server async throws in
      let offer = try await server.pairing.open()
      let body = try APICoding.encode(
        PairingRequest(secret: offer.secret, nonce: PairingNonce(), name: MachineName("Mac")!))
      let request = PairingClient.request(String(decoding: body, as: UTF8.self))
      // The first one waits for the owner, until the second one ends the pairing.
      let first = try await server.connectToWrite()
      try await first.writeAndFlush(ByteBuffer(string: request))
      _ = try await server.pairing.request(for: offer)
      let answers = try await server.connect().exchange([
        String(repeating: request, count: 10)
      ])
      #expect(answers.received.components(separatedBy: "HTTP/1.1 409").count - 1 == 4)
      #expect(answers.closedAfter != nil)
      try? await first.close()
    }
  }

  @Test("A revocation closes the connections of the token, also during an upload")
  func revocation() async throws {
    try await withServer { server async throws in
      let connection = try await server.connect()
      let id = try #require(await server.credentials.credentials().first?.id)
      let other = try await server.credentials.issue(
        .client(ClientID()), name: MachineName("Other")!
      ).1
      let kept = RawConnection(
        channel: try await server.connect().channel,
        authorization: "Authorization: Bearer \(other.text)")
      let get = "GET /v1/jobs HTTP/1.1\r\nHost: a\r\n"
      try await kept.channel.executeThenClose { inbound, outbound in
        var iterator = inbound.makeAsyncIterator()
        try await outbound.write(ByteBuffer(string: "\(get)\(kept.authorization)\r\n\r\n"))
        _ = try await iterator.next()

        async let upload = connection.exchange([
          "PUT /v1/files/\(ContentDigest(of: Data())) HTTP/1.1\r\nHost: a\r\n"
            + "\(connection.authorization)\r\nContent-Length: 1000\r\n\r\nx"
        ])
        while await server.store.usedBytes(by: server.client) == 0 {
          try await Task.sleep(for: .milliseconds(5))
        }
        try await server.credentials.revoke(id)
        #expect(try await upload.closedAfter.map { $0 < .seconds(10) } == true)
        while await server.store.usedBytes(by: server.client) != 0 {
          try await Task.sleep(for: .milliseconds(5))
        }

        // The connection of another token still works.
        try await outbound.write(ByteBuffer(string: "\(get)\(kept.authorization)\r\n\r\n"))
        let answer = try await iterator.next().map { String(buffer: $0) }
        #expect(answer?.hasPrefix("HTTP/1.1 200") == true)
      }
    }
  }

  @Test("A client that ignores the end of its connection cannot complete an upload")
  func ignoredRevocation() async throws {
    try await withServer { server async throws in
      let id = try #require(await server.credentials.credentials().first?.id)
      let content = Data("content".utf8)
      let channel = try await server.connectToWrite()
      try await channel.writeAndFlush(
        ByteBuffer(
          string: "PUT /v1/files/\(ContentDigest(of: content)) HTTP/1.1\r\nHost: a\r\n"
            + "Authorization: Bearer \(server.token.text)\r\nContent-Length: 7\r\n\r\ncont"))
      while await server.store.usedBytes(by: server.client) == 0 {
        try await Task.sleep(for: .milliseconds(5))
      }
      // From now on, it does not notice what the server does.
      try await channel.setOption(.autoRead, value: false).get()
      try await server.credentials.revoke(id)
      try await Task.sleep(for: .milliseconds(100))
      try? await channel.writeAndFlush(ByteBuffer(string: "ent"))
      while await server.store.usedBytes(by: server.client) != 0 {
        try await Task.sleep(for: .milliseconds(5))
      }
      try? await channel.close()
    }
  }

  @Test("A client that ends without the end of TLS is noticed at once")
  func abruptEnd() async throws {
    try await withServer { server async throws in
      let offer = try await server.pairing.open()
      let connection = try await server.connect()
      let channel = connection.channel.channel
      _ = try? await PairingClient(connection: connection).pair(offer.secret) { _ in
        _ = try await server.pairing.request(for: offer)
        try await channel.eventLoop.flatSubmit {
          channel.pipeline.context(handlerType: NIOSSLClientHandler.self)
            .flatMap { $0.close(mode: .output) }
        }.get()
        let start = ContinuousClock.now
        while (try? await server.pairing.request(for: offer)) != nil {
          try await Task.sleep(for: .milliseconds(5))
        }
        // TLS would wait 5 seconds.
        #expect(ContinuousClock.now - start < .seconds(3))
      }
      await #expect(throws: PairingError.clientLeft) {
        try await server.pairing.accept(offer, code: "")
      }
    }
  }

  @Test("A client may leave as soon as it has read its token")
  func leavingWithToken() async throws {
    try await withServer { server async throws in
      for _ in 0..<40 {
        let offer = try await server.pairing.open()
        let client = PairingClient(connection: try await server.connect())
        let answer = try await client.pair(offer.secret) { code in
          _ = try await server.pairing.request(for: offer)
          _ = try await server.pairing.accept(offer, code: code)
        }
        guard case .token(let token) = answer else {
          Issue.record("Unexpected answer \(String(describing: answer))")
          return
        }
        #expect(await server.credentials.authenticate(token) != nil)
      }
    }
  }

  @Test("The token of a new client is revoked if the client does not use it soon")
  func unusedToken() async throws {
    try await withServer {
      $0.timeToUseToken = .seconds(3)
    } _: { server async throws in
      var tokens: [Secret] = []
      for isUsed in [true, false] {
        let offer = try await server.pairing.open()
        let client = PairingClient(connection: try await server.connect())
        let answer = try await client.pair(offer.secret) { code in
          _ = try await server.pairing.request(for: offer)
          let credential = try await server.pairing.accept(offer, code: code)
          #expect(await server.credentials.credentials().contains(credential))
        }
        guard case .token(let token) = answer else { continue }
        tokens.append(token)
        if isUsed {
          let header = ["Bearer \(token.text)"]
          #expect(try await server.send("GET", "v1/jobs", authorization: header).status == 200)
        }
      }
      try #require(tokens.count == 2)
      // The first client of the fixture was not paired over the network.
      while await server.credentials.credentials().count > 2 {
        try await Task.sleep(for: .milliseconds(20))
      }
      // The time of the first one was over before.
      #expect(await server.credentials.authenticate(tokens[0]) != nil)
      #expect(await server.credentials.authenticate(tokens[1]) == nil)
      #expect(await server.credentials.authenticate(server.token) != nil)
    }
  }

  @Test("An open pairing does not keep the coordinator from ending")
  func gracefulEnd() async throws {
    try await testGracefulShutdown { trigger in
      let server = try await ServerFixture()
      let offer = try await server.pairing.open()
      let client = PairingClient(connection: try await server.connect())
      let answer = try await client.pair(offer.secret) { _ in
        _ = try await server.pairing.request(for: offer)
        trigger.triggerGracefulShutdown()
      }
      guard case .failed(.unavailable) = answer else {
        Issue.record("Unexpected answer \(String(describing: answer))")
        return
      }
      await server.waitForEnd()
      await server.stop()
    }
  }

  @Test("A client cannot keep the coordinator busy with many combining marks")
  func marks() async throws {
    try await withServer { server async throws in
      let (manifest, id) = try StoreFixture.manifest()
      let work = JobRequest.Work.iOSDeviceTests(artifact: id, deviceRequirements: [:])
      let job = try APICoding.encode(JobRequest(work: work))
      // Valid except for one more key, which a decoder would ignore after a long time.
      func send(marks: Int) async throws -> [APIError.Code?] {
        var answers: [APIError.Code?] = []
        for (path, json) in [("v1/artifacts/", manifest), ("v1/jobs", job)] {
          let key = #","a"# + String(repeating: "\u{301}", count: marks) + #"":0}"#
          let data = json.dropLast() + Data(key.utf8)
          let isJob = path.hasSuffix("jobs")
          let answer = try await server.send(
            isJob ? "POST" : "PUT", isJob ? path : path + "\(ContentDigest(of: data))",
            body: .bytes(data))
          answers.append(answer.error)
        }
        return answers
      }
      #expect(try await send(marks: 30) == [.missingFiles, .unknownArtifact])
      #expect(try await send(marks: 31) == [.manifestRejected, .malformedRequest])
    }
  }

  @Test("Strangers cannot take all connections, and paired clients do not count as strangers")
  func strangers() async throws {
    try await withServer {
      $0.connections.strangersPerAddress = 2
    } _: { server async throws in
      let get = "GET /v1/jobs HTTP/1.1\r\nHost: a\r\n"
      var channels: [any Channel] = []
      // Each one is a stranger only until its token arrives.
      for _ in 0..<4 {
        let channel = try await server.connectToWrite()
        try await channel.writeAndFlush(
          ByteBuffer(string: "\(get)Authorization: Bearer \(server.token.text)\r\n\r\n"))
        channels.append(channel)
        try await Task.sleep(for: .milliseconds(100))
      }
      for channel in channels { #expect(channel.isActive) }

      // Only two of these can stay. Which ones is a matter of chance.
      var strangers: [any Channel] = []
      for _ in 0..<5 { strangers.append(try await server.connectToWrite()) }
      while strangers.count(where: { $0.isActive }) > 2 {
        try await Task.sleep(for: .milliseconds(5))
      }
      try await Task.sleep(for: .milliseconds(200))
      #expect(strangers.count(where: { $0.isActive }) == 2)
      for channel in channels { #expect(channel.isActive) }

      // A place is free as soon as one of them ends.
      for channel in strangers { try? await channel.close() }
      while (try? await server.send("GET", "v1/jobs").status) != 200 {
        try await Task.sleep(for: .milliseconds(20))
      }
      for channel in channels { try? await channel.close() }
    }
  }

  /// There is no upper limit for the other answers, because a busy machine can take any time.
  @Test("Repeated failures are answered slowly and end the connection")
  func failures() async throws {
    try await withServer {
      $0.failures = .init(free: 2, period: .seconds(600), delay: .seconds(1))
    } _: { server async throws in
      for _ in 0..<2 {
        #expect(try await server.send("GET", "v1/jobs", authorization: []).status == 401)
      }
      let start = ContinuousClock.now
      #expect(try await server.send("GET", "v1/jobs", authorization: []).status == 401)
      #expect(ContinuousClock.now - start >= .seconds(1))
      #expect(try await server.send("GET", "v1/jobs").status == 200)

      // One connection cannot go on forever.
      let get = "GET /v1/jobs HTTP/1.1\r\nHost: a\r\n\r\n"
      let answer = try await server.connect().exchange([get + get + get])
      #expect(answer.received.components(separatedBy: "HTTP/1.1 401").count == 2)
      #expect(answer.closedAfter.map { $0 < .seconds(20) } == true)
    }
  }
}

@Suite("Limits of connections and failures")
struct LimitTests {
  func channel(_ address: String) throws -> EmbeddedChannel {
    let channel = EmbeddedChannel()
    channel.remoteAddress = try SocketAddress(ipAddress: address, port: 1)
    return channel
  }

  @Test("Every limit applies by itself, and a place is free again when a connection ends")
  func connections() throws {
    let limits = ConnectionLimits(
      .init(total: 100, perAddress: 3, strangers: 4, strangersPerAddress: 2))
    let first = try (0..<3).map { _ in try channel("10.0.0.1") }
    #expect(limits.admit(first[0]))
    #expect(limits.admit(first[1]))
    #expect(!limits.admit(first[2]))
    // A paired client is not a stranger, but it counts for its address.
    limits.trust(first[0], credential: CredentialID())
    #expect(limits.admit(first[2]))
    limits.trust(first[1], credential: CredentialID())
    #expect(!limits.admit(try channel("10.0.0.1")))

    let strangers = try ["fd00::1", "fd00::2", "10.0.0.2", "10.0.0.3"].map(channel)
    for stranger in strangers { #expect(limits.admit(stranger)) }
    #expect(!limits.admit(try channel("10.0.0.4")))
    try strangers[0].close().wait()
    strangers[0].embeddedEventLoop.run()
    #expect(limits.admit(try channel("10.0.0.4")))
  }

  /// The next connection of the machine begins without a token, like one of a stranger.
  @Test(
    "Strangers cannot keep out a machine that has shown a valid token, until it is revoked",
    arguments: ["10.0.0.1", "fd00::1"], [false, true])
  func knownAddress(address: String, leavesFirst: Bool) throws {
    let limits = ConnectionLimits(
      .init(total: 100, perAddress: 4, strangers: 4, strangersPerAddress: 2))
    let client = try channel(address)
    let token = CredentialID()
    #expect(limits.admit(client))
    limits.trust(client, credential: token)
    let strangers = try (2..<8).map { try channel("fd00::\($0)") }
    #expect(strangers.count(where: limits.admit) == 4)
    if leavesFirst {
      try client.close().wait()
      client.embeddedEventLoop.run()
    }
    #expect(limits.admit(try channel(address)))
    limits.close(credential: token)
    #expect(!limits.admit(try channel(address)))
  }

  @Test("An address stays known while another valid token has come from it")
  func knownAddresses() throws {
    let tokens = [CredentialID(), CredentialID()]
    let limits = ConnectionLimits(
      .init(total: 100, perAddress: 100, strangers: 2, strangersPerAddress: 100))
    for token in tokens {
      let client = try channel("10.0.0.1")
      #expect(limits.admit(client))
      limits.trust(client, credential: token)
    }
    for index in 2..<4 { #expect(limits.admit(try channel("10.0.0.\(index)"))) }
    limits.close(credential: tokens[0])
    #expect(limits.admit(try channel("10.0.0.1")))
    limits.close(credential: tokens[1])
    #expect(!limits.admit(try channel("10.0.0.1")))
  }

  @Test("Only the connections of the revoked token are closed")
  func revocation() throws {
    let limits = ConnectionLimits(.init())
    let channels = try (0..<3).map { _ in try channel("10.0.0.1") }
    let tokens = [CredentialID(), CredentialID()]
    for channel in channels {
      try channel.connect(to: SocketAddress(ipAddress: "10.0.0.1", port: 1)).wait()
      #expect(limits.admit(channel))
    }
    limits.trust(channels[0], credential: tokens[0])
    limits.trust(channels[1], credential: tokens[1])
    limits.close(credential: tokens[0])
    #expect(channels.map(\.isActive) == [false, true, true])
  }

  @Test("A revocation at the moment of a request leaves nothing behind")
  func revocationDuringRequest() async throws {
    let fixture = AccessFixture()
    let credentials = try fixture.open()
    for _ in 0..<300 {
      let limits = ConnectionLimits(
        .init(total: 100, perAddress: 100, strangers: 2, strangersPerAddress: 100))
      await credentials.onRevocation { limits.close(credential: $0) }
      let (credential, token) = try await credentials.issue(
        .client(ClientID()), name: fixture.name)
      let client = NIOAsyncTestingChannel()
      client.remoteAddress = try SocketAddress(ipAddress: "10.0.0.1", port: 1)
      #expect(limits.admit(client))
      async let accepted = credentials.authenticate(
        token, onSuccess: { limits.trust(client, credential: $0.id) })
      try await credentials.revoke(credential.id)
      _ = await accepted
      // The client counts as a stranger now, or its connection is closed.
      await client.testingEventLoop.run()
      while limits.admit(try channel("10.0.0.2")) {}
      #expect(!limits.admit(try channel("10.0.0.1")))
    }
  }

  @Test("Failures count for each address and are forgotten after a while")
  func failures() async throws {
    let first = RemoteAddress(try SocketAddress(ipAddress: "10.0.0.1", port: 1))
    let second = RemoteAddress(try SocketAddress(ipAddress: "10.0.0.2", port: 1))
    let strict = FailedAttempts(.init(free: 1, period: .seconds(600), delay: .zero))
    #expect(await strict.failure(.unauthorized, from: first) is APIError)
    #expect(await strict.failure(.unauthorized, from: first) is FinalAnswer)
    #expect(await strict.failure(.unauthorized, from: second) is APIError)
    let forgetful = FailedAttempts(.init(free: 1, period: .milliseconds(1), delay: .zero))
    for _ in 0..<3 {
      #expect(await forgetful.failure(.unauthorized, from: first) is APIError)
      try await Task.sleep(for: .milliseconds(5))
    }
  }
}

extension Array where Element: Sendable {
  fileprivate var async: AsyncStream<Element> {
    AsyncStream { continuation in
      for element in self { continuation.yield(element) }
      continuation.finish()
    }
  }
}

extension Range where Bound == Int {
  fileprivate func asyncMap<Result>(_ transform: (Int) async throws -> Result) async rethrows
    -> [Result]
  {
    var results: [Result] = []
    for value in self { results.append(try await transform(value)) }
    return results
  }
}
