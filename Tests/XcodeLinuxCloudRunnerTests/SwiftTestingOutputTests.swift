import Foundation
import Testing
import XcodeLinuxCloudCore

@testable import XcodeLinuxCloudRunner

@Suite("Results of Swift Testing")
struct SwiftTestingOutputTests {
  private func read(_ log: String) throws -> SwiftTestingOutput? {
    let url = FileManager.default.temporaryDirectory.appending(path: "log-\(UUID())")
    try Data(log.utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let file = try FileHandle(forReadingFrom: url)
    return SwiftTestingOutput(
      try SwiftTestingOutput.relevantLines(in: file).lines, module: "Module")
  }

  @Test(
    "Every test of a run on an iPhone has the result that Xcode shows", arguments: ["\n", "\r\n"])
  func sample(lineEnding: String) throws {
    let log = SwiftTestingLog.sample.split(separator: "\n", omittingEmptySubsequences: false)
      .joined(separator: lineEnding)
    let output = try #require(try read(log))
    #expect(output.isComplete)
    #expect(output.errorsOutsideTests == 0)
    let results = output.cases.map { "\($0.className)|\($0.methodName)|\($0.status)" }
    #expect(
      results == [
        "Module|freePasses()|passed", "Module|\"Free with a name\"|failed",
        "Basics|passes()|passed", "Basics|fails()|failed",
        "Basics|\"Named \"quoted\" passed after 1.0 seconds.\"|passed",
        "Basics|disabled()|skipped", "Basics|disabledWithoutReason()|skipped",
        "Basics|parameters(value:)|failed", "Basics|knownIssue()|expectedFailure",
        "Basics|warning()|passed", "Basics|twoIssues()|failed", "Basics|throwsError()|failed",
        "Basics|requires()|failed", "Basics|sleeps()|passed", "Basics|prints()|passed",
        "Basics|attaches()|passed", "Basics|cancels()|skipped", "Outer|same()|passed",
        "Outer/Inner|same()|failed", "\"Named suite\"|first()|passed",
        "\"Named suite\"|second()|passed", "Module|never()|skipped", "OnDemand|crashes()|skipped",
        "OnDemand|slow()|skipped",
      ])
    #expect(
      output.cases[3].failure
        == .init(
          message: """
            Expectation failed: [1, 2].count == 3
            [1, 2].count == 3 → false
              [1, 2].count → 2
            """, file: "SwiftSampleTests.swift", line: 12))
    #expect(output.cases[7].failure?.message.hasPrefix("Expectation failed: value < 3") == true)
    #expect(output.cases[13].seconds > 1)
    #expect(output.cases.allSatisfy { ($0.status == .failed) == ($0.failure != nil) })
  }

  @Test("A missing or changed line makes the result unclear")
  func damaged() throws {
    let lines = SwiftTestingLog.sample.split(separator: "\n", omittingEmptySubsequences: false)
    var checked = 0
    for (index, line) in lines.enumerated()
    where ["passed after", "failed after", "skipped", "cancelled after", " started."].contains(
      where: { line.contains($0) })
      && !["Test case", "fake()", "run started"].contains(where: { line.contains($0) })
    {
      var copy = lines
      copy.remove(at: index)
      #expect(try read(copy.joined(separator: "\n"))?.isComplete == false, "\(line)")
      checked += 1
    }
    #expect(checked > 50)
    for (old, new) in [
      ("with 24 tests", "with 25 tests"), ("in 6 suites", "in 7 suites"),
      (
        "✘ Test run with 24 tests in 6 suites failed", "✔ Test run with 24 tests in 6 suites passed"
      ),
      (
        "✘ Test fails() failed after 0.001 seconds with 1 issue.",
        "✔ Test fails() passed after 0.1 seconds."
      ),
      ("◇ Test run started.", "◇ Test run started.\n◇ Test run started."),
    ] {
      let log = SwiftTestingLog.sample.replacing(old, with: new)
      #expect(log != SwiftTestingLog.sample)
      let output = try #require(try read(log))
      #expect(!output.isComplete || output.errorsOutsideTests > 0, "\(new)")
    }
    #expect(try read("Test run with 1 test in 0 suites passed after 0.1 seconds.") == nil)
  }

  @Test("Text of a test without a line break does not hide the end of the test")
  func unfinishedLine() throws {
    let output = try #require(
      try read(
        """
        ◇ Test run started.
        ◇ Test a() started.
        XCTestOutputBarrier50 %✔ Test other() passed after 1 seconds.✔ Test a() passed after 0.5 seconds.
        ✔ Test run with 1 test in 0 suites passed after 0.5 seconds.

        """))
    #expect(output.isComplete)
    #expect(output.cases.map(\.methodName) == ["a()"])
  }

  @Test("After a crash, the running test is known")
  func crash() throws {
    let log = SwiftTestingLog.sample
    let end = try #require(log.range(of: "✔ Test sleeps() passed"))
    let output = try #require(try read(String(log[..<end.lowerBound])))
    #expect(!output.isComplete)
    #expect(output.summary == nil)
    #expect(output.running.map(\.methodName) == ["sleeps()"])
    #expect(output.running.map(\.className) == ["Basics"])
  }

  @Test(
    "Every kind of count at the end of a line is understood",
    arguments: [
      (".", 0, false), (" with 1 warning.", 0, false), (" with 2 known issues.", 0, false),
      (" with 1 warning and 1 known issue.", 0, false), (" with 1 issue.", 1, true),
      (" with 3 issues (including 1 warning).", 2, true),
      (" with 3 issues (including 2 known issues).", 1, true),
      (" with 9 issues (including 2 warnings and 3 known issues).", 4, true),
    ])
  func counts(ending: String, errors: Int, hasFailed: Bool) throws {
    let word = hasFailed ? "failed" : "passed"
    let output = try #require(
      try read(
        """
        ◇ Test run started.
        ◇ Test a() started.
        ✔ Test a() \(word) after 0.5 seconds\(ending)
        ✔ Test run with 1 test in 0 suites \(word) after 0.5 seconds\(ending)

        """))
    #expect(output.isComplete)
    #expect(output.summary?.errors == errors)
    #expect(output.errorsOutsideTests == 0)
  }

  @Test("An issue that belongs to no test is counted")
  func issueOutsideTests() throws {
    let output = try #require(
      try read(
        """
        ◇ Test run started.
        ◇ Test a() started.
        ✔ Test a() passed after 0.5 seconds.
        ✘ Test «unknown» recorded an issue at A.swift:1:2: Issue recorded
        ✘ Test run with 1 test in 0 suites failed after 0.5 seconds with 1 issue.

        """))
    #expect(output.errorsOutsideTests == 1)
    #expect(output.isComplete)
  }
}
