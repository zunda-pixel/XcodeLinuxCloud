import AsyncHTTPClient
import Foundation
import HTTPTypes
import Logging
import NIOCore
import NIOFoundationCompat
import NIOPosix
import NIOSSL
import Testing
import XcodeLinuxCloudCore

@testable import XcodeLinuxCloudCoordinator

@Suite("Addresses to listen on")
struct ListenAddressTests {
  @Test(
    "Private and loopback addresses are accepted",
    arguments: [
      "127.0.0.1", "10.0.0.1", "172.16.0.1", "172.31.255.254", "192.168.1.5", "100.64.0.1",
      "100.127.255.254", "::1", "fd00::1", "fc00::1",
    ])
  func accepted(text: String) {
    #expect(ListenAddress(text)?.description == text)
  }

  @Test(
    "Every other address is refused",
    arguments: [
      "0.0.0.0", "::", "8.8.8.8", "172.15.0.1", "172.32.0.1", "192.169.0.1", "100.63.0.1",
      "100.128.0.1", "169.254.1.1", "224.0.0.1", "255.255.255.255", "2001:db8::1", "fe80::1",
      "fe80::1%eth0", "ff02::1", "::ffff:192.168.1.5", "::192.168.1.5", "::ffff:0.0.0.0",
      "localhost", "", " 10.0.0.1", "10.0.0.1 ", "10.1", "010.0.0.1", "0x0a000001", "10.0.0.1:80",
      "[::1]", "10.0.0.1\0", "*",
    ])
  func refused(text: String) {
    #expect(ListenAddress(text) == nil)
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
    let file = directory.appending(path: "identity.json").path()
    let attributes = try FileManager.default.attributesOfItem(atPath: file)
    #expect(attributes[.posixPermissions] as? Int == 0o600)
  }

  @Test("A damaged identity is refused, and the error does not contain the key")
  func damaged() throws {
    defer { try? FileManager.default.removeItem(at: directory) }
    let other = FileManager.default.temporaryDirectory.appending(path: "identity-\(UUID())")
    defer { try? FileManager.default.removeItem(at: other) }
    let first = try CoordinatorIdentity.create(in: directory)
    let second = try CoordinatorIdentity.create(in: other)
    let file = directory.appending(path: "identity.json")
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
    #expect(identity.expiresAt < now + 825 * day)
    #expect(identity.expiresAt > now + 824 * day)
    #expect(!identity.expiresSoon(now: now + 764 * day))
    #expect(identity.expiresSoon(now: now + 766 * day))
    var dumped = ""
    dump(identity, to: &dumped)
    #expect(!dumped.contains("KEY"))
    #expect(!"\(identity)".contains("KEY"))
  }
}

/// A running coordinator and a client that pins its certificate.
final class ServerFixture: Sendable {
  let root = FileManager.default.temporaryDirectory.appending(path: "server-\(UUID())")
  let store: Store
  let credentials: CredentialStore
  let identity: CoordinatorIdentity
  let token: Secret
  let client: ClientID
  let port: Int
  private let server: Task<Void, any Error>

  init(_ change: (inout CoordinatorServer.Configuration) -> Void = { _ in }) async throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    store = try Store(directory: root.appending(path: "store"), limits: StoreFixture.limits)
    credentials = try CredentialStore(directory: root.appending(path: "access"))
    identity = try CoordinatorIdentity.create(in: root.appending(path: "identity"))
    client = ClientID()
    token = try await credentials.issue(.client(client), name: MachineName("Mac")!).1
    var configuration = CoordinatorServer.Configuration(
      address: ListenAddress("127.0.0.1")!, port: 0, limits: StoreFixture.limits)
    change(&configuration)
    var logger = Logger(label: "test")
    logger.logLevel = .critical
    let coordinator = CoordinatorServer(
      configuration: configuration, identity: identity, store: store, credentials: credentials,
      logger: logger)
    let (ports, continuation) = AsyncStream<Int>.makeStream()
    server = Task {
      defer { continuation.finish() }
      try await coordinator.run { continuation.yield($0) }
    }
    var iterator = ports.makeAsyncIterator()
    port = try #require(await iterator.next())
  }

  func stop() async {
    server.cancel()
    _ = await server.result
    try? FileManager.default.removeItem(at: root)
  }

  func tls() throws -> TLSConfiguration {
    var tls = TLSConfiguration.makeClientConfiguration()
    tls.trustRoots = .certificates(
      try NIOSSLCertificate.fromPEMBytes(Array(identity.certificate.utf8)))
    tls.minimumTLSVersion = .tlsv13
    return tls
  }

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
    let http = HTTPClient(eventLoopGroupProvider: .singleton, configuration: configuration)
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

  func upload(_ content: Data) async throws -> UInt {
    try await send("PUT", "v1/files/\(ContentDigest(of: content))", body: .bytes(content)).status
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
      let decoder = JSONDecoder()
      decoder.dateDecodingStrategy = .iso8601
      let status = try decoder.decode(JobStatus.self, from: submitted.body)
      #expect(status.job.request == request)
      let path = "v1/jobs/\(status.job.id)"
      #expect(
        try decoder.decode(JobStatus.self, from: await server.send("GET", path).body) == status)
      #expect(
        try decoder.decode([JobStatus].self, from: await server.send("GET", "v1/jobs").body)
          == [status])
      for decision in [Job.CancellationDecision.cancelled, .tooLate] {
        let answer = try await server.send("POST", path + "/cancellation")
        #expect(try decoder.decode(JobCancellation.self, from: answer.body).decision == decision)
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
      let requests: [(String, String, HTTPClientRequest.Body?, APIError.Code)] = [
        ("PUT", file, .bytes(Data("other".utf8)), .digestMismatch),
        ("PUT", file, .bytes(Data(count: 1001)), .limitReached),
        ("PUT", file, withoutLength, .malformedRequest),
        ("PUT", "v1/files/nothing", .bytes(content), .malformedRequest),
        ("PUT", "v1/files/..%2F..%2Fx", .bytes(content), .malformedRequest),
        ("PUT", artifact, .bytes(content), .manifestRejected),
        ("PUT", artifact, .bytes(Data(count: 100_001)), .limitReached),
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
      // A complete HTTP client would stop by itself after the answer.
      let context = try NIOSSLContext(configuration: server.tls())
      let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
        .channelInitializer { channel in
          channel.eventLoop.makeCompletedFuture {
            try channel.pipeline.syncOperations.addHandler(
              NIOSSLClientHandler(
                context: context, serverHostname: CoordinatorIdentity.hostName))
          }
        }
        .connect(host: "127.0.0.1", port: server.port).get()
      let token = isAuthorized ? "Authorization: Bearer \(server.token.text)\r\n" : ""
      try await channel.writeAndFlush(
        ByteBuffer(
          string: "GET /v1/jobs HTTP/1.1\r\nHost: a\r\n\(token)"
            + "Transfer-Encoding: chunked\r\n\r\n"))
      let start = ContinuousClock.now
      // The end of a TLS connection may wait up to 5 seconds for the other side.
      while channel.isActive, ContinuousClock.now - start < .seconds(15) {
        try? await channel.writeAndFlush(ByteBuffer(string: "1\r\nx\r\n"))
        try await Task.sleep(for: .milliseconds(5))
      }
      #expect(!channel.isActive)
      try? await channel.close()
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
        await #expect(throws: (any Error).self) {
          try await server.send("GET", "v1/jobs", tls: tls)
        }
      }
      await #expect(throws: (any Error).self) {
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

extension Array where Element: Sendable {
  fileprivate var async: AsyncStream<Element> {
    AsyncStream { continuation in
      for element in self { continuation.yield(element) }
      continuation.finish()
    }
  }
}
