import Foundation
import XcodeLinuxCloudCore

public typealias CredentialID = RandomID<Credential>

/// What the coordinator knows about a token. The token itself is not part of it.
public struct Credential: Hashable, Sendable, Codable, DirectoryRecord {
  static let formatVersion = 1

  /// What the holder of a token may do. Neither role can do the work of the other.
  public enum Role: Hashable, Sendable, Codable {
    /// Uploads artifacts, and submits, reads, and cancels its own jobs.
    case client(ClientID)
    /// Takes jobs and reports on them.
    case runner(RunnerID)
  }

  public let id: CredentialID
  public let role: Role
  public let name: MachineName
  public let issuedAt: Date
  let tokenDigest: ContentDigest
}
