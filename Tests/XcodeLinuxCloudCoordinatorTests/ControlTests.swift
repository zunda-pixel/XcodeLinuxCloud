import Foundation
import Hummingbird
import Logging
import NIOConcurrencyHelpers
import ServiceLifecycleTestKit
import Testing
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

@testable import XcodeLinuxCloudCoordinator
@testable import XcodeLinuxCloudRunner

/// A complete coordinator, as the command `serve` runs it.
final class CoordinatorFixture: Sendable {
  let root: URL
  let client: ControlClient
  private let service: Task<Void, any Error>

  init() async throws {
    // The path of a socket has at most 107 bytes.
    root = URL(filePath: "/tmp").appending(path: "xlc-\(UUID().uuidString.prefix(8))")
    let directories = try Coordinator.Directories(root: root)
    _ = try Coordinator.setUp(directories)
    let control = root.appending(path: "control")
    client = ControlClient(directory: control)
    var logger = Logger(label: "test")
    logger.logLevel = .critical
    let coordinator = try Coordinator(
      directories: directories, controlDirectory: control,
      runnerDirectory: root.appending(path: "runners"),
      configuration: .init(
        address: PrivateAddress("127.0.0.1")!, port: 0, limits: StoreFixture.limits),
      logger: logger)
    let (running, continuation) = AsyncStream<Void>.makeStream()
    service = Task {
      defer { continuation.finish() }
      try await coordinator.run { _ in continuation.finish() }
    }
    for await _ in running {}
  }

  func waitForEnd() async throws { try await service.value }

  func stop() async {
    service.cancel()
    _ = await service.result
    try? FileManager.default.removeItem(at: root)
  }

  /// Presents the secret and does not wait for the owner.
  static func present(_ text: String) async throws -> String {
    let pairing = try #require(PairingText(text: text))
    let request = try APICoding.encode(
      PairingRequest(secret: pairing.secret, nonce: PairingNonce(), name: MachineName("Late")!))
    return try await RawConnection(
      certificate: pairing.certificate, port: pairing.port, authorization: ""
    ).exchange([PairingClient.request(String(decoding: request, as: UTF8.self))]) {
      $0.contains("\r\n\r\n")
    }.received
  }

  /// What `xlc pair` does. Returns the last answer of the coordinator.
  static func pair(
    _ text: String, onCode: @escaping @Sendable (String) -> Void
  ) async throws -> PairingAnswer? {
    let pairing = try #require(PairingText(text: text))
    #expect(pairing.address.description == "127.0.0.1")
    let connection = try await RawConnection(
      certificate: pairing.certificate, port: pairing.port, authorization: "")
    return try await PairingClient(connection: connection).pair(pairing.secret) { onCode($0) }
  }
}

@Suite("Commands of the owner", .timeLimit(.minutes(1)))
struct ControlTests {
  func withCoordinator(_ test: (CoordinatorFixture) async throws -> Void) async throws {
    let fixture = try await CoordinatorFixture()
    do { try await test(fixture) } catch {
      await fixture.stop()
      throw error
    }
    await fixture.stop()
  }

  /// Pairs over the network and answers the question of the command.
  ///
  /// - Parameter answers: Gets the code of the client and returns what the owner types.
  func pair(
    _ control: ControlClient, answers: @escaping @Sendable (String) -> [String?],
    whileAsking: @escaping @Sendable () async -> Void = {}
  ) async throws -> (summary: CredentialSummary?, answer: PairingAnswer?, wrongCodes: Int) {
    let (codes, code) = AsyncStream<String>.makeStream()
    let (texts, text) = AsyncStream<String>.makeStream()
    let (wrong, wrongCode) = AsyncStream<Void>.makeStream()
    async let answer = {
      for await text in texts {
        return try await CoordinatorFixture.pair(text) { code.yield($0) }
      }
      return nil
    }()
    let typed = Typing(codes: codes, answers: answers)
    let summary = try await control.pair(
      .init(
        showText: { text.yield($0) },
        askForCode: { address, name in
          #expect(address == "127.0.0.1")
          #expect(name.description == "New Mac")
          await whileAsking()
          return await typed.next()
        },
        reportWrongCode: { wrongCode.yield() }))
    wrongCode.finish()
    var count = 0
    for await _ in wrong { count += 1 }
    return (summary, try await answer, count)
  }

  /// The owner, who waits for the code and then types one answer after the other.
  actor Typing {
    private let codes: AsyncStream<String>
    private let answers: @Sendable (String) -> [String?]
    private var rest: [String?]?

    init(codes: AsyncStream<String>, answers: @escaping @Sendable (String) -> [String?]) {
      self.codes = codes
      self.answers = answers
    }

    func next() async -> String? {
      if rest == nil {
        for await code in codes {
          rest = answers(code)
          break
        }
      }
      return rest?.removeFirst()
    }
  }

  @Test("The owner pairs a machine, sees its token, and revokes it")
  func wholeWay() async throws {
    try await withCoordinator { coordinator async throws in
      let control = coordinator.client
      #expect(try await control.credentials().isEmpty)
      let result = try await pair(control) { ["0", $0] }
      let summary = try #require(result.summary)
      #expect(result.wrongCodes == 1)
      guard case .token = result.answer else {
        Issue.record("Unexpected answer \(String(describing: result.answer))")
        return
      }
      #expect(summary.kind == .client)
      #expect(summary.name.description == "New Mac")
      #expect(!summary.isRevocationUnfinished)
      #expect(try await control.credentials().map(\.id) == [summary.id])
      try await control.revoke(summary.id)
      #expect(try await control.credentials().isEmpty)
      await #expect(throws: ControlClient.Failure.self) { try await control.revoke(summary.id) }
    }
  }

  @Test("If the owner declines, nobody gets a token, and the next pairing is possible")
  func declined() async throws {
    try await withCoordinator { coordinator async throws in
      for _ in 0..<2 {
        let result = try await pair(coordinator.client) { _ in [nil] }
        #expect(result.summary == nil)
        guard case .failed(.pairingDeclined) = result.answer else {
          Issue.record("Unexpected answer \(String(describing: result.answer))")
          return
        }
      }
      #expect(try await coordinator.client.credentials().isEmpty)
    }
  }

  @Test("One command pairs at a time, and ending it ends the pairing")
  func interrupted() async throws {
    try await withCoordinator { coordinator async throws in
      let control = coordinator.client
      let (texts, text) = AsyncStream<String>.makeStream()
      let handler = ControlClient.Handler(
        showText: { text.yield($0) }, askForCode: { _, _ in nil }, reportWrongCode: {})
      let first = Task { try await control.pair(handler) }
      var iterator = texts.makeAsyncIterator()
      let old = try #require(await iterator.next())
      await #expect(throws: ControlClient.Failure.refused(PairingError.alreadyOpen.explanation)) {
        try await control.pair(handler)
      }
      first.cancel()
      _ = await first.result
      // The coordinator notices the end a moment later.
      let second = Task {
        while true {
          do { return try await control.pair(handler) } catch ControlClient.Failure.refused {
            try await Task.sleep(for: .milliseconds(10))
          }
        }
      }
      _ = try #require(await iterator.next())
      #expect(try await CoordinatorFixture.present(old).hasPrefix("HTTP/1.1 401"))
      second.cancel()
      _ = await second.result
    }
  }

  @Test("A command that answers too late does not decide about a newer pairing")
  func lateDecision() async throws {
    try await withCoordinator { coordinator async throws in
      let control = coordinator.client
      let (texts, text) = AsyncStream<String>.makeStream()
      let (asked, ask) = AsyncStream<Void>.makeStream()
      let (answered, answer) = AsyncStream<Void>.makeStream()
      let old = Task {
        try await control.pair(
          .init(
            showText: { text.yield($0) },
            askForCode: { _, _ in
              ask.finish()
              for await _ in answered {}
              return nil
            }, reportWrongCode: {}))
      }
      var iterator = texts.makeAsyncIterator()
      let pairing = try #require(await iterator.next())
      let client = Task { try await CoordinatorFixture.pair(pairing) { _ in } }
      for await _ in asked {}
      // The client gives up while the owner still looks at the question.
      client.cancel()
      _ = await client.result

      // The coordinator notices the end a moment later.
      while true {
        do {
          let new = try await pair(control) {
            [$0]
          } whileAsking: {
            // Now the owner answers the old question, while the new one is open.
            answer.finish()
            await #expect(throws: ControlClient.Failure.refused(PairingError.closed.explanation)) {
              try await old.value
            }
          }
          #expect(new.summary != nil)
          break
        } catch ControlClient.Failure.refused(PairingError.alreadyOpen.explanation) {
          try await Task.sleep(for: .milliseconds(10))
        }
      }
      #expect(try await control.credentials().count == 1)
    }
  }

  @Test("Revoking all tokens also ends the pairing of a waiting command")
  func revokeAll() async throws {
    try await withCoordinator { coordinator async throws in
      let control = coordinator.client
      _ = try await pair(control) { [$0] }
      let (texts, text) = AsyncStream<String>.makeStream()
      let waiting = Task {
        try await control.pair(
          .init(showText: { text.yield($0) }, askForCode: { _, _ in nil }, reportWrongCode: {}))
      }
      var iterator = texts.makeAsyncIterator()
      _ = await iterator.next()
      defer { waiting.cancel() }
      try await control.revokeAll()
      await #expect(throws: ControlClient.Failure.refused(PairingError.closed.explanation)) {
        try await waiting.value
      }
      #expect(try await control.credentials().isEmpty)
    }
  }

  @Test("The owner hears that the secret arrived twice, also when declining")
  func usedTwice() async throws {
    try await withCoordinator { coordinator async throws in
      let (texts, text) = AsyncStream<String>.makeStream()
      let command = Task {
        try await coordinator.client.pair(
          .init(
            showText: { text.yield($0) },
            askForCode: { _, _ in
              // The second machine arrives while the owner looks at the question.
              for await text in texts {
                _ = try? await CoordinatorFixture.present(text)
                break
              }
              return nil
            }, reportWrongCode: {}))
      }
      var iterator = texts.makeAsyncIterator()
      let pairing = try #require(await iterator.next())
      let first = Task { try await CoordinatorFixture.pair(pairing) { _ in text.yield(pairing) } }
      await #expect(throws: ControlClient.Failure.refused(PairingError.usedTwice.explanation)) {
        try await command.value
      }
      _ = await first.result
    }
  }

  @Test("A pairing does not keep the service from ending", arguments: [false, true])
  func gracefulEnd(hasClient: Bool) async throws {
    try await testGracefulShutdown { trigger in
      let coordinator = try await CoordinatorFixture()
      let start = ContinuousClock.now
      let (texts, text) = AsyncStream<String>.makeStream()
      let command = Task {
        try await coordinator.client.pair(
          .init(
            showText: { text.yield($0) },
            askForCode: { _, _ in
              // The owner decides after the service has ended.
              trigger.triggerGracefulShutdown()
              try? await coordinator.waitForEnd()
              return nil
            }, reportWrongCode: {}))
      }
      var iterator = texts.makeAsyncIterator()
      let pairing = try #require(await iterator.next())
      if hasClient {
        _ = try? await CoordinatorFixture.pair(pairing) { _ in }
      } else {
        trigger.triggerGracefulShutdown()
      }
      try await coordinator.waitForEnd()
      // After 20 seconds, it would end in any case.
      #expect(ContinuousClock.now - start < .seconds(15))
      await #expect(throws: ControlClient.Failure.self) { try await command.value }
      await coordinator.stop()
    }
  }

  @Test("A path that is too long for a socket is refused before a port is open")
  func longPath() async throws {
    let url = URL(filePath: "/tmp").appending(path: String(repeating: "x", count: 100))
    await #expect(
      throws: ControlClient.Failure.refused(Coordinator.Failure.controlPathTooLong.description)
    ) {
      try await ControlClient(directory: url).credentials()
    }
    try await withCoordinator { coordinator async throws in
      let directories = try Coordinator.Directories(
        root: coordinator.root.appending(path: "other"))
      _ = try Coordinator.setUp(directories)
      #expect(throws: Coordinator.Failure.controlPathTooLong) {
        try Coordinator(
          directories: directories, controlDirectory: url,
          runnerDirectory: coordinator.root.appending(path: "other runners"),
          configuration: .init(
            address: PrivateAddress("127.0.0.1")!, port: 0, limits: .standard),
          logger: Logger(label: "test"))
      }
    }
  }

  @Test("The certificate is replaced only while no coordinator runs, and no token stays valid")
  func replacedCertificate() async throws {
    try await withCoordinator { coordinator async throws in
      let running = try Coordinator.Directories(root: coordinator.root)
      _ = try await coordinator.client.addRunner(named: MachineName("Runner")!)
      await #expect(throws: Coordinator.Failure.stillRunning) {
        try Coordinator.replaceCertificate(running)
      }
      #expect(try await coordinator.client.credentials().count == 1)

      let root = coordinator.root.appending(path: "other")
      let directories = try Coordinator.Directories(root: root)
      let first = try Coordinator.setUp(directories)
      let access = root.appending(path: "access")
      do {
        let credentials = try CredentialStore(directory: access)
        _ = try await credentials.issue(.client(ClientID()), name: MachineName("Mac")!)
        _ = try await credentials.issue(.runner(RunnerID()), name: MachineName("Runner")!)
      }
      // A compromised coordinator could leave these to keep its key.
      let tokens = access.appending(path: "credentials")
      try Data("damaged".utf8).write(to: tokens.appending(path: "\(CredentialID()).json"))
      try FileManager.default.createDirectory(
        at: tokens.appending(path: "directory/other"), withIntermediateDirectories: true)
      let second = try Coordinator.replaceCertificate(directories)
      #expect(second.certificate != first.certificate)
      #expect(try await CredentialStore(directory: access).credentials().isEmpty)

      // A coordinator that starts during a replacement must not have read the old key before.
      let other = try Coordinator.Directories(root: coordinator.root.appending(path: "third"))
      let lock = try CredentialStore(
        directory: coordinator.root.appending(path: "third/access"))
      defer { withExtendedLifetime(lock) {} }
      #expect(throws: StorageError.alreadyInUse) {
        // Without the lock first, the missing certificate would be the error.
        try Coordinator(
          directories: other, controlDirectory: coordinator.root.appending(path: "other control"),
          runnerDirectory: coordinator.root.appending(path: "other runners"),
          configuration: .init(
            address: PrivateAddress("127.0.0.1")!, port: 0, limits: .standard),
          logger: Logger(label: "test"))
      }
    }
  }

  @Test("A second coordinator cannot take over the control socket")
  func secondCoordinator() async throws {
    try await withCoordinator { coordinator async throws in
      let directories = try Coordinator.Directories(
        root: coordinator.root.appending(path: "other"))
      _ = try Coordinator.setUp(directories)
      #expect(throws: Coordinator.Failure.controlDirectoryInUse) {
        try Coordinator(
          directories: directories, controlDirectory: coordinator.root.appending(path: "control"),
          runnerDirectory: coordinator.root.appending(path: "other runners"),
          configuration: .init(
            address: PrivateAddress("127.0.0.1")!, port: 0, limits: StoreFixture.limits),
          logger: Logger(label: "test"))
      }
      let other = coordinator.root.appending(path: "other control")
      let runners = coordinator.root.appending(path: "runners")
      #expect(throws: Coordinator.Failure.runnerDirectoryInUse) {
        try Coordinator(
          directories: directories, controlDirectory: other, runnerDirectory: runners,
          configuration: .init(
            address: PrivateAddress("127.0.0.1")!, port: 0, limits: StoreFixture.limits),
          logger: Logger(label: "test"))
      }
      #expect(try await coordinator.client.credentials().isEmpty)
    }
  }

  @Test("The owner creates a token for the runner, which can use its socket and nothing else")
  func addRunner() async throws {
    try await withCoordinator { coordinator async throws in
      let token = try await coordinator.client.addRunner(named: MachineName("My PC")!)
      let summary = try #require(try await coordinator.client.credentials().first)
      #expect(summary.kind == .runner)
      #expect(summary.name.description == "My PC")
      let runner = RunnerConnection(
        directory: coordinator.root.appending(path: "runners"), token: token)
      try await runner.begin()
      try await coordinator.client.revoke(summary.id)
      // This also closes the connection that both had kept open.
      _ = try? await runner.begin()
      await #expect(throws: RunnerConnection.Failure.refused(APIError(.unauthorized))) {
        try await runner.begin()
      }
    }
  }

  @Test("The coordinator deletes old jobs, notices lost runners, and ends quickly")
  func services() async throws {
    let root = URL(filePath: "/tmp").appending(path: "xlc-\(UUID().uuidString.prefix(8))")
    defer { try? FileManager.default.removeItem(at: root) }
    let directories = try Coordinator.Directories(root: root)
    _ = try Coordinator.setUp(directories)
    let (client, runner) = (ClientID(), RunnerID())
    let clock = NIOLockedValueBox(Date() - 31 * 24 * 60 * 60)
    let (old, lost, foreign) = try await {
      let store = try Store(
        directory: directories.store, limits: .standard,
        now: { clock.withLockedValue { $0 } }, freeBytes: { .max })
      let artifact = try await RunnerFixture.upload(to: store, client)
      let request = JobRequest(work: .iOSDeviceTests(artifact: artifact, deviceRequirements: [:]))
      let old = try await store.submit(request, from: client).id
      _ = try await store.cancel(old, of: client)
      clock.withLockedValue { $0 = Date() }
      let lost = try await store.submit(request, from: client).id
      _ = try await store.update(lost) {
        try $0.assign(to: runner, placement: .device(DeviceID()))
      }
      // Its client has no token, like one whose token was revoked.
      let stranger = ClientID()
      _ = try await RunnerFixture.upload(to: store, stranger)
      return (old, lost, try await store.submit(request, from: stranger).id)
    }()
    _ = try await CredentialStore(directory: root.appending(path: "access"))
      .issue(.client(client), name: MachineName("Mac")!)
    var logger = Logger(label: "test")
    logger.logLevel = .critical
    var runners = RunnerFixture.configuration
    runners.patience = .milliseconds(500)
    runners.waitingTime = .seconds(30)
    let coordinator = try Coordinator(
      directories: directories, controlDirectory: root.appending(path: "control"),
      runnerDirectory: root.appending(path: "runners"),
      configuration: .init(address: PrivateAddress("127.0.0.1")!, port: 0, limits: .standard),
      runners: runners, logger: logger)
    let start = try await testGracefulShutdown { trigger in
      let (running, continuation) = AsyncStream<Void>.makeStream()
      return try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { try await coordinator.run { _ in continuation.finish() } }
        for await _ in running {}
        let token = try await ControlClient(directory: root.appending(path: "control"))
          .addRunner(named: MachineName("PC")!)
        let connection = RunnerConnection(
          directory: root.appending(path: "runners"), token: token)
        try await connection.begin()
        group.addTask {
          _ = try? await connection.instructions(
            RunnerPoll(capabilities: .init(host: [:], devices: []), active: []))
        }
        try await Task.sleep(for: .seconds(2))
        let start = ContinuousClock.now
        trigger.triggerGracefulShutdown()
        try await group.waitForAll()
        return start
      }
    }
    #expect(ContinuousClock.now - start < .seconds(5))
    let jobs = root.appending(path: "store/jobs")
    #expect(!FileManager.default.fileExists(atPath: jobs.appending(path: "\(old).json").path()))
    let data = try Data(contentsOf: jobs.appending(path: "\(lost).json"))
    #expect(String(decoding: data, as: UTF8.self).contains("requeuedAt"))
    let other = try Data(contentsOf: jobs.appending(path: "\(foreign).json"))
    #expect(String(decoding: other, as: UTF8.self).contains(#""outcome":"cancelled""#))
  }

  /// Something else that answers on the socket.
  func withImpostor(
    _ respond: @escaping @Sendable (Request) -> Response,
    _ test: (URL) async throws -> Void
  ) async throws {
    let root = URL(filePath: "/tmp").appending(path: "xlc-\(UUID().uuidString.prefix(8))")
    _ = try StorageDirectory(root)
    defer { try? FileManager.default.removeItem(at: root) }
    let router = Router()
    router.get("**") { request, _ in respond(request) }
    router.delete("**") { request, _ in respond(request) }
    router.post("**") { request, _ in respond(request) }
    let (running, continuation) = AsyncStream<Void>.makeStream()
    var logger = Logger(label: "test")
    logger.logLevel = .critical
    let application = Application(
      router: router,
      configuration: .init(address: .unixDomainSocket(path: Coordinator.controlSocket(in: root))),
      onServerRunning: { _ in continuation.finish() }, logger: logger)
    let server = Task { try await application.run() }
    for await _ in running {}
    do { try await test(root) } catch {
      server.cancel()
      _ = await server.result
      throw error
    }
    server.cancel()
    _ = await server.result
  }

  @Test("A command does not follow whoever answers to another place")
  func redirect() async throws {
    try await withCoordinator { coordinator async throws in
      _ = try await pair(coordinator.client) { [$0] }
      let socket = Coordinator.controlSocket(in: coordinator.root.appending(path: "control"))
        .addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
      try await withImpostor { _ in
        Response(
          status: .temporaryRedirect, headers: [.location: "http+unix://\(socket)/credentials"])
      } _: { root async throws in
        let control = ControlClient(directory: root)
        await #expect(throws: ControlClient.Failure.self) { try await control.revokeAll() }
        await #expect(throws: ControlClient.Failure.self) { try await control.credentials() }
      }
      #expect(try await coordinator.client.credentials().count == 1)
    }
  }

  @Test("A message cannot change what the terminal shows")
  func hostileMessage() async throws {
    try await withImpostor { _ in
      let failure = ControlFailure(message: "a\u{1B}[2J\u{9B}b\r\nc")
      return (try? .json(failure, status: .notFound)) ?? Response(status: .ok)
    } _: { root async throws in
      let error = await #expect(throws: ControlClient.Failure.self) {
        try await ControlClient(directory: root).credentials()
      }
      #expect(error?.description == "a[2Jb  c")
    }
  }

  @Test(
    "An answer that is not one of a coordinator is not shown",
    arguments: [
      #"[{"kind":"\u001b[2J"}]"#, "[{\"kind\":\"\u{1B}[2J\"}]", "", "\u{1B}[2J",
    ])
  func hostileList(body: String) async throws {
    try await withImpostor { _ in
      Response(status: .ok, body: .init(byteBuffer: ByteBuffer(string: body)))
    } _: { root async throws in
      await #expect(throws: ControlClient.Failure.unexpected) {
        try await ControlClient(directory: root).credentials()
      }
    }
  }

  @Test(
    "An address is shown only as far as it was understood",
    arguments: [
      ("127.0.0.1", "127.0.0.1"), ("127.0.0.1\\u0000\\u001b[2J", "127.0.0.1"),
      ("\\u001b[2J", nil),
    ] as [(String, String?)])
  func hostileAddress(address: String, shown: String?) async throws {
    let text = try PairingText(
      address: PrivateAddress("127.0.0.1")!, port: 1,
      certificate: "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----", secret: Secret()
    ).text
    let opened = try APICoding.encode(PairingEvent.opened(id: UUID(), text: text))
    let requested = #"{"requested":{"address":"\#(address)","name":"Mac"}}"#
    let lines = String(decoding: opened, as: UTF8.self) + "\n" + requested + "\n"
    let (addresses, continuation) = AsyncStream<String>.makeStream()
    try await withImpostor { request in
      request.uri.path.hasSuffix("decision")
        ? Response(status: .noContent)
        : Response(status: .ok, body: .init(byteBuffer: ByteBuffer(string: lines)))
    } _: { root async throws in
      let result = try? await ControlClient(directory: root).pair(
        .init(
          showText: { _ in },
          askForCode: { address, _ in
            continuation.yield(address)
            return nil
          }, reportWrongCode: {}))
      _ = result
    }
    continuation.finish()
    #expect(
      await addresses.reduce(into: [String]()) { $0.append($1) } == (shown.map { [$0] } ?? []))
  }

  @Test("A command trusts only a socket in a directory that nobody else can enter")
  func untrustedSocket() async throws {
    try await withImpostor { _ in
      Response(status: .noContent)
    } _: { root async throws in
      let control = ControlClient(directory: root)
      try await control.revokeAll()
      try FileManager.default.setAttributes([.posixPermissions: 0o711], ofItemAtPath: root.path())
      await #expect(throws: ControlClient.Failure.self) { try await control.revokeAll() }

      let other = URL(filePath: root.path() + "-link")
      _ = try StorageDirectory(other)
      defer { try? FileManager.default.removeItem(at: other) }
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path())
      try FileManager.default.createSymbolicLink(
        atPath: Coordinator.controlSocket(in: other),
        withDestinationPath: Coordinator.controlSocket(in: root))
      await #expect(throws: ControlClient.Failure.self) {
        try await ControlClient(directory: other).revokeAll()
      }
    }
  }

  @Test("A command fails at once if no coordinator runs")
  func unreachable() async throws {
    let start = ContinuousClock.now
    let control = ControlClient(directory: URL(filePath: "/tmp/xlc-nothing"))
    let error = await #expect(throws: ControlClient.Failure.self) {
      try await control.credentials()
    }
    guard case .unreachable = error else {
      Issue.record("Unexpected error \(String(describing: error))")
      return
    }
    #expect(ContinuousClock.now - start < .seconds(5))
  }

  @Test("The coordinator refuses a control directory that others can enter")
  func openDirectory() async throws {
    try await withCoordinator { coordinator async throws in
      let url = coordinator.root.appending(path: "open")
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path())
      let root = coordinator.root.appending(path: "other")
      let directories = try Coordinator.Directories(root: root)
      _ = try Coordinator.setUp(directories)
      #expect(throws: StorageError.unsafeDirectory(url.path())) {
        try Coordinator(
          directories: directories, controlDirectory: url,
          runnerDirectory: root.appending(path: "runners"),
          configuration: .init(
            address: PrivateAddress("127.0.0.1")!, port: 0, limits: StoreFixture.limits),
          logger: Logger(label: "test"))
      }
    }
  }
}
