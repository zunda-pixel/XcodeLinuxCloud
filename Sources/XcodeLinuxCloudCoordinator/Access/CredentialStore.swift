import Foundation
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

/// The tokens that the coordinator accepts (ADR-0007).
public actor CredentialStore {
  private var directory: RecordDirectory<Credential>
  /// Credentials whose token has arrived since the start.
  private var used: Set<CredentialID> = []
  /// Credentials that are refused, but whose files could not be deleted yet.
  private var revoked: Set<CredentialID> = []
  private var revocationHandlers: [@Sendable (CredentialID) -> Void] = []
  private let now: @Sendable () -> Date
  private let lock: DirectoryLock

  /// Reads the credentials in the directory, or creates it.
  ///
  /// - Parameter directory: Only this user may have access. Its parent must exist and be readable.
  public init(directory: URL) throws {
    try self.init(directory: directory, now: { Date() })
  }

  init(directory: URL, now: @escaping @Sendable () -> Date) throws {
    self.now = now
    lock = try DirectoryLock(in: StorageDirectory(directory))
    let url = directory.appending(path: "credentials")
    self.directory = try RecordDirectory(url)
    // Otherwise the role of a token would depend on chance.
    let credentials = self.directory.records.values
    guard Set(credentials.map(\.tokenDigest)).count == credentials.count else {
      throw StoreError.unreadableFile(
        url.path(percentEncoded: false), reason: "Two credentials have the same token")
    }
  }

  /// Deletes every token while no coordinator runs, also files that nobody can read. One of those must
  /// not keep the owner from locking out a thief.
  ///
  /// - Returns: The lock of the store. Keep it until a coordinator may start again.
  static func deleteAll(in directory: URL) throws -> DirectoryLock {
    let lock = try DirectoryLock(in: StorageDirectory(directory))
    let url = directory.appending(path: "credentials")
    let credentials = try StorageDirectory(url, cleansUp: false)
    do {
      let path = url.path(percentEncoded: false)
      for name in try FileManager.default.contentsOfDirectory(atPath: path) {
        try FileManager.default.removeItem(atPath: credentials.path(name))
      }
    } catch {
      // Without the reason. It contains a name that somebody may have chosen for the terminal of root.
      throw Coordinator.Failure.tokensRemain
    }
    // Only then, the tokens cannot come back after a crash.
    try credentials.synchronize()
    return lock
  }

  /// Creates a token. This is the only time that anybody can see it.
  public func issue(_ role: Credential.Role, name: MachineName) throws -> (Credential, Secret) {
    let token = Secret()
    let now = now()
    let credential = Credential(
      id: CredentialID(), role: role, name: name, issuedAt: now, tokenDigest: token.digest)
    try directory.save(credential, at: now)
    return (credential, token)
  }

  /// - Parameter onSuccess: Runs before anything else can happen here. A revocation therefore comes
  ///   either before, and the token is refused, or after, and finds what this has recorded.
  public func authenticate(
    _ token: Secret, onSuccess: @Sendable (Credential) -> Void = { _ in }
  ) -> Credential? {
    var result: Credential?
    // Does not stop at the first match, so that the time does not tell where it was.
    for credential in directory.records.values where token.matches(credential.tokenDigest) {
      result = credential
    }
    guard let result, !revoked.contains(result.id) else { return nil }
    used.insert(result.id)
    onSuccess(result)
    return result
  }

  func summaries() -> [CredentialSummary] {
    credentials().map {
      CredentialSummary($0, isRevocationUnfinished: revoked.contains($0.id))
    }
  }

  /// The clients whose token is valid.
  func clients() -> Set<ClientID> {
    Set(
      directory.records.values.compactMap {
        guard case .client(let client) = $0.role, !revoked.contains($0.id) else { return nil }
        return client
      })
  }

  func wasUsed(_ id: CredentialID) -> Bool { used.contains(id) }

  /// All credentials in the order in which they were issued. This includes those whose revocation
  /// failed, because the owner has to repeat it.
  public func credentials() -> [Credential] {
    directory.records.values.sorted {
      ($0.issuedAt, $0.id.description) < ($1.issuedAt, $1.id.description)
    }
  }

  /// Calls the handler as soon as a token is refused, even if its file cannot be deleted yet.
  func onRevocation(_ handler: @escaping @Sendable (CredentialID) -> Void) {
    revocationHandlers.append(handler)
  }

  /// Refuses the token from now on, also after a restart. Returns `false` if there is none.
  ///
  /// If this fails, the token is refused only until the next restart. Repeat it until it succeeds.
  @discardableResult
  public func revoke(_ id: CredentialID) throws -> Bool {
    guard directory.records[id] != nil else { return false }
    revoked.insert(id)
    for handler in revocationHandlers { handler(id) }
    try directory.removeForGood(id)
    revoked.remove(id)
    used.remove(id)
    return true
  }

  /// Use ``PairingDesk/revokeAll()``, or a pairing that is open could create a new token.
  func revokeAll() throws {
    var firstError: (any Error)?
    for id in directory.records.keys {
      do { try revoke(id) } catch { firstError = firstError ?? error }
    }
    if let firstError { throw firstError }
  }
}
