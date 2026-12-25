import Foundation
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
          return try await server.pairing.accept(offer, code: code.description)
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
  func exitCodes() {
    #expect(JobOutcome.allCases.filter { CommandStatus.code(for: $0) == 0 } == [.passed])
    #expect(JobOutcome.allCases.filter { CommandStatus.code(for: $0) == 1 } == [.testsFailed])
    #expect(CommandStatus.code(for: ClientFailure.notPaired) == 69)
    #expect(CommandStatus.code(for: CancellationError()) == 130)
    #expect(CommandStatus.code(for: PairingStoreError.keychain(1)) == 70)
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
    PairingStore(directory: directory, tokens: FileTokenStore(directory: directory))
  }

  @Test("A pairing is private to the user and can be forgotten")
  func persistence() throws {
    defer { try? FileManager.default.removeItem(at: parent) }
    #expect(try open().load() == nil)
    #expect(throws: ClientFailure.notPaired) { try open().remove() }
    let token = Secret()
    try open().save(coordinator, token: token)
    let loaded = try #require(try open().load())
    #expect(loaded.coordinator == coordinator)
    #expect(loaded.token.text == token.text)
    for (path, mode) in [("", 0o700), ("coordinator.json", 0o600), ("token", 0o600)] {
      let attributes = try FileManager.default.attributesOfItem(
        atPath: directory.appending(path: path).path())
      #expect(attributes[.posixPermissions] as? Int == mode)
    }
    let content = try String(
      contentsOf: directory.appending(path: "coordinator.json"), encoding: .utf8)
    #expect(!content.contains(token.text))
    try open().remove()
    #expect(try open().load() == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path()).isEmpty)
  }

  @Test("An address that is not private is refused, also from the file")
  func changedAddress() throws {
    defer { try? FileManager.default.removeItem(at: parent) }
    try open().save(coordinator, token: Secret())
    let file = directory.appending(path: "coordinator.json")
    let content = try String(contentsOf: file, encoding: .utf8)
    try Data(content.replacing("192.168.1.5", with: "8.8.8.8").utf8).write(to: file)
    #expect(throws: DecodingError.self) { try open().load() }
  }

  @Test("A directory that others can enter is refused")
  func openDirectory() throws {
    defer { try? FileManager.default.removeItem(at: parent) }
    try open().save(coordinator, token: Secret())
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: directory.path())
    #expect(throws: StorageError.self) { try open().load() }
  }
}
