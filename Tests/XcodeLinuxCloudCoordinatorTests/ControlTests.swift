import Foundation
import Logging
import Testing
import XcodeLinuxCloudCore

@testable import XcodeLinuxCloudCoordinator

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
      configuration: .init(
        address: ListenAddress("127.0.0.1")!, port: 0, limits: StoreFixture.limits),
      logger: logger)
    let (running, continuation) = AsyncStream<Void>.makeStream()
    service = Task {
      defer { continuation.finish() }
      try await coordinator.run { _ in continuation.finish() }
    }
    for await _ in running {}
  }

  func stop() async {
    service.cancel()
    _ = await service.result
    try? FileManager.default.removeItem(at: root)
  }

  /// What `xlc pair` does. Returns the last answer of the coordinator.
  static func pair(
    _ text: String, onCode: @escaping @Sendable (String) -> Void
  ) async throws -> PairingAnswer? {
    let pairing = try #require(PairingText(text: text))
    #expect(pairing.address == "127.0.0.1")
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
    _ control: ControlClient, answers: @escaping @Sendable (String) -> [String?]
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
      let pairing = try #require(PairingText(text: old))
      let request = try APICoding.encode(
        PairingRequest(
          secret: pairing.secret, nonce: PairingNonce(), name: MachineName("Late")!))
      let answer = try await RawConnection(
        certificate: pairing.certificate, port: pairing.port, authorization: ""
      ).exchange([PairingClient.request(String(decoding: request, as: UTF8.self))]) {
        $0.contains("\r\n\r\n")
      }
      #expect(answer.received.hasPrefix("HTTP/1.1 401"))
      second.cancel()
      _ = await second.result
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
      try await control.revokeAll()
      await #expect(throws: ControlClient.Failure.refused(PairingError.closed.explanation)) {
        try await waiting.value
      }
      #expect(try await control.credentials().isEmpty)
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
      #expect(throws: StoreError.self) {
        try Coordinator(
          directories: directories, controlDirectory: url,
          configuration: .init(
            address: ListenAddress("127.0.0.1")!, port: 0, limits: StoreFixture.limits),
          logger: Logger(label: "test"))
      }
    }
  }
}
