/// The results of one test run.
public struct TestReport: Hashable, Sendable, Codable {
  public var cases: [Case]
  /// Failures that belong to no single test, such as one in the setup of a class.
  public var failuresOutsideTests: Int
  /// How many cases are left out, because the report would be too large. `nil` if there are none.
  public var omittedCases: Int?

  public struct Case: Hashable, Sendable, Codable {
    public var className: String
    public var methodName: String
    public var status: Status
    public var seconds: Double
    public var failure: Failure?

    public init(
      className: String, methodName: String, status: Status, seconds: Double,
      failure: Failure? = nil
    ) {
      self.className = className
      self.methodName = methodName
      self.status = status
      self.seconds = seconds
      self.failure = failure
    }
  }

  public enum Status: Hashable, Sendable, Codable {
    case passed
    case expectedFailure
    case failed
    case skipped
    /// The process of the test ended while the test ran.
    case crashed
    /// The app stopped responding. The test may have passed afterwards.
    case stalled
    /// The tool reported a status that this project does not know, or none at all.
    case unknown(String)
  }

  public struct Failure: Hashable, Sendable, Codable {
    public var message: String
    public var file: String?
    public var line: Int?

    public init(message: String, file: String? = nil, line: Int? = nil) {
      self.message = message
      self.file = file
      self.line = line
    }
  }

  public init(cases: [Case], failuresOutsideTests: Int = 0) {
    self.cases = cases
    self.failuresOutsideTests = failuresOutsideTests
  }

  /// The outcome of a run that is known to be complete, or that ended with a crash.
  ///
  /// Do not use this for a run that was interrupted. Its missing tests would go unnoticed.
  public var outcomeOfCompleteRun: JobOutcome {
    var hasFailure = failuresOutsideTests > 0
    var hasStall = false
    var hasPass = false
    for testCase in cases {
      switch testCase.status {
      case .passed, .expectedFailure: hasPass = true
      case .failed, .crashed: hasFailure = true
      case .skipped: break
      case .stalled: hasStall = true
      // Without a known status, the run was not complete after all.
      case .unknown: return .infrastructureError
      }
    }
    if hasFailure { return .testsFailed }
    // A run in which every test was skipped has shown nothing.
    return hasStall || !hasPass ? .infrastructureError : .passed
  }
}
