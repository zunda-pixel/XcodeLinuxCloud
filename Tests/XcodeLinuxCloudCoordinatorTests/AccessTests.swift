import Foundation
import Testing
import XcodeLinuxCloudCore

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
    // A directory in place of the file cannot be deleted like a file, not even by root.
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    await #expect(throws: SystemError.self) { try await store.revoke(credential.id) }
    #expect(await store.authenticate(token) == nil)
  }

  @Test("Two processes cannot use the same credentials")
  func locking() throws {
    let store = try fixture.open()
    #expect(throws: StoreError.alreadyInUse) { try fixture.open() }
    withExtendedLifetime(store) {}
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

  func claim(
    _ offer: PairingDesk.Offer, nonce: PairingNonce = PairingNonce()
  ) -> Task<PairingDesk.Grant, any Error> {
    Task { [desk, fixture] in
      try await desk.claim(
        offer.secret, nonce: nonce, name: fixture.name, address: "192.0.2.1")
    }
  }

  @Test("After the owner accepts, the client has a working token")
  func success() async throws {
    let offer = try await desk.open()
    let nonce = PairingNonce()
    let client = claim(offer, nonce: nonce)
    let request = try await desk.request(for: offer)
    #expect(request.name == fixture.name)
    #expect(request.address == "192.0.2.1")
    #expect(request.code == PairingCode(secret: offer.secret, nonce: nonce))
    let credential = try await desk.accept(offer)
    let grant = try await client.value
    #expect(grant.credential == credential)
    #expect(await credentials.authenticate(grant.token) == credential)
    guard case .client = credential.role else {
      Issue.record("Pairing must create a client, not \(credential.role)")
      return
    }
  }

  @Test("No token exists before the owner accepts, and none after a refusal")
  func declined() async throws {
    let offer = try await desk.open()
    let client = claim(offer)
    _ = try await desk.request(for: offer)
    #expect(await credentials.credentials().isEmpty)
    await desk.decline(offer)
    await #expect(throws: PairingError.declined) { try await client.value }
    await #expect(throws: PairingError.declined) { try await desk.accept(offer) }
    #expect(await credentials.credentials().isEmpty)
  }

  @Test("A wrong secret is refused and does not disturb the pairing")
  func wrongSecret() async throws {
    let offer = try await desk.open()
    await #expect(throws: PairingError.refused) {
      try await desk.claim(
        Secret(), nonce: PairingNonce(), name: fixture.name, address: "192.0.2.2")
    }
    await #expect(throws: PairingError.noRequest) { try await desk.accept(offer) }
    let client = claim(offer)
    _ = try await desk.request(for: offer)
    _ = try await desk.accept(offer)
    _ = try await client.value
  }

  @Test("If the secret arrives twice, nobody gets a token")
  func usedTwice() async throws {
    let offer = try await desk.open()
    let first = claim(offer)
    _ = try await desk.request(for: offer)
    await #expect(throws: PairingError.alreadyUsed) { try await claim(offer).value }
    await #expect(throws: PairingError.alreadyUsed) { try await first.value }
    await #expect(throws: PairingError.usedTwice) { try await desk.accept(offer) }
    #expect(await credentials.credentials().isEmpty)
  }

  @Test("A secret works only once, and the next client learns that it was used")
  func usedAfterwards() async throws {
    let offer = try await desk.open()
    let client = claim(offer)
    _ = try await desk.request(for: offer)
    _ = try await desk.accept(offer)
    _ = try await client.value
    await #expect(throws: PairingError.alreadyUsed) { try await claim(offer).value }
    // Also while the next pairing is open.
    let next = try await desk.open()
    await #expect(throws: PairingError.alreadyUsed) { try await claim(offer).value }
    await #expect(throws: PairingError.noRequest) { try await desk.accept(next) }
    #expect(await credentials.credentials().count == 1)
  }

  @Test("An old offer cannot decide about a new pairing")
  func oldOffer() async throws {
    let old = try await desk.open()
    await desk.close(old)
    let offer = try await desk.open()
    let client = claim(offer)
    _ = try await desk.request(for: offer)
    await #expect(throws: PairingError.closed) { try await desk.accept(old) }
    await desk.decline(old)
    _ = try await desk.accept(offer)
    _ = try await client.value
  }

  @Test("Only one pairing is open at a time")
  func oneAtATime() async throws {
    let offer = try await desk.open()
    await #expect(throws: PairingError.alreadyOpen) { try await desk.open() }
    await desk.close(offer)
    _ = try await desk.open()
  }

  @Test("After the time is over, the secret is refused and both sides stop waiting")
  func expired() async throws {
    let desk = PairingDesk(credentials: credentials, validity: .milliseconds(20))
    let unused = try await desk.open()
    await #expect(throws: PairingError.expired) { try await desk.request(for: unused) }
    await #expect(throws: PairingError.refused) {
      try await desk.claim(
        unused.secret, nonce: PairingNonce(), name: fixture.name, address: "192.0.2.1")
    }
    let undecided = try await desk.open()
    await #expect(throws: PairingError.expired) {
      try await desk.claim(
        undecided.secret, nonce: PairingNonce(), name: fixture.name, address: "192.0.2.1")
    }
    await #expect(throws: PairingError.expired) { try await desk.accept(undecided) }
    #expect(await credentials.credentials().isEmpty)
  }

  @Test("If the client leaves before the decision, no token is created")
  func clientLeft() async throws {
    let offer = try await desk.open()
    let client = claim(offer)
    _ = try await desk.request(for: offer)
    client.cancel()
    await #expect(throws: PairingError.clientLeft) { try await client.value }
    await #expect(throws: PairingError.clientLeft) { try await desk.accept(offer) }
    #expect(await credentials.credentials().isEmpty)
  }

  @Test("If the command of the owner ends, the pairing ends too")
  func ownerLeft() async throws {
    let offer = try await desk.open()
    let owner = Task { [desk] in try await desk.request(for: offer) }
    owner.cancel()
    await #expect(throws: PairingError.closed) { try await owner.value }
    await #expect(throws: PairingError.refused) { try await claim(offer).value }
  }

  @Test("A client that leaves while its token is created never keeps a token")
  func leavingLate() async throws {
    for _ in 0..<200 {
      let offer = try await desk.open()
      let client = claim(offer)
      _ = try await desk.request(for: offer)
      async let accepted = try? desk.accept(offer)
      client.cancel()
      let grant = try? await client.value
      let credential = await accepted
      // Both sides agree, and every token that exists has an owner.
      #expect(grant?.credential == credential)
      #expect(await credentials.credentials().last == credential)
      try await credentials.revokeAll()
    }
  }

  @Test("If the token cannot be stored, both sides get an error")
  func failedIssue() async throws {
    let offer = try await desk.open()
    let client = claim(offer)
    _ = try await desk.request(for: offer)
    // Replaces the directory, because permissions do not stop a test that runs as root.
    let url = fixture.directory.appending(path: "credentials")
    try FileManager.default.removeItem(at: url)
    await #expect(throws: SystemError.self) { try await desk.accept(offer) }
    await #expect(throws: PairingError.closed) { try await client.value }
    #expect(await credentials.credentials().isEmpty)
  }
}
