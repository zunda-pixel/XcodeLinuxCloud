import Foundation
import XcodeLinuxCloudCore

/// The tokens that the coordinator accepts (ADR-0007).
public actor CredentialStore {
  private var directory: RecordDirectory<Credential>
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
    self.directory = try RecordDirectory(directory.appending(path: "credentials"))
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

  public func authenticate(_ token: Secret) -> Credential? {
    var result: Credential?
    // Does not stop at the first match, so that the time does not tell where it was.
    for credential in directory.records.values where token.matches(credential.tokenDigest) {
      result = credential
    }
    return result
  }

  /// All credentials in the order in which they were issued.
  public func credentials() -> [Credential] {
    directory.records.values.sorted {
      ($0.issuedAt, $0.id.description) < ($1.issuedAt, $1.id.description)
    }
  }

  /// Refuses the token from now on, also after a restart. Returns `false` if there is none.
  ///
  /// If this fails, the token is refused only until the next restart.
  @discardableResult
  public func revoke(_ id: CredentialID) throws -> Bool {
    guard directory.records[id] != nil else { return false }
    try directory.removeForGood(id)
    return true
  }

  /// Revokes every token, for example after somebody may have copied the key of the coordinator.
  public func revokeAll() throws {
    var firstError: (any Error)?
    for id in directory.records.keys {
      do { try directory.removeForGood(id) } catch { firstError = firstError ?? error }
    }
    if let firstError { throw firstError }
  }
}
