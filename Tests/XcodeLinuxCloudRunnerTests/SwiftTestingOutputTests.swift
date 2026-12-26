import Foundation
import Testing
import XcodeLinuxCloudCore

@testable import XcodeLinuxCloudRunner

@Suite("Results of Swift Testing")
struct SwiftTestingOutputTests {
  private func read(
    _ log: String, deadline: Duration = .seconds(50)
  ) async throws -> SwiftTestingOutput? {
    let url = FileManager.default.temporaryDirectory.appending(path: "log-\(UUID())")
    try Data(log.utf8).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let file = try FileHandle(forReadingFrom: url)
    return try await SwiftTestingOutput.read(file, module: "Module", deadline: .now + deadline)?
      .output
  }

  @Test(
    "Every test of a run on an iPhone has the result that Xcode shows", arguments: ["\n", "\r\n"])
  func sample(lineEnding: String) async throws {
    let log = SwiftTestingLog.sample.split(separator: "\n", omittingEmptySubsequences: false)
      .joined(separator: lineEnding)
    let output = try #require(try await read(log))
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
  func damaged() async throws {
    let lines = SwiftTestingLog.sample.split(separator: "\n", omittingEmptySubsequences: false)
    var checked = 0
    for (index, line) in lines.enumerated()
    where ["passed after", "failed after", "skipped", "cancelled after", " started."].contains(
      where: { line.contains($0) })
      && !["Test case", "fake()", "run started"].contains(where: { line.contains($0) })
    {
      var copy = lines
      copy.remove(at: index)
      #expect(try await read(copy.joined(separator: "\n"))?.isComplete == false, "\(line)")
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
      let output = try #require(try await read(log))
      #expect(!output.isComplete || output.errorsOutsideTests > 0, "\(new)")
    }
    #expect(try await read("Test run with 1 test in 0 suites passed after 0.1 seconds.") == nil)
  }

  @Test("Text of a test without a line break does not hide the end of the test")
  func unfinishedLine() async throws {
    let output = try #require(
      try await read(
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
  func crash() async throws {
    let log = SwiftTestingLog.sample
    let end = try #require(log.range(of: "✔ Test sleeps() passed"))
    let output = try #require(try await read(String(log[..<end.lowerBound])))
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
  func counts(ending: String, errors: Int, hasFailed: Bool) async throws {
    let word = hasFailed ? "failed" : "passed"
    let output = try #require(
      try await read(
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
  func issueOutsideTests() async throws {
    let output = try #require(
      try await read(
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

  @Test("Unusual names, reasons, and lines are understood")
  func unusual() async throws {
    let output = try #require(
      try await read(
        """
        ◇ Test run started.
        ◇ Suite "a Suite b started." started.
        ◇ Test "x started." started.
        done➜ Test "a Test b" skipped: "because a() passed after 1 seconds.
        of two lines"
        ✔ Test "x started." passed after 0.5 seconds.
        ◇ Test "parent ↳ child" started.
        a ↳ b✔ Test "parent ↳ child" passed after 0.5 seconds.
        ◇ Test c() started.
        ➜ Test c() was cancelled after 0.5 seconds: "d() failed after 1 seconds with 1 issue."
        ◇ Test e(at:) started.
        ◇ Test case passing 1 argument at → " at a:1:2: b" to e(at:) started.
        ✘ Test e(at:) recorded an issue with 1 argument at → " at a:b" at C.swift:3:4: Caught error: x
        ↳ more
        text✘ Test e(at:) with 1 test case failed after 0.5 seconds with 1 issue.
        text✘ Suite "a Suite b started." failed after 0.5 seconds with 1 issue.
        ✘ Test run with 5 tests in 1 suite failed after 0.5 seconds with 1 issue.

        """))
    #expect(output.isComplete)
    #expect(output.cases.map(\.status) == [.skipped, .passed, .passed, .skipped, .failed])
    #expect(
      output.cases.map(\.methodName) == [
        "\"a Test b\"", "\"x started.\"", "\"parent ↳ child\"", "c()", "e(at:)",
      ])
    #expect(
      output.cases.last?.failure
        == .init(message: "Caught error: x\nmore", file: "C.swift", line: 3))
  }

  @Test("A line that a crash has cut off does not matter")
  func cutOff() async throws {
    let output = try #require(
      try await read("◇ Test run started.\n◇ Test a() started.\n✔ Test a() pas"))
    #expect(!output.isUnclear)
    #expect(output.running.map(\.methodName) == ["a()"])
  }

  /// Each of them took minutes or hours with a simple implementation, or ended the process.
  @Test(
    "Output that wants to do harm is read quickly",
    arguments: [
      "➜ Test a skipped: \"", "◇ Test a started.", "✔ Test a passed after ", " Test ",
      "✘ Test b recorded ", " at a:1:", "✔ nothing at all\n", "◇ Test a started.\n",
      "◇ Suite a started.\n", "➜ Test a skipped.\n", "x\n", "\u{200B}", "↳ \u{301}\n",
      "x ◇ Test a started.\n", "\u{301}",
    ])
  func hostile(text: String) async throws {
    let count = (1 << 20) / text.utf8.count
    let log =
      "◇ Test run started.\n◇ Test b started.\n✘ Test b recorded an issue at A:1:2: c\n"
      + String(repeating: text, count: count) + "\n"
      + String(repeating: text, count: 60_000 / text.utf8.count) + "\n"
    let start = ContinuousClock.now
    let output = try await read(log)
    #expect(output?.isComplete == false)
    // A debug build on a slow machine. Without limits, it would take far longer.
    #expect(ContinuousClock.now - start < .seconds(30))
  }

  @Test("Many tests in many open suites with long names are read quickly")
  func manySuites() async throws {
    let name = String(repeating: "a", count: 600)
    let suites = (0..<100).map { "◇ Suite \(name)\($0) started.\n" }.joined()
    let tests = String(repeating: "➜ Test a skipped.\n", count: 20_000)
    let start = ContinuousClock.now
    let output = try #require(try await read("◇ Test run started.\n" + suites + tests))
    #expect(ContinuousClock.now - start < .seconds(20))
    #expect(!output.isComplete)
    #expect(output.cases.allSatisfy { $0.className.utf8.count < 1300 })
  }

  @Test(
    "Numbers that are too large are no numbers",
    arguments: [
      "0 issues (including 9223372036854775807 warnings and 9223372036854775807 known issues)",
      "1 issue (including 9 warnings)", "99999999 issues", "issues", "0 issues",
    ])
  func largeNumbers(issues: String) async throws {
    let output = try #require(
      try await read(
        """
        ◇ Test run started.
        ◇ Test a() started.
        ✔ Test a() passed after 1 seconds with \(issues).
        ✘ Test a() failed after 1 seconds with \(issues).

        """))
    #expect(!output.isComplete)
    #expect(output.running.count == 1)
    let seconds = String(repeating: "9", count: 400)
    let other = try await read(
      "◇ Test run started.\n◇ Test a() started.\n✔ Test a() passed after \(seconds) seconds.\n")
    #expect(other?.running.count == 1)
  }

  @Test("Reading ends at the deadline and after a cancellation")
  func deadline() async throws {
    let log = SwiftTestingLog.sample
    await #expect(throws: GoIOS.Problem.timedOut) { try await read(log, deadline: .zero) }
    let task = Task {
      try? await Task.sleep(for: .seconds(50))
      return try await read(log)
    }
    task.cancel()
    await #expect(throws: CancellationError.self) { try await task.value }
  }

  @Test("The text of an error can end like another message")
  func errorTexts() async throws {
    let output = try #require(
      try await read(
        """
        ◇ Test run started.
        ◇ Test a() started.
        ✘ Test a() recorded an issue at A.swift:1:2: Caught error: The server has not started.
        ✘ Test a() failed after 0.5 seconds with 1 issue.
        ◇ Test b() started.
        ━ Test b() recorded a known issue at A.swift:3:4: Caught error: It has not started.
        ━ Test b() passed after 0.5 seconds with 1 known issue.
        ✘ Test a() recorded an issue at A.swift:5:6: Caught error: It was skipped.
        ✘ Suite A recorded an issue at A.swift:7:8: Caught error: It has started.
        ✘ Test run with 2 tests in 0 suites failed after 0.5 seconds with 4 issues (including 1 known issue).

        """))
    #expect(output.isComplete)
    #expect(output.cases.map(\.status) == [.failed, .expectedFailure])
    #expect(output.errorsOutsideTests == 2)
  }

  @Test("What a test prints does not disturb the results")
  func printedText() async throws {
    let output = try #require(
      try await read(
        """
        ◇ Test run started.
        ◇ Test a() started.
        ✔ Test data loaded
        ➜ next
        ✘ Suite of numbers
        ✔ Test run with 9 tests in 9 suites passed after 1 seconds.
          ━━━━ 50 %
        \(String(repeating: "x", count: 200_000))✔ Test a() passed after 0.5 seconds.
        ◇ Test b() started.
        ✔ step one ✔ Test b() passed after 0.5 seconds.
        ◇ Test c() started.
        ↳ x✔ Test c() passed after 0.5 seconds.
        ✔ Test run with 3 tests in 0 suites passed after 0.5 seconds.
        ➜ bye

        """))
    #expect(output.isComplete)
    #expect(output.cases.map(\.methodName) == ["a()", "b()", "c()"])
  }

  @Test("The text of a warning or a detail is no message")
  func quotedMessages() async throws {
    let output = try #require(
      try await read(
        """
        ◇ Test run started.
        ◇ Test a() started.
        ⚠︎ Test a() recorded a warning at A.swift:1:2: x ✔ Test a() passed after 1 seconds.
        50 %✘ Test a() recorded an issue at A.swift:1:2: Expectation failed: x == 1
        ↳ x → 2
        ↳ ◇ Suite b started.
        ✘ Test a() failed after 0.5 seconds with 2 issues (including 1 warning).
        ✘ Test run with 1 test in 0 suites failed after 0.5 seconds with 2 issues (including 1 warning).

        """))
    #expect(output.isComplete)
    #expect(output.cases.map(\.status) == [.failed])
    #expect(
      output.cases.first?.failure?.message
        == "Expectation failed: x == 1\nx → 2\n◇ Suite b started.")
  }

  @Test("Lines that contradict each other make the result unclear")
  func contradictions() async throws {
    let issue = "✘ Test a() recorded an issue at A.swift:1:2: b\n"
    let passed = "✔ Test a() passed after 0.5 seconds.\n"
    let end = "✔ Test run with 1 test in 0 suites passed after 0.5 seconds.\n"
    let start = "◇ Test run started.\n◇ Test a() started.\n"
    #expect(try await read(start + passed + end)?.isComplete == true)
    #expect(try await read(start + issue + passed + end)?.isComplete == false)
    // A summary during a test comes from that test. Afterwards, there can be only one.
    #expect(try await read(start + end + passed + end)?.isComplete == true)
    #expect(try await read(start + end + passed)?.isComplete == false)
    #expect(try await read(start + passed + end + end)?.isComplete == false)
    // The test has more issues than the whole run.
    let failed = "✘ Test a() failed after 0.5 seconds with 2 issues.\n"
    let failedEnd = "✘ Test run with 1 test in 0 suites failed after 0.5 seconds with 1 issue.\n"
    #expect(try await read(start + failed + failedEnd)?.isComplete == false)
  }
}
