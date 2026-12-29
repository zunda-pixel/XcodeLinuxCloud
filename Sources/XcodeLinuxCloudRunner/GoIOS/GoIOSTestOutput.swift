import Foundation
import XcodeLinuxCloudCore

/// What `ios runxctest` of go-ios 1.3.2 left behind, and what it means (ADR-0005).
///
/// go-ios exits with 0 also after a failed test, a crash, and a pulled cable, so the exit code alone
/// says nothing.
public struct GoIOSTestOutput: Sendable {
  public var exitCode: Int32
  public var standardOutput: Data
  /// What go-ios wrote to its standard error, one JSON value on each line.
  public var log: Data
  /// The end of what the tests and XCTest printed.
  public var testLog: Data
  /// The identifier of the iPhone, which must not appear in a message for the user.
  public var udid: String
  /// What Swift Testing printed after the tests of XCTest. `nil` if the test bundle does not use it.
  var swiftTesting: SwiftTestingResult?

  enum SwiftTestingResult {
    case found(SwiftTestingOutput)
    case missing
    /// XCTest started Swift Testing, although the test bundle does not seem to use it.
    case unexpected(SwiftTestingOutput)
  }

  public init(
    exitCode: Int32, standardOutput: Data, log: Data, testLog: Data, udid: String
  ) {
    self.exitCode = exitCode
    self.standardOutput = standardOutput
    self.log = log
    self.testLog = testLog
    self.udid = udid
  }

  public enum Reading: Hashable, Sendable {
    /// The run reached its end, and every test has a result.
    case complete(TestReport)
    /// The connection to the test ended while the last test of the report ran.
    ///
    /// This is a crash if the iPhone stayed connected the whole time. go-ios writes the same if
    /// somebody pulls the cable.
    case interrupted(TestReport)
    /// The results cannot be trusted. They are for the user to read, never for a decision.
    case unusable(reason: String, TestReport)
  }

  public func read() -> Reading {
    let report = Self.report(from: standardOutput)
    func unusable(_ reason: String) -> Reading {
      .unusable(reason: reason, report ?? TestReport(cases: []))
    }
    // The log first. If go-ios could not start the tests, only the log says why.
    let ending: LogEnding
    switch checkLog() {
    case .success(let result): ending = result
    case .failure(let problem): return unusable(problem.reason)
    }
    guard exitCode == 0 else { return unusable("go-ios ended with exit code \(exitCode)") }
    guard var report else { return unusable("go-ios printed no readable results") }
    // XCTest runs its own tests first. go-ios adds the tests of Swift Testing that belong to a suite.
    var others: ArraySlice<TestReport.Case> = []
    if swiftTesting != nil, let summary = XCTestSummary(in: testLog) {
      others = report.cases.dropFirst(summary.executed)
      report.cases.removeLast(others.count)
    }
    let withoutResult = report.cases.filter {
      if case .unknown = $0.status { true } else { false }
    }
    guard let summary = XCTestSummary(in: testLog) else {
      // Tests run one after another, so the running one should be the last and the only one without
      // a result. Anything else is unclear.
      guard ending == .lostConnection else {
        return unusable(
          "The output of the tests has no summary, so it is unclear if all of them ran")
      }
      guard report.cases.last?.status == .unknown(""), withoutResult.count == 1 else {
        return unusable("The connection to the iPhone ended while no test was running")
      }
      return .interrupted(report)
    }
    // go-ios drops some failures without a trace (issue #48), and cannot read some reports
    // (issue #41). XCTest itself counts everything, so both have to agree.
    let failed = report.cases.count { $0.status == .failed }
    guard withoutResult.isEmpty, report.cases.count == summary.executed,
      report.cases.count(where: { $0.status == .skipped }) == summary.skipped,
      failed == 0 || summary.failures > 0
    else {
      return unusable(
        """
        The results of go-ios do not match those of XCTest, which ran \(summary.executed) tests with \
        \(summary.failures) failures
        """)
    }
    if failed == 0 { report.failuresOutsideTests = summary.failures }
    guard let swiftTesting else { return .complete(report) }
    return add(swiftTesting, others, to: report, ending)
  }

  private func add(
    _ result: SwiftTestingResult, _ others: ArraySlice<TestReport.Case>, to report: TestReport,
    _ ending: LogEnding
  ) -> Reading {
    let output: SwiftTestingOutput
    switch result {
    case .found(let found): output = found
    case .missing: return Self.withoutSwiftTesting(report)
    case .unexpected(let found):
      // Then there was nothing to run, and go-ios must not know more tests than XCTest.
      if found.isComplete, found.cases.isEmpty, found.errorsOutsideTests == 0, others.isEmpty {
        return .complete(report)
      }
      return .unusable(
        reason: """
          Tests of Swift Testing ran that are not in the test bundle itself, such as in a framework. \
          Their results were not checked
          """, report)
    }
    let xcTests = report.cases
    var report = report
    report.cases += output.cases + output.running
    if ending == .lostConnection, output.summary == nil {
      guard output.running.count == 1, !output.isUnclear else {
        return .unusable(
          reason: "The connection to the iPhone ended, and it is unclear which test was running",
          report)
      }
      return .interrupted(report)
    }
    guard output.isComplete else {
      return .unusable(
        reason: "The output of Swift Testing is incomplete, so the results are not certain", report)
    }
    guard output.cases.count > 0 else { return Self.withoutSwiftTesting(report) }
    guard Self.fits(output, others, xcTests: xcTests) else {
      return .unusable(
        reason: "The results of go-ios do not match the output of Swift Testing", report)
    }
    report.failuresOutsideTests += output.errorsOutsideTests
    return .complete(report)
  }

  private static func withoutSwiftTesting(_ report: TestReport) -> Reading {
    .unusable(reason: "The test bundle uses Swift Testing, but none of these tests ran", report)
  }

  /// Whether go-ios tells the same about the tests of Swift Testing as far as it knows them.
  ///
  /// go-ios does not know the display name of a test, leaves out functions without a suite, and names
  /// the inner suite instead of the test in nested ones. For a test with arguments, it has a case for
  /// each of them.
  private static func fits(
    _ output: SwiftTestingOutput, _ others: ArraySlice<TestReport.Case>, xcTests: [TestReport.Case]
  ) -> Bool {
    let names = Set(output.cases.map(\.methodName))
    let failedNames = Set(output.cases.filter { $0.status == .failed }.map(\.methodName))
    var failed: Set<String> = []
    for test in others {
      switch test.status {
      // go-ios loses the end of a test after a nested suite (issue #65). The output is complete by now.
      case .unknown(""): break
      case .unknown, .stalled, .crashed: return false
      case .failed:
        if names.contains(test.methodName), !failedNames.contains(test.methodName) { return false }
        failed.insert("\(test.className)/\(test.methodName)")
      case .passed, .skipped, .expectedFailure: break
      }
    }
    // If go-ios had left out a test of XCTest, one of these would have taken its place. The names of
    // XCTest have no parentheses, also for an asynchronous test. This does not find a test in a nested
    // suite, but XCTest itself has counted the failures.
    let isMixedUp = xcTests.contains { $0.methodName.hasSuffix(")") }
    return !isMixedUp && failed.count <= output.cases.count { $0.status == .failed }
  }

  // MARK: Log

  private struct LogProblem: Error {
    let reason: String
  }

  private struct LogRecord: Decodable {
    let level: String
    let msg: String
    let error: String?

    private enum CodingKeys: String, CodingKey {
      case level, msg, err, error
    }

    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      // Bounded before anything compares it, because part of it can come from a test.
      level = try container.decode(String.self, forKey: .level).bounded(to: 100)
      msg = try container.decode(String.self, forKey: .msg).bounded(to: 2000)
      // Only some records use these keys for a text. The last record before exit code 1 has `err`.
      let text =
        (try? container.decode(String.self, forKey: .error))
        ?? (try? container.decode(String.self, forKey: .err))
      error = text?.bounded(to: 2000)
    }
  }

  private enum LogEnding {
    case normal
    /// go-ios could not read a report, and continued.
    case unreadableReport
    case lostConnection
  }

  private func checkLog() -> Result<LogEnding, LogProblem> {
    var ending = LogEnding.normal
    var hasClosedConnection = false
    for line in log.split(separator: UInt8(ascii: "\n")) {
      guard let record = try? JSONDecoder().decode(LogRecord.self, from: line) else {
        return .failure(LogProblem(reason: "go-ios wrote an unreadable log"))
      }
      if ["Failed running Xctest", "Failed running Xcuitest"].contains(record.msg) {
        if record.error?.hasPrefix("lost connection to testmanagerd") == true {
          ending = .lostConnection
        } else if record.error?.hasPrefix("Unarchive:") == true {
          ending = .unreadableReport
        } else if record.error?.contains("Timed out while enabling automation mode") == true {
          // The iPhone does not say what it waits for (issue #44).
          return .failure(
            LogProblem(
              reason: """
                The iPhone did not allow UI automation within a minute. Unlock it, turn on "Enable UI \
                Automation" under Settings > Developer, and send the job again. Look at the iPhone \
                then, because it can ask for its passcode
                """))
        } else {
          return .failure(LogProblem(reason: message("go-ios could not run the tests", record)))
        }
      } else if ["conn1 closed unexpectedly", "conn2 closed unexpectedly"].contains(record.msg) {
        hasClosedConnection = true
      } else if !["DEBUG", "INFO", "WARN"].contains(record.level) {
        return .failure(LogProblem(reason: message("go-ios reported an error", record)))
      }
    }
    guard ending == .lostConnection || !hasClosedConnection else {
      return .failure(LogProblem(reason: "go-ios reported a closed connection and went on"))
    }
    return .success(ending)
  }

  private func message(_ text: String, _ record: LogRecord) -> String {
    // The lines after the first one are a stack trace of go-ios.
    let error = record.error?.split(whereSeparator: \.isNewline).first.map(String.init)
    let details = [record.msg, error].compactMap(\.self).joined(separator: ": ")
      .hidingIdentifier(udid)
    return "\(text): \(details.bounded(to: 500))"
  }

  // MARK: Results

  private struct Suite: Decodable {
    /// `null` if go-ios added no test to it.
    let tests: [Test]?

    private enum CodingKeys: String, CodingKey {
      case tests = "TestCases"
    }
  }

  private struct Test: Decodable {
    let className: String
    let methodName: String
    let status: String
    let problem: Problem
    let nanoseconds: Int64

    private enum CodingKeys: String, CodingKey {
      case className = "ClassName"
      case methodName = "MethodName"
      case status = "Status"
      case problem = "Err"
      case nanoseconds = "Duration"
    }
  }

  private struct Problem: Decodable {
    let message: String
    let file: String
    let line: UInt64

    private enum CodingKeys: String, CodingKey {
      case message = "Message"
      case file = "File"
      case line = "Line"
    }
  }

  private static func report(from data: Data) -> TestReport? {
    // All keys come from go-ios. Only values come from the test, and nothing compares them here.
    guard let suites = try? JSONDecoder().decode([Suite].self, from: data) else { return nil }
    return TestReport(
      cases: suites.flatMap { suite in
        (suite.tests ?? []).map { test in
          TestReport.Case(
            className: test.className.bounded(to: 1000),
            methodName: test.methodName.bounded(to: 1000), status: status(test.status),
            seconds: Double(test.nanoseconds) / 1_000_000_000, failure: failure(test.problem))
        }
      })
  }

  private static func status(_ text: String) -> TestReport.Status {
    switch text.bounded(to: 100) {
    case "passed": .passed
    case "failed": .failed
    case "skipped": .skipped
    case "expected failure": .expectedFailure
    case "stalled": .stalled
    case let other: .unknown(other)
    }
  }

  private static func failure(_ problem: Problem) -> TestReport.Failure? {
    guard !problem.message.isEmpty || !problem.file.isEmpty else { return nil }
    // A path on the Mac that built the test.
    let path =
      URL(string: problem.file)
      .flatMap { $0.isFileURL ? $0.path(percentEncoded: false) : nil } ?? ""
    return TestReport.Failure(
      message: problem.message.bounded(to: 10_000),
      file: problem.file.isEmpty ? nil : (path.isEmpty ? problem.file : path).bounded(to: 4000),
      line: problem.line == 0 ? nil : Int(exactly: problem.line))
  }
}

extension GoIOSTestOutput.Reading {
  /// The results and the outcome of the run.
  ///
  /// - Parameter staysConnected: Whether the iPhone still answers through the same tunnel as before
  ///   the run. A tunnel that starts again has another address, and a dead one may still be listed.
  public func conclusion(staysConnected: Bool) -> (JobConclusion, TestReport) {
    switch self {
    case .complete(let report):
      let outcome = report.outcomeOfCompleteRun
      return (JobConclusion(outcome, reason: Self.reason(outcome, report)), report)
    case .interrupted(var report):
      guard staysConnected else {
        return (
          JobConclusion(.infrastructureError, reason: "The connection to the iPhone was lost"),
          report
        )
      }
      report.cases[report.cases.count - 1].status = .crashed
      return (
        JobConclusion(
          report.outcomeOfCompleteRun, reason: "The tests ended early, probably with a crash"),
        report
      )
    case .unusable(let reason, let report):
      return (JobConclusion(.infrastructureError, reason: reason), report)
    }
  }

  private static func reason(_ outcome: JobOutcome, _ report: TestReport) -> String? {
    if report.failuresOutsideTests > 0 {
      return """
        There was a failure that belongs to no single test, such as one in the setup of a class. \
        The output of the tests names it
        """
    }
    guard outcome == .infrastructureError else { return nil }
    if report.cases.isEmpty { return "No test ran" }
    return report.cases.contains { $0.status == .stalled }
      ? "A test stopped responding, so its result is not known" : "Every test was skipped"
  }
}
