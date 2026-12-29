import XcodeLinuxCloudCore

/// Why a request to the coordinator did not succeed.
public enum ClientFailure: Error, Hashable, Sendable, CustomStringConvertible {
  /// This machine is not paired.
  case notPaired
  /// This machine is paired already. Another pairing would leave a token that nobody uses.
  case alreadyPaired
  case unreachable(PairedCoordinator, reason: String)
  /// Something answered, but without proving that it is the paired coordinator.
  case otherCertificate(PairedCoordinator)
  /// The certificate in the pairing text or in the stored pairing cannot be used.
  case damagedCertificate
  case refused(APIError)
  case pairing(APIError.Code)
  /// The answer is not one of a coordinator of this version.
  case unexpectedAnswer

  /// Whether the same command could succeed later without a change on this machine.
  public var isUnavailable: Bool {
    switch self {
    case .unreachable: true
    case .refused(let error): Self.isUnavailable(error.code)
    case .pairing(let code): Self.isUnavailable(code)
    case .notPaired, .alreadyPaired, .otherCertificate, .damagedCertificate, .unexpectedAnswer:
      false
    }
  }

  private static func isUnavailable(_ code: APIError.Code) -> Bool {
    [.unavailable, .internalError, .limitReached, .tooSlow].contains(code)
  }

  private static func description(of limit: APIError.Limit?) -> String {
    switch limit {
    case .space, .files, .manifests:
      """
      The coordinator has no more room for the products of this machine (\(limit!.rawValue)). It \
      deletes them a week after their last use.
      """
    case .freeSpace: "The disk of the PC is almost full."
    case .uploads: "Too many uploads run at the same time. Try again when another one has ended."
    default: "The coordinator has reached a limit\(limit.map { " (\($0.rawValue))" } ?? "")."
    }
  }

  public var description: String {
    switch self {
    case .notPaired:
      """
      This machine is not paired. Run "xlc-coordinator pair" on the PC and "xlc pair" here.
      """
    case .alreadyPaired:
      """
      This machine is paired already. Run "xlc unpair" first, and revoke its old token on the PC.
      """
    case .unreachable(let coordinator, let reason):
      """
      There is no answer from \(coordinator.address) port \(coordinator.port). Is the coordinator \
      running? It also does not answer if the address of this machine is not in its list of allowed \
      addresses. (\(reason.neutralizedForTerminal))
      """
    case .otherCertificate(let coordinator):
      """
      \(coordinator.address) port \(coordinator.port) did not show the certificate from the pairing, \
      or it has expired. If the owner of the PC has replaced it, pair this machine again, after \
      "xlc unpair" if it is paired. Otherwise, something else answers at this address. Nothing was sent to it.
      """
    case .damagedCertificate:
      "The certificate of the coordinator is damaged. Pair this machine again."
    case .refused(let error):
      switch error.code {
      case .unauthorized:
        "The coordinator does not accept the token of this machine. Pair it again."
      case .unknownJob: "There is no such job."
      case .limitReached: Self.description(of: error.limit)
      case .tooSlow:
        "The network is too slow. The coordinator expects about one megabyte per second."
      default:
        "The coordinator refused the request: \(error.code.rawValue)"
          + (error.detail.map { " (\($0.neutralizedForTerminal))" } ?? "")
      }
    case .pairing(let code):
      switch code {
      case .pairingAlreadyUsed:
        """
        This pairing text was used already. If you did not use it yourself, somebody else knows it. \
        Do not type any code on the PC.
        """
      case .pairingDeclined: "The pairing was declined on the PC."
      case .pairingExpired: "The time for this pairing is over. Start it again on the PC."
      case .unauthorized:
        "The coordinator does not know this pairing text. It is wrong, or its pairing has ended."
      default: "The pairing ended: \(code.rawValue)"
      }
    case .unexpectedAnswer: "The answer is not one of a coordinator of this version."
    }
  }
}
