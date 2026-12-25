import XcodeLinuxCloudCore

/// How `xlc` ends (ADR-0002). Only failed tests end with 1, so that a script can tell them from a
/// broken setup.
public enum CommandStatus {
  public static let usage: Int32 = 64
  public static let unavailable: Int32 = 69
  public static let internalError: Int32 = 70
  public static let cancelled: Int32 = 130

  public static func code(for outcome: JobOutcome) -> Int32 {
    switch outcome {
    case .passed: 0
    case .testsFailed: 1
    case .buildFailed: 65
    case .infrastructureError: unavailable
    case .timedOut: 124
    case .cancelled: cancelled
    }
  }

  public static func code(for error: any Error) -> Int32 {
    switch error {
    case let failure as ClientFailure where failure.isUnavailable: unavailable
    // The upload failed, and the next one can succeed.
    case ProductsProblem.changed: unavailable
    case is CancellationError: cancelled
    default: internalError
    }
  }
}
