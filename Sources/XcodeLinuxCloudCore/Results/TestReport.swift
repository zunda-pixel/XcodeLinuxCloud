/// The results of one test run.
public struct TestReport: Hashable, Sendable, Codable {
  public var cases: [Case]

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
    /// The tool reported something that does not say whether the test passed.
    case unclear(String)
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

  public init(cases: [Case]) {
    self.cases = cases
  }

  /// The outcome of a run that is known to be complete.
  ///
  /// Do not use this for a run that was interrupted. Its missing tests would go unnoticed.
  public var outcomeOfCompleteRun: JobOutcome {
    if cases.contains(where: { $0.status == .failed }) { return .testsFailed }
    let allClear = cases.allSatisfy { $0.status == .passed || $0.status == .expectedFailure }
    return allClear && !cases.isEmpty ? .passed : .infrastructureError
  }
}
