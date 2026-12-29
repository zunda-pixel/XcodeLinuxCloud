import Foundation
import Testing
import XcodeLinuxCloudCore

@testable import XcodeLinuxCloudRunner

/// The texts come from go-ios 1.3.2 with an iPhone 15 Pro on iOS 18.5 and tests of Xcode 27.3
/// (issue #5). Only identifiers and paths were changed.
@Suite("Results of go-ios")
struct GoIOSTestOutputTests {
  static let udid = "00000000-0123456789ABCDEF"

  static func test(
    _ name: String, _ status: String, message: String = "", file: String = "", line: Int = 0
  ) -> String {
    """
    {"ClassName":"SampleTests","MethodName":"\(name)","Status":"\(status)","Err":{"Message":"\
    \(message)","File":"\(file)","Line":\(line)},"Duration":32441000,"Attachments":null}
    """
  }

  static func suites(_ tests: String...) -> String {
    """
    [{"Name":"Selected tests","StartDate":"2026-12-26T10:52:39Z","EndDate":"0001-01-01T00:00:00Z",\
    "TestDuration":0,"TotalDuration":0,"TestCases":[]},{"Name":"SampleTests","StartDate":\
    "2026-12-26T10:52:39Z","EndDate":"2026-12-26T10:52:39Z","TestDuration":34106000,\
    "TotalDuration":35600000,"TestCases":[\(tests.joined(separator: ","))]}]

    """
  }

  static let log = """
    {"time":"2026-12-26T19:52:38.373799779+09:00","level":"WARN","msg":"go-ios agent is not running."}
    {"time":"2026-12-26T19:52:38.920734629+09:00","level":"INFO","msg":"authorized","module":\
    "go-ios/testmanagerd","udid":"\(udid)","pid":1752,"authorized":true}
    {"time":"2026-12-26T19:52:39.568062454+09:00","level":"INFO","msg":"device called local method",\
    "module":"go-ios/testmanagerd","id":"","sel":"_XCT_didFormPlanWithData:"}
    {"time":"2026-12-26T19:52:39.603774415+09:00","level":"INFO","msg":"device called local method",\
    "sel":"_XCT_testCaseWithIdentifier:wasSkippedWithMessage:sourceCodeContext:"}
    {"time":"2026-12-26T19:52:39.605539914+09:00","level":"INFO","msg":"Killing test runner"}

    """

  static let lostConnection =
    log + """
      {"time":"2026-12-26T19:52:51.600126164+09:00","level":"ERROR","msg":"conn1 closed unexpectedly",\
      "module":"go-ios/testmanagerd","udid":"\(udid)","error":"EOF"}
      {"time":"2026-12-26T19:52:51.602853112+09:00","level":"INFO","msg":"Failed running Xctest",\
      "error":"lost connection to testmanagerd. the test-runner may have been killed"}

      """

  /// The end of a run, as XCTest prints it. The first line shares its beginning with another message.
  static func summary(
    _ executed: Int, skipped: Int = 0, failures: Int = 0, suite: String = "Selected tests",
    lineEnding: String = "\n"
  ) -> String {
    let skips = skipped == 0 ? "" : "\(skipped) test\(skipped == 1 ? "" : "s") skipped and "
    return [
      "XCTestOutputBarrierTest Suite 'SampleTests' failed at 2026-12-26 19:52:39.621.",
      "\t Executed 100 tests, with 100 failures (0 unexpected) in 0.034 (0.036) seconds",
      """
      XCTestOutputBarrierTest Suite '\(suite)' \(failures == 0 ? "passed" : "failed") at 2026-12-26 \
      19:52:39.622.
      """,
      """
      \t Executed \(executed) test\(executed == 1 ? "" : "s"), with \(skips)\(failures) \
      failure\(failures == 1 ? "" : "s") (0 unexpected) in 0.034 (0.036) seconds
      """,
      "XCTestOutputBarrier19:52:39.628 Sample[1752:484406] Creating future for 'flushing telemetry'",
      "",
    ].joined(separator: lineEnding)
  }

  static func read(
    _ output: String, _ log: String = log, exitCode: Int32 = 0, summary: String
  ) -> GoIOSTestOutput.Reading {
    GoIOSTestOutput(
      exitCode: exitCode, standardOutput: Data(output.utf8), log: Data(log.utf8),
      testLog: Data(summary.utf8), udid: udid
    ).read()
  }

  @Test("A complete run has a result for every test")
  func complete() throws {
    let reading = Self.read(
      Self.suites(
        Self.test(
          "testFails", "failed", message: "failed - Expected failure",
          file: "file:///Users/me/My%20App/SampleTests.swift", line: 6),
        Self.test("testPasses", "passed"), Self.test("testSkipped", "skipped"),
        Self.test("testExpected", "expected failure")),
      summary: Self.summary(4, skipped: 1, failures: 1))
    let (conclusion, report) = reading.conclusion(staysConnected: true)
    #expect(conclusion == JobConclusion(.testsFailed))
    #expect(report.cases.map(\.status) == [.failed, .passed, .skipped, .expectedFailure])
    #expect(
      report.cases.first
        == .init(
          className: "SampleTests", methodName: "testFails", status: .failed, seconds: 0.032441,
          failure: .init(
            message: "failed - Expected failure", file: "/Users/me/My App/SampleTests.swift",
            line: 6)))
    #expect(report.cases.dropFirst().allSatisfy { $0.failure == nil })
  }

  @Test("A run passes only if a test passed and none is unclear")
  func outcomes() {
    let passed = Self.test("testPasses", "passed")
    let failed = Self.test("testFails", "failed")
    let skipped = Self.test("a", "skipped")
    for (tests, summary, outcome, reason) in [
      ([passed], Self.summary(1), JobOutcome.passed, nil),
      ([passed], Self.summary(1, suite: "All tests", lineEnding: "\r\n"), .passed, nil),
      ([passed, skipped], Self.summary(2, skipped: 1), .passed, nil),
      ([passed, skipped, skipped], Self.summary(3, skipped: 2), .passed, nil),
      ([Self.test("a", "expected failure")], Self.summary(1), .passed, nil),
      // One test can fail in several places.
      ([passed, failed], Self.summary(2, failures: 3), .testsFailed, nil),
      ([skipped], Self.summary(1, skipped: 1), .infrastructureError, "Every test was skipped"),
      ([], Self.summary(0), .infrastructureError, "No test ran"),
      (
        [passed, Self.test("a", "stalled")], Self.summary(2), .infrastructureError,
        "A test stopped responding, so its result is not known"
      ),
    ] {
      let output = Self.suites().replacing("[]}]", with: "[\(tests.joined(separator: ","))]}]")
      #expect(
        Self.read(output, summary: summary).conclusion(staysConnected: true).0
          == JobConclusion(outcome, reason: reason))
    }
  }

  @Test("The results have to match what XCTest counted")
  func mismatch() {
    let passed = Self.test("testPasses", "passed")
    for (tests, summary) in [
      // go-ios lost a test, or a failure of one.
      ([passed], Self.summary(2)), ([passed], Self.summary(1, skipped: 1)),
      ([passed, Self.test("a", "failed")], Self.summary(2)),
      ([passed, Self.test("a", "new")], Self.summary(2)),
      ([passed, Self.test("a", "")], Self.summary(2)), ([], Self.summary(1)),
    ] {
      let output = Self.suites().replacing("[]}]", with: "[\(tests.joined(separator: ","))]}]")
      let (conclusion, _) = Self.read(output, summary: summary).conclusion(staysConnected: true)
      #expect(conclusion.outcome == .infrastructureError)
      #expect(conclusion.reason?.contains("do not match") == true)
    }
    // Without the summary, tests could be missing. The line of one suite is not enough.
    for summary in [
      "", "Test Suite 'SampleTests' passed at 1.\n\t Executed 1 test, with 0 failures (",
    ] {
      let (conclusion, _) = Self.read(Self.suites(passed), summary: summary)
        .conclusion(staysConnected: true)
      #expect(conclusion.outcome == .infrastructureError)
      #expect(conclusion.reason?.contains("has no summary") == true)
    }
  }

  /// `XCTFail` in `class func setUp()` leaves no trace in the results and the log (issue #48).
  @Test("A failure that go-ios dropped is found")
  func droppedFailure() {
    let (conclusion, report) = Self.read(
      Self.suites(Self.test("testPasses", "passed")), summary: Self.summary(1, failures: 1)
    ).conclusion(staysConnected: true)
    #expect(conclusion.outcome == .testsFailed)
    #expect(conclusion.reason?.contains("no single test") == true)
    #expect(report.failuresOutsideTests == 1)
  }

  /// After an attachment or a crash of the app under a UI test (issue #41).
  @Test("A report that go-ios could not read does no harm if the numbers match")
  func unreadableReport() {
    let log =
      Self.log + """
        {"level":"INFO","msg":"Failed running Xctest","error":"Unarchive: interface conversion: \
        interface {} is string, not map[string]interface {}\\ngoroutine 50 [running]:"}
        """
    let passed = Self.suites(Self.test("testPasses", "passed"))
    #expect(
      Self.read(passed, log, summary: Self.summary(1)).conclusion(staysConnected: true).0
        == JobConclusion(.passed))
    for summary in ["", Self.summary(2)] {
      #expect(
        Self.read(passed, log, summary: summary).conclusion(staysConnected: true).0.outcome
          == .infrastructureError)
    }
  }

  @Test("A lost connection is a crash only if the iPhone stayed connected")
  func lostConnection() {
    let reading = Self.read(
      Self.suites(Self.test("testPasses", "passed"), Self.test("testCrashes", "")),
      Self.lostConnection, summary: "")
    let (crash, crashReport) = reading.conclusion(staysConnected: true)
    #expect(crash.outcome == .testsFailed)
    #expect(crash.reason != nil)
    #expect(crashReport.cases.map(\.status) == [.passed, .crashed])
    // go-ios has two connections. Either one can end first.
    let other = Self.read(
      Self.suites(Self.test("testCrashes", "")),
      Self.lostConnection.replacing("conn1", with: "conn2"), summary: "")
    #expect(other.conclusion(staysConnected: true).0.outcome == .testsFailed)
    let (unplugged, report) = reading.conclusion(staysConnected: false)
    #expect(unplugged.outcome == .infrastructureError)
    #expect(report.cases.map(\.status) == [.passed, .unknown("")])
  }

  @Test("A lost connection between two tests has no cause that the user could find")
  func lostBetweenTests() {
    for tests in [
      Self.suites(), Self.suites(Self.test("a", "passed")),
      Self.suites(Self.test("a", ""), Self.test("b", "passed")),
      Self.suites(Self.test("a", ""), Self.test("b", "")),
      Self.suites(Self.test("a", "new")),
    ] {
      let (conclusion, _) = Self.read(tests, Self.lostConnection, summary: "")
        .conclusion(staysConnected: true)
      #expect(
        conclusion
          == JobConclusion(
            .infrastructureError,
            reason: "The connection to the iPhone ended while no test was running"))
    }
  }

  @Test("The user learns what to do if the iPhone does not allow UI automation")
  func automationMode() throws {
    let error = """
      {"level":"INFO","msg":"Failed running Xctest","error":"Timed out while enabling automation \
      mode. (Error code: 1000, Domain: com.apple.dt.XCTest.XCTFuture)"}
      """
    let (conclusion, _) = Self.read("null\n", Self.log + error, summary: Self.summary(1))
      .conclusion(staysConnected: true)
    #expect(conclusion.outcome == .infrastructureError)
    #expect(conclusion.reason?.contains("Enable UI Automation") == true)
  }

  @Test("Nothing that looks wrong counts as passed, but its results are kept")
  func unusable() {
    let passed = Self.suites(Self.test("a", "passed"))
    let error = """
      {"level":"INFO","msg":"Failed running Xctest","error":"cannot initiate a session with \
      \(Self.udid): Timed out\\ngoroutine 50 [running]:"}
      """
    for (output, log, exitCode, reason) in [
      (passed, Self.log, 2, "go-ios ended with exit code 2"),
      (
        "", Self.log + #"{"level":"ERROR","msg":"Device not found: \#(Self.udid)","err":"text"}"#,
        1,
        "go-ios reported an error: Device not found: <iPhone>: text"
      ),
      // go-ios could not even start the tests, and only the log says why.
      (
        "null\n", Self.log + error, 0,
        """
        go-ios could not run the tests: Failed running Xctest: cannot initiate a session with \
        <iPhone>: Timed out
        """
      ),
      ("null\n", Self.log, 0, "go-ios printed no readable results"),
      ("", Self.log, 0, "go-ios printed no readable results"),
      (passed + passed, Self.log, 0, "go-ios printed no readable results"),
      (passed + "text", Self.log, 0, "go-ios printed no readable results"),
      (passed, Self.log + "panic: text\n", 0, "go-ios wrote an unreadable log"),
      (
        passed, Self.log + error, 0,
        """
        go-ios could not run the tests: Failed running Xctest: cannot initiate a session with \
        <iPhone>: Timed out
        """
      ),
      (
        passed, Self.log + #"{"level":"ERROR","msg":"conn1 closed unexpectedly","error":"EOF"}"#, 0,
        "go-ios reported a closed connection and went on"
      ),
      (
        passed, Self.log + #"{"level":"ERROR","msg":"new","error":{"code":1}}"#, 0,
        "go-ios reported an error: new"
      ),
      (passed, Self.log + #"{"level":"FATAL","msg":"new"}"#, 0, "go-ios reported an error: new"),
    ] {
      let (conclusion, report) = Self.read(
        output, log, exitCode: Int32(exitCode), summary: Self.summary(1)
      )
      .conclusion(staysConnected: true)
      #expect(conclusion == JobConclusion(.infrastructureError, reason: reason))
      #expect(report.cases.count == (output == passed ? 1 : 0))
    }
  }

  @Test("The text of a test cannot make its result unreadable")
  func hostileText() throws {
    let marks = String(repeating: "\u{301}", count: 100_000)
    let long = String(repeating: "x", count: 100_000)
    let reading = Self.read(
      Self.suites(
        Self.test("a", "failed", message: "a" + marks + "b", file: "file:"),
        Self.test("b", "failed", message: long, file: "not a URL")),
      summary: Self.summary(2, failures: 2))
    let (conclusion, report) = reading.conclusion(staysConnected: true)
    #expect(conclusion.outcome == .testsFailed)
    #expect(report.cases[0].failure?.message.unicodeScalars.count == 32)
    #expect(report.cases[1].failure?.message.unicodeScalars.count == 10_001)
    #expect(report.cases[1].failure?.file == "not a URL")
    #expect(report.cases[0].failure?.file == "file:")
    // The coordinator refuses text with too many marks.
    #expect(throws: Never.self) {
      try APICoding.decode(TestReport.self, from: try APICoding.encode(report))
    }
  }

  @Test("Hostile text in names, numbers, and the log neither crashes nor blocks the reader")
  func hostileValues() throws {
    let marks = String(repeating: "\u{301}\u{316}", count: 50_000)
    let long = String(repeating: "x", count: 100_000)
    // More than an `Int` can hold. Replaced first, because that compares the text.
    let output = Self.suites(Self.test("NAME", "STATUS", message: "a"))
      .replacing("\"Line\":0", with: "\"Line\":\(UInt64.max)")
      .replacing("SampleTests\",\"M", with: "\(long)\",\"M").replacing("NAME", with: long)
      .replacing("STATUS", with: marks)
    guard case .unusable(_, let report) = Self.read(output, summary: Self.summary(1)) else {
      Issue.record("The status is not known")
      return
    }
    let first = try #require(report.cases.first)
    #expect(first.className.unicodeScalars.count == 1001)
    #expect(first.methodName.unicodeScalars.count == 1001)
    #expect(first.failure == .init(message: "a"))
    guard case .unknown(let status) = first.status else {
      Issue.record("Unexpected status")
      return
    }
    #expect(status.unicodeScalars.count == 30)

    let start = ContinuousClock.now
    for record in [
      #"{"level":"ERROR","msg":"\#(marks)\#(long)"}"#,
      #"{"level":"INFO","msg":"Failed running Xctest","error":"\#(marks)\#(long)"}"#,
    ] {
      let (conclusion, _) = Self.read(Self.suites(), Self.log + record, summary: "")
        .conclusion(staysConnected: true)
      #expect(conclusion.outcome == .infrastructureError)
      #expect(try #require(conclusion.reason).unicodeScalars.count < 600)
    }
    #expect(ContinuousClock.now - start < .seconds(5))
  }

  @Test("Suites without tests are normal")
  func emptySuites() {
    let output = Self.suites(Self.test("a", "passed"))
      .replacing("\"TestCases\":[]", with: "\"TestCases\":null")
    #expect(
      Self.read(output, summary: Self.summary(1)).conclusion(staysConnected: true).0.outcome
        == .passed)
  }

  @Test("The identifier of the iPhone is hidden in every form")
  func identifier() {
    for form in [Self.udid, Self.udid.lowercased(), Self.udid.filter { $0 != "-" }] {
      #expect(
        "a \(form)\u{301} b\(form)".hidingIdentifier(Self.udid) == "a <iPhone>\u{301} b<iPhone>")
    }
    #expect("é text".hidingIdentifier("") == "é text")
  }

  @Test("Only the end of a long output is read")
  func longOutput() {
    let line = Data("a line of the test\n".utf8)
    var log = Data(Self.summary(7).utf8)
    while log.count < XCTestSummary.relevantBytes { log += line }
    #expect(XCTestSummary(in: log)?.executed == 7)
    log += Data(repeating: UInt8(ascii: "\n"), count: 1000)
    #expect(XCTestSummary(in: log) == nil)
    #expect(XCTestSummary(in: Data("Test Suite 'All tests' passed at 1.".utf8)) == nil)
    let huge = Self.summary(1).replacing("Executed 1 ", with: "Executed 99999999999999999999 ")
    #expect(XCTestSummary(in: Data(huge.utf8)) == nil)
  }

  // MARK: Swift Testing

  /// One test of XCTest that passed, and what go-ios knows about the tests of Swift Testing.
  private static func readSwiftTesting(
    _ lines: String, goIOS tests: [String] = [], xcTests: [String] = [test("testA", "passed")],
    executed: Int = 1, log: String = log, staysConnected: Bool = true
  ) -> (JobConclusion, TestReport) {
    var output = SwiftTestingOutput(module: "Module")
    for line in lines.split(separator: "\n") { output.read(line.utf8) }
    let all = (xcTests + tests).joined(separator: ",")
    var result = GoIOSTestOutput(
      exitCode: 0, standardOutput: Data(suites().replacing("[]}]", with: "[\(all)]}]").utf8),
      log: Data(log.utf8), testLog: Data(summary(executed).utf8), udid: udid)
    result.swiftTesting = .found(output)
    return result.read().conclusion(staysConnected: staysConnected)
  }

  private static let passedRun = """
    ◇ Test a() started.
    ✔ Test a() passed after 0.5 seconds.
    ✔ Test run with 1 test in 0 suites passed after 0.5 seconds.
    """

  @Test("The results of both kinds of tests are one report")
  func swiftTesting() {
    let (conclusion, report) = Self.readSwiftTesting(
      Self.passedRun, goIOS: [Self.test("a()", "passed")])
    #expect(conclusion == JobConclusion(.passed))
    // go-ios lists this one too, but it counts once.
    #expect(report.cases.map(\.methodName) == ["testA", "a()"])
    // It does not always know how a test ended.
    #expect(
      Self.readSwiftTesting(Self.passedRun, goIOS: [Self.test("a()", "")]).0
        == JobConclusion(.passed))
  }

  @Test("A bundle without Swift Testing can have a run of it without tests, but none with tests")
  func unexpectedSwiftTesting() {
    let end = "✔ Test run with 0 tests in 0 suites passed after 0.001 seconds."
    for (lines, outcome) in [
      (end, JobOutcome.passed), (Self.passedRun, .infrastructureError),
      ("◇ Suite A started.", .infrastructureError),
    ] {
      var output = SwiftTestingOutput(module: "")
      for line in lines.split(separator: "\n") { output.read(line.utf8) }
      var result = GoIOSTestOutput(
        exitCode: 0,
        standardOutput: Data(Self.suites(Self.test("testA", "passed")).utf8),
        log: Data(Self.log.utf8), testLog: Data(Self.summary(1).utf8), udid: Self.udid)
      result.swiftTesting = .unexpected(output)
      #expect(result.read().conclusion(staysConnected: true).0.outcome == outcome)
    }
  }

  @Test("A failure that only go-ios knows counts, also if Swift Testing had nothing to run")
  func unexpectedFailure() {
    var output = SwiftTestingOutput(module: "")
    output.read("✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.".utf8)
    var result = GoIOSTestOutput(
      exitCode: 0,
      standardOutput: Data(
        Self.suites(Self.test("testA", "passed"), Self.test("testB", "failed")).utf8),
      log: Data(Self.log.utf8), testLog: Data(Self.summary(1).utf8), udid: Self.udid)
    result.swiftTesting = .unexpected(output)
    #expect(result.read().conclusion(staysConnected: true).0.outcome == .infrastructureError)
  }

  @Test("An issue that belongs to no test of Swift Testing fails the job")
  func lateIssue() {
    let (conclusion, report) = Self.readSwiftTesting(
      """
      ◇ Test a() started.
      ✔ Test a() passed after 0.5 seconds.
      ✘ Test a() recorded an issue at A.swift:1:2: late
      ✘ Test run with 1 test in 0 suites failed after 0.5 seconds with 1 issue.
      """)
    #expect(conclusion.outcome == .testsFailed)
    #expect(report.failuresOutsideTests == 1)
  }

  @Test(
    "What go-ios knows about the tests of Swift Testing has to fit",
    arguments: [
      [test("a()", "failed")], [test("Inner", "failed")], [test("a()", "new")],
      [test("b()", "stalled")], [test("a()", "passed"), test("a()", "failed")],
    ])
  func contradiction(tests: [String]) {
    let (conclusion, _) = Self.readSwiftTesting(Self.passedRun, goIOS: tests)
    #expect(conclusion.outcome == .infrastructureError)
    #expect(conclusion.reason?.contains("do not match the output of Swift Testing") == true)
  }

  @Test("Another failed test does not explain a failure that only go-ios knows")
  func otherFailure() {
    let lines = """
      ◇ Test a() started.
      ✘ Test a() failed after 0.5 seconds with 1 issue.
      ◇ Test b() started.
      ✔ Test b() passed after 0.5 seconds.
      ✘ Test run with 2 tests in 0 suites failed after 0.5 seconds with 1 issue.
      """
    #expect(
      Self.readSwiftTesting(lines, goIOS: [Self.test("a()", "failed")]).0.outcome == .testsFailed)
    #expect(
      Self.readSwiftTesting(lines, goIOS: [Self.test("b()", "failed")]).0.outcome
        == .infrastructureError)
  }

  @Test("A test of Swift Testing does not take the place of a missing one of XCTest")
  func missingXCTest() {
    // The second one has a display name in the output.
    for name in ["a()", "b()"] {
      let (conclusion, _) = Self.readSwiftTesting(
        Self.passedRun, goIOS: [Self.test(name, "passed")], executed: 2)
      #expect(conclusion.outcome == .infrastructureError)
    }
  }

  @Test("Without a single test of Swift Testing, the result is unclear")
  func noSwiftTest() {
    let (conclusion, _) = Self.readSwiftTesting(
      "✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.")
    #expect(conclusion.outcome == .infrastructureError)
    #expect(conclusion.reason?.contains("none of these tests ran") == true)
  }

  @Test("After a crash, it has to be clear which test was running")
  func crashInSwiftTesting() {
    func read(_ lines: String, staysConnected: Bool = true) -> (JobConclusion, TestReport) {
      Self.readSwiftTesting(lines, log: Self.lostConnection, staysConnected: staysConnected)
    }
    let crash = read("◇ Test a() started.")
    #expect(crash.0.outcome == .testsFailed)
    #expect(crash.1.cases.last?.status == .crashed)
    #expect(read("◇ Test a() started.", staysConnected: false).0.outcome == .infrastructureError)
    #expect(read("◇ Test a() started.\n◇ Test b() started.").0.outcome == .infrastructureError)
    #expect(read("◇ Suite A started.").0.outcome == .infrastructureError)
    let contradiction = """
      ◇ Test a() started.
      ✘ Test a() recorded an issue at A.swift:1:2: b
      ✔ Test a() passed after 0.5 seconds.
      ◇ Test b() started.
      """
    #expect(read(contradiction).0.outcome == .infrastructureError)
  }
}
