/// How a job ended. Anything unclear is an ``infrastructureError``, never ``passed``.
public enum JobOutcome: String, Hashable, Sendable, Codable, CaseIterable {
  case passed
  case testsFailed
  case buildFailed
  case infrastructureError
  case timedOut
  case cancelled

  /// Whether a job can only end this way after it was allowed to do its work.
  var requiresStart: Bool {
    switch self {
    case .passed, .testsFailed, .buildFailed: true
    case .infrastructureError, .timedOut, .cancelled: false
    }
  }
}

/// An outcome and, if it needs one, an explanation for the user.
///
/// The reason must not contain device identifiers or credentials.
public struct JobConclusion: Hashable, Sendable, Codable {
  public let outcome: JobOutcome
  public let reason: String?

  public init(_ outcome: JobOutcome, reason: String? = nil) {
    self.outcome = outcome
    self.reason = reason
  }
}
