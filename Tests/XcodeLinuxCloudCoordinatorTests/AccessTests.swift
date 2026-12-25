import Foundation
import Testing
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

@testable import XcodeLinuxCloudCoordinator

final class AccessFixture: Sendable {
  let directory = FileManager.default.temporaryDirectory.appending(path: "access-\(UUID())")
  let name = MachineName("Mac")!

  func open() throws -> CredentialStore { try CredentialStore(directory: directory) }

  func files() throws -> [URL] {
    try FileManager.default.contentsOfDirectory(
      at: directory.appending(path: "credentials"), includingPropertiesForKeys: nil)
  }

  deinit {
    try? FileManager.default.removeItem(at: directory)
  }
}

@Suite("Credentials")
struct CredentialStoreTests {
  let fixture = AccessFixture()

  @Test("Only the right token is accepted, also after a restart")
  func authentication() async throws {
    let client = Credential.Role.client(ClientID())
    let runner = Credential.Role.runner(RunnerID())
    let tokens: [Secret]
    do {
      let store = try fixture.open()
      tokens = [
        try await store.issue(client, name: fixture.name).1,
        try await store.issue(runner, name: fixture.name).1,
      ]
      #expect(await store.authenticate(tokens[0])?.role == client)
    }
    let store = try fixture.open()
    #expect(await store.summaries().map(\.isRevocationUnfinished) == [false, false])
    #expect(await store.authenticate(tokens[0])?.role == client)
    #expect(await store.authenticate(tokens[1])?.role == runner)
    #expect(await store.authenticate(Secret()) == nil)
    #expect(await store.credentials().map(\.role) == [client, runner])
  }

  @Test("The token is not on the disk, and only this user can read the file")
  func storedForm() async throws {
    let store = try fixture.open()
    let (credential, token) = try await store.issue(.client(ClientID()), name: fixture.name)
    let file = try #require(try fixture.files().first)
    let content = try String(contentsOf: file, encoding: .utf8)
    #expect(!content.contains(token.text))
    #expect(content.contains(token.digest.hexadecimal))
    #expect(file.lastPathComponent == "\(credential.id).json")
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path())
    #expect(attributes[.posixPermissions] as? Int == 0o600)
  }

  @Test("A revoked token is refused at once and after a restart")
  func revocation() async throws {
    let revoked: Secret
    let kept: Secret
    do {
      let store = try fixture.open()
      let (credential, token) = try await store.issue(.client(ClientID()), name: fixture.name)
      (_, kept) = try await store.issue(.client(ClientID()), name: fixture.name)
      revoked = token
      #expect(try await store.revoke(credential.id))
      #expect(try await !store.revoke(credential.id))
      #expect(await store.authenticate(revoked) == nil)
    }
    let store = try fixture.open()
    #expect(await store.authenticate(revoked) == nil)
    #expect(await store.authenticate(kept) != nil)
    try await store.revokeAll()
    #expect(await store.authenticate(kept) == nil)
    #expect(try fixture.files().isEmpty)
  }

  @Test("If the file cannot be deleted, the token is refused anyway and the owner hears of it")
  func failedRevocation() async throws {
    let store = try fixture.open()
    let (credential, token) = try await store.issue(.client(ClientID()), name: fixture.name)
    let file = try #require(try fixture.files().first)
    let content = try Data(contentsOf: file)
    // A directory in place of the file cannot be deleted like a file, not even by root.
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    for _ in 0..<2 {
      await #expect(throws: SystemError.self) { try await store.revoke(credential.id) }
      await #expect(throws: SystemError.self) { try await store.revokeAll() }
      #expect(await store.authenticate(token) == nil)
      #expect(await store.credentials() == [credential])
      // The owner sees that they have to repeat it.
      #expect(await store.summaries().map(\.isRevocationUnfinished) == [true])
    }
    // Once the problem is gone, the revocation can be repeated and lasts.
    try FileManager.default.removeItem(at: file)
    try content.write(to: file)
    #expect(try await store.revoke(credential.id))
    #expect(try fixture.files().isEmpty)
    #expect(await store.credentials().isEmpty)
    #expect(await store.authenticate(token) == nil)
  }

  @Test("Two processes cannot use the same credentials")
  func locking() throws {
    let store = try fixture.open()
    #expect(throws: StorageError.alreadyInUse) { try fixture.open() }
    withExtendedLifetime(store) {}
  }

  @Test("Two files with the same token stop the start")
  func duplicateToken() async throws {
    do {
      let store = try fixture.open()
      _ = try await store.issue(.client(ClientID()), name: fixture.name)
    }
    let file = try #require(try fixture.files().first)
    let original = try RecordDirectory<Credential>.decode(Data(contentsOf: file), path: "")
    let copy = Credential(
      id: CredentialID(), role: .runner(RunnerID()), name: original.name,
      issuedAt: original.issuedAt, tokenDigest: original.tokenDigest)
    try RecordDirectory.encode(copy).write(
      to: file.deletingLastPathComponent().appending(path: "\(copy.id).json"))
    #expect(throws: StoreError.self) { try fixture.open() }
  }

  /// If this test fails, a change altered the format on disk. Keep reading the old format, or use
  /// a new format version.
  @Test("Credentials from the first version can still be read and are written the same way")
  func formatOnDisk() throws {
    let sample = #"""
      {"content":{"id":"00000000-0000-0000-0000-000000000001","issuedAt":0,"name":"Mac","role":{"client":{"_0":"00000000-0000-0000-0000-000000000002"}},"tokenDigest":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"},"formatVersion":1}
      """#
    let credential = try RecordDirectory<Credential>.decode(Data(sample.utf8), path: "sample")
    #expect(String(decoding: try RecordDirectory.encode(credential), as: UTF8.self) == sample)
  }
}

@Suite("Pairing", .timeLimit(.minutes(1)))
struct PairingDeskTests {
  let fixture = AccessFixture()
  let credentials: CredentialStore
  let desk: PairingDesk

  init() throws {
    credentials = try fixture.open()
    desk = PairingDesk(credentials: credentials)
  }

  /// A client that has used the secret and now shows its code.
  struct Client {
    let code: String
    let grant: Task<PairingDesk.Grant, any Error>
  }

  func claim(_ secret: Secret, at desk: PairingDesk) async throws -> PairingDesk.Claim {
    try await desk.claim(
      secret, nonce: PairingNonce(), name: fixture.name, address: "192.0.2.1")
  }

  func connect(_ offer: PairingDesk.Offer, to desk: PairingDesk? = nil) async throws -> Client {
    let desk = desk ?? self.desk
    let nonce = PairingNonce()
    let claim = try await desk.claim(
      offer.secret, nonce: nonce, name: fixture.name, address: "192.0.2.1")
    let code = PairingCode(
      secret: offer.secret, clientNonce: nonce, coordinatorNonce: claim.nonce)
    return Client(code: code.description, grant: Task { try await desk.grant(for: claim) })
  }

  @Test("After the owner types the code of the client, the client has a working token")
  func success() async throws {
    let offer = try await desk.open()
    let client = try await connect(offer)
    let request = try await desk.request(for: offer)
    #expect(request == .init(name: fixture.name, address: "192.0.2.1"))
    let credential = try await desk.accept(offer, code: client.code)
    let grant = try await client.grant.value
    #expect(grant.credential == credential)
    #expect(await credentials.authenticate(grant.token) == credential)
    guard case .client = credential.role else {
      Issue.record("Pairing must create a client, not \(credential.role)")
      return
    }
  }

  @Test("A wrong code creates no token, and the owner can type it again")
  func wrongCode() async throws {
    let offer = try await desk.open()
    let client = try await connect(offer)
    _ = try await desk.request(for: offer)
    for code in ["", String(client.code.dropLast())] {
      await #expect(throws: PairingError.wrongCode) { try await desk.accept(offer, code: code) }
    }
    #expect(await credentials.credentials().isEmpty)
    _ = try await desk.accept(offer, code: client.code)
    _ = try await client.grant.value
  }

  @Test("The owner hears of a client only when it can show its code")
  func earlyRequest() async throws {
    let offer = try await desk.open()
    let nonce = PairingNonce()
    let claim = try await desk.claim(
      offer.secret, nonce: nonce, name: fixture.name, address: "192.0.2.1")
    let code = PairingCode(
      secret: offer.secret, clientNonce: nonce, coordinatorNonce: claim.nonce
    ).description
    await #expect(throws: PairingError.noRequest) { try await desk.accept(offer, code: code) }
    let owner = Task { [desk] in try await desk.request(for: offer) }
    await desk.leave(claim)
    await #expect(throws: PairingError.clientLeft) { try await owner.value }
    await #expect(throws: PairingError.clientLeft) { try await desk.grant(for: claim) }
  }

  @Test("No token exists before the owner accepts, and none after a refusal")
  func declined() async throws {
    let offer = try await desk.open()
    let client = try await connect(offer)
    _ = try await desk.request(for: offer)
    #expect(await credentials.credentials().isEmpty)
    try await desk.decline(offer)
    await #expect(throws: PairingError.declined) { try await client.grant.value }
    await #expect(throws: PairingError.declined) {
      try await desk.accept(offer, code: client.code)
    }
    #expect(await credentials.credentials().isEmpty)
  }

  @Test("A wrong secret is refused and does not disturb the pairing")
  func wrongSecret() async throws {
    let offer = try await desk.open()
    await #expect(throws: PairingError.refused) { try await claim(Secret(), at: desk) }
    let client = try await connect(offer)
    await #expect(throws: PairingError.refused) { try await claim(Secret(), at: desk) }
    _ = try await desk.request(for: offer)
    _ = try await desk.accept(offer, code: client.code)
    _ = try await client.grant.value
  }

  @Test("If the secret arrives twice, nobody gets a token")
  func usedTwice() async throws {
    let offer = try await desk.open()
    let first = try await connect(offer)
    _ = try await desk.request(for: offer)
    await #expect(throws: PairingError.alreadyUsed) { try await claim(offer.secret, at: desk) }
    await #expect(throws: PairingError.alreadyUsed) { try await first.grant.value }
    await #expect(throws: PairingError.usedTwice) {
      try await desk.accept(offer, code: first.code)
    }
    #expect(await credentials.credentials().isEmpty)
  }

  @Test("A secret works only once, and the next client learns that it was used")
  func usedAfterwards() async throws {
    let offer = try await desk.open()
    let client = try await connect(offer)
    _ = try await desk.request(for: offer)
    _ = try await desk.accept(offer, code: client.code)
    _ = try await client.grant.value
    await #expect(throws: PairingError.alreadyUsed) { try await claim(offer.secret, at: desk) }
    // Also while the next pairing is open.
    let next = try await desk.open()
    await #expect(throws: PairingError.alreadyUsed) { try await claim(offer.secret, at: desk) }
    await #expect(throws: PairingError.noRequest) {
      try await desk.accept(next, code: client.code)
    }
    #expect(await credentials.credentials().count == 1)
  }

  @Test("The reuse of a secret is reported once for each secret")
  func reuseReport() async throws {
    for _ in 0..<2 {
      let offer = try await desk.open()
      let claim = try await claim(offer.secret, at: desk)
      await desk.leave(claim)
      #expect(await desk.shouldReportReuse())
      #expect(await !desk.shouldReportReuse())
    }
  }

  @Test("An old offer cannot decide about a new pairing")
  func oldOffer() async throws {
    let old = try await desk.open()
    await desk.close(old)
    let offer = try await desk.open()
    let client = try await connect(offer)
    _ = try await desk.request(for: offer)
    await #expect(throws: PairingError.closed) {
      try await desk.accept(old, code: client.code)
    }
    await #expect(throws: PairingError.closed) { try await desk.decline(old) }
    _ = try await desk.accept(offer, code: client.code)
    _ = try await client.grant.value
  }

  @Test("Only one pairing is open at a time")
  func oneAtATime() async throws {
    let offer = try await desk.open()
    await #expect(throws: PairingError.alreadyOpen) { try await desk.open() }
    await desk.close(offer)
    _ = try await desk.open()
  }

  @Test("Only one command can wait for the client of a pairing")
  func twoOwners() async throws {
    let offer = try await desk.open()
    try await withThrowingTaskGroup(of: PairingError?.self) { group in
      for _ in 0..<2 {
        group.addTask { [desk] in
          do {
            _ = try await desk.request(for: offer)
            return nil
          } catch {
            return error as? PairingError
          }
        }
      }
      // One of them is refused at once. The other one gets the request.
      #expect(try await group.next() == .some(.alreadyOpen))
      _ = try await connect(offer)
      #expect(try await group.next() == .some(nil))
    }
  }

  @Test("After the time is over, the secret is refused, even if the timer is late")
  func expired() async throws {
    let desk = PairingDesk(credentials: credentials, validity: .zero)
    let offer = try await desk.open()
    await #expect(throws: PairingError.refused) { try await claim(offer.secret, at: desk) }
    await #expect(throws: PairingError.expired) { try await desk.request(for: offer) }
    _ = try await desk.open()
  }

  @Test("If the owner does not decide in time, both sides stop waiting")
  func undecided() async throws {
    // Long enough for the client to arrive, also on a busy machine.
    let desk = PairingDesk(credentials: credentials, validity: .seconds(2))
    let offer = try await desk.open()
    let client = try await connect(offer, to: desk)
    await #expect(throws: PairingError.expired) { try await client.grant.value }
    await #expect(throws: PairingError.expired) {
      try await desk.accept(offer, code: client.code)
    }
    #expect(await credentials.credentials().isEmpty)
  }

  @Test("If the client leaves before the decision, no token is created")
  func clientLeft() async throws {
    let offer = try await desk.open()
    let client = try await connect(offer)
    _ = try await desk.request(for: offer)
    client.grant.cancel()
    await #expect(throws: PairingError.clientLeft) { try await client.grant.value }
    await #expect(throws: PairingError.clientLeft) {
      try await desk.accept(offer, code: client.code)
    }
    #expect(await credentials.credentials().isEmpty)
  }

  @Test("If the command of the owner ends, the pairing ends too")
  func ownerLeft() async throws {
    let offer = try await desk.open()
    let owner = Task { [desk] in try await desk.request(for: offer) }
    owner.cancel()
    await #expect(throws: PairingError.closed) { try await owner.value }
    await #expect(throws: PairingError.refused) { try await claim(offer.secret, at: desk) }
  }

  enum Ending: CaseIterable {
    case clientLeft, usedTwice, declined, closed
  }

  @Test(
    "A pairing that ends while the token is created leaves no token", arguments: Ending.allCases)
  func endingLate(ending: Ending) async throws {
    let (started, start) = AsyncStream<Void>.makeStream()
    let (released, release) = AsyncStream<Void>.makeStream()
    let desk = PairingDesk(credentials: credentials, validity: .seconds(600)) {
      [credentials] name in
      let result = try await credentials.issue(.client(ClientID()), name: name)
      start.finish()
      for await _ in released {}
      return result
    }
    let offer = try await desk.open()
    let client = try await connect(offer, to: desk)
    _ = try await desk.request(for: offer)
    let owner = Task { try await desk.accept(offer, code: client.code) }
    for await _ in started {}
    #expect(await credentials.credentials().count == 1)
    await #expect(throws: PairingError.noRequest) {
      try await desk.accept(offer, code: client.code)
    }

    let expected: PairingError
    switch ending {
    case .clientLeft:
      client.grant.cancel()
      while await !desk.isEnding { await Task.yield() }
      expected = .clientLeft
    case .usedTwice:
      await #expect(throws: PairingError.alreadyUsed) {
        try await claim(offer.secret, at: desk)
      }
      expected = .usedTwice
    case .declined:
      try await desk.decline(offer)
      expected = .declined
    case .closed:
      await desk.close(offer)
      expected = .closed
    }
    release.finish()
    await #expect(throws: expected) { try await owner.value }
    await #expect(throws: expected == .usedTwice ? .alreadyUsed : expected) {
      try await client.grant.value
    }
    #expect(await credentials.credentials().isEmpty)
  }

  @Test("Revoking all tokens also ends the open pairing")
  func revokeAll() async throws {
    let offer = try await desk.open()
    let client = try await connect(offer)
    _ = try await desk.request(for: offer)
    _ = try await credentials.issue(.client(ClientID()), name: fixture.name)
    try await desk.revokeAll()
    await #expect(throws: PairingError.closed) {
      try await desk.accept(offer, code: client.code)
    }
    await #expect(throws: PairingError.closed) { try await client.grant.value }
    #expect(await credentials.credentials().isEmpty)
  }

  @Test("Whenever a client leaves, both sides agree about the outcome")
  func leavingLate() async throws {
    for _ in 0..<200 {
      let offer = try await desk.open()
      let client = try await connect(offer)
      _ = try await desk.request(for: offer)
      async let accepted = try? desk.accept(offer, code: client.code)
      client.grant.cancel()
      let grant = try? await client.grant.value
      let credential = await accepted
      #expect(grant?.credential == credential)
      #expect(await credentials.credentials().last == credential)
      try await credentials.revokeAll()
    }
  }

  @Test("If the token cannot be stored, both sides get an error")
  func failedIssue() async throws {
    let offer = try await desk.open()
    let client = try await connect(offer)
    _ = try await desk.request(for: offer)
    // Removes the directory, because permissions do not stop a test that runs as root.
    let url = fixture.directory.appending(path: "credentials")
    try FileManager.default.removeItem(at: url)
    await #expect(throws: SystemError.self) { try await desk.accept(offer, code: client.code) }
    await #expect(throws: PairingError.closed) { try await client.grant.value }
    #expect(await credentials.credentials().isEmpty)
  }
}
