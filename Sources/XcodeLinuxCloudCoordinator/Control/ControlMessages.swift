import Foundation
import XcodeLinuxCloudCore

/// One line of the answer while the owner pairs a client.
enum PairingEvent: Sendable, Codable {
  /// The text to carry to the client. It contains a secret.
  case opened(text: String)
  case requested(address: String, name: MachineName)
  case failed(PairingError)
}

struct PairingDecision: Sendable, Codable {
  /// What the owner typed, or `nil` to decline.
  var code: String?
}

/// The answer to a command that did not succeed.
struct ControlFailure: Error, Sendable, Codable {
  var pairing: PairingError?
  var message: String
}

/// What the owner sees of a token.
public struct CredentialSummary: Hashable, Sendable, Codable {
  public enum Kind: String, Sendable, Codable {
    case client, runner
  }

  public let id: CredentialID
  public let kind: Kind
  public let name: MachineName
  public let issuedAt: Date
  /// The token is refused now, but would be valid after a restart. The owner must revoke it again.
  public let isRevocationUnfinished: Bool

  init(_ credential: Credential, isRevocationUnfinished: Bool) {
    id = credential.id
    kind =
      switch credential.role {
      case .client: .client
      case .runner: .runner
      }
    name = credential.name
    issuedAt = credential.issuedAt
    self.isRevocationUnfinished = isRevocationUnfinished
  }
}
