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

  static func read(
    _ output: String, _ log: String = log, exitCode: Int32 = 0
  ) -> GoIOSTestOutput.Reading {
    GoIOSTestOutput(
      exitCode: exitCode, standardOutput: Data(output.utf8), log: Data(log.utf8), udid: udid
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
        Self.test("testExpected", "expected failure")))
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
    for (tests, outcome, reason) in [
      ([passed], JobOutcome.passed, nil),
      ([passed, Self.test("a", "skipped")], .passed, nil),
      ([Self.test("a", "expected failure")], .passed, nil),
      ([Self.test("a", "skipped")], .infrastructureError, "Every test was skipped"),
      ([], .infrastructureError, "No test ran"),
      (
        [passed, Self.test("a", "stalled")], .infrastructureError,
        "A test stopped responding, so its result is not known"
      ),
      (
        [passed, Self.test("a", "new")], .infrastructureError,
        "go-ios reported a test without a known result"
      ),
      (
        [passed, Self.test("a", "")], .infrastructureError,
        "go-ios reported a test without a known result"
      ),
    ] {
      let output = Self.suites().replacing("[]}]", with: "[\(tests.joined(separator: ","))]}]")
      #expect(
        Self.read(output).conclusion(staysConnected: true).0
          == JobConclusion(outcome, reason: reason))
    }
  }

  @Test("A lost connection is a crash only if the iPhone stayed connected")
  func lostConnection() {
    let reading = Self.read(
      Self.suites(Self.test("testPasses", "passed"), Self.test("testCrashes", "")),
      Self.lostConnection)
    let (crash, crashReport) = reading.conclusion(staysConnected: true)
    #expect(crash.outcome == .testsFailed)
    #expect(crash.reason != nil)
    #expect(crashReport.cases.map(\.status) == [.passed, .crashed])
    // go-ios has two connections. Either one can end first.
    let other = Self.read(
      Self.suites(Self.test("testCrashes", "")),
      Self.lostConnection.replacing("conn1", with: "conn2"))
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
      let (conclusion, _) = Self.read(tests, Self.lostConnection).conclusion(staysConnected: true)
      #expect(
        conclusion
          == JobConclusion(
            .infrastructureError,
            reason: "The connection to the iPhone ended while no test was running"))
    }
  }

  @Test("A report that go-ios ignored could be a failure, so the run cannot pass")
  func ignoredReport() {
    for method in ["\"_XCT_testSuiteWithIdentifier:didRecordIssue:\"", "null", "1"] {
      let record = #"{"level":"INFO","msg":"device called local method","sel":\#(method)}"#
      let (conclusion, _) = Self.read(Self.suites(Self.test("a", "passed")), Self.log + record)
        .conclusion(staysConnected: true)
      #expect(conclusion.outcome == .infrastructureError)
      #expect(conclusion.reason?.hasPrefix("go-ios ignored a report of the tests: ") == true)
    }
  }

  @Test("Nothing that looks wrong counts as passed, but its results are kept")
  func unusable() {
    let passed = Self.suites(Self.test("a", "passed"))
    let error = """
      {"level":"INFO","msg":"Failed running Xctest","error":"cannot initiate a session with \
      \(Self.udid): Timed out\\ngoroutine 50 [running]:"}
      """
    let attachment = """
      {"level":"INFO","msg":"Failed running Xctest","error":"Unarchive: interface conversion: \
      interface {} is string, not map[string]interface {}\\ngoroutine 50 [running]:"}
      """
    for (output, log, exitCode, reason) in [
      (passed, Self.log, 2, "go-ios ended with exit code 2"),
      (
        "", Self.log + #"{"level":"ERROR","msg":"Device not found: \#(Self.udid)","err":"text"}"#,
        1,
        "go-ios reported an error: Device not found: <iPhone>: text"
      ),
      (
        passed,
        Self.log + #"{"level":"INFO","msg":"device called local method","sel":"\#(Self.udid)"}"#,
        0, "go-ios ignored a report of the tests: <iPhone>"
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
        passed, Self.log + attachment, 0,
        "go-ios could not read a report of the tests, such as an attachment or a failure"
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
      let (conclusion, report) = Self.read(output, log, exitCode: Int32(exitCode))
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
        Self.test("b", "failed", message: long, file: "not a URL")))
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
    guard case .unusable(_, let report) = Self.read(output) else {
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
      let (conclusion, _) = Self.read(Self.suites(), Self.log + record)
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
    #expect(Self.read(output).conclusion(staysConnected: true).0.outcome == .passed)
  }

  @Test("The identifier of the iPhone is hidden in every form")
  func identifier() {
    for form in [Self.udid, Self.udid.lowercased(), Self.udid.filter { $0 != "-" }] {
      #expect(
        "a \(form)\u{301} b\(form)".hidingIdentifier(Self.udid) == "a <iPhone>\u{301} b<iPhone>")
    }
    #expect("é text".hidingIdentifier("") == "é text")
  }
}
