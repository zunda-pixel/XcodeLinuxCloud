/// How a job ended. Anything unclear is an ``infrastructureError``, never ``passed``.
public enum JobOutcome: String, Hashable, Sendable, Codable, CaseIterable {
  case passed
  case testsFailed
  case buildFailed
  case infrastructureError
  case timedOut
  case cancelled

  /// Whether a job can only end this way after it was allowed to do its work.
  var requiresRunning: Bool {
    switch self {
    case .passed, .testsFailed, .buildFailed: true
    case .infrastructureError, .timedOut, .cancelled: false
    }
  }
}
