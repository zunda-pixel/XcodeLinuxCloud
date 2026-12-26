import Foundation
import XcodeLinuxCloudCore

/// The results that Swift Testing prints, which XCTest starts after its own tests (issue #51).
///
/// go-ios leaves out functions that belong to no suite, so only this output is complete. Its format
/// comes from `Event.HumanReadableOutputRecorder` in the public source of Swift Testing. A test could
/// print the same lines, but only to fool its own author. Every number at the end has to fit to the
/// lines before it, so another format leads to a problem and never to a wrong result.
struct SwiftTestingOutput: Hashable {
  /// In the order in which they ended. A function with arguments is one case.
  private(set) var cases: [TestReport.Case] = []
  /// The tests that have started and not ended.
  private(set) var running: [TestReport.Case] = []
  /// What Swift Testing says at the end. `nil` if the run did not come to its end.
  private(set) var summary: Summary?
  /// Lines that make no sense, such as the end of a test that never started.
  private(set) var isContradictory = false

  struct Summary: Hashable {
    let tests: Int
    let suites: Int
    let hasFailed: Bool
    /// Without warnings and known issues.
    let errors: Int
  }

  private var openSuites: [String] = []
  private var suiteCount = 0
  private var errorCount = 0
  /// Whether the next detail belongs to the last failure.
  private var takesDetails = false

  private static let symbols: [Character] = ["◇", "✔", "✘", "➜", "━", "⚠︎", "↳", "⎙", "±"]

  /// - Parameters:
  ///   - lines: What the tests printed, see ``relevantLines(in:)``.
  ///   - module: Stands for the suite of a function that belongs to none.
  /// - Returns: `nil` if Swift Testing did not start.
  init?(_ lines: some Sequence<String>, module: String) {
    var hasStarted = false
    for line in lines {
      guard let text = Self.message(in: line, running: running.map(\.methodName)) else { continue }
      if text == Self.startMessage {
        // Only one run belongs to a job.
        if hasStarted { isContradictory = true }
        hasStarted = true
      } else if hasStarted {
        read(text, isDetail: line.contains("↳"), module: module)
      }
    }
    guard hasStarted else { return nil }
  }

  /// Whether every test has a result, and all numbers agree.
  var isComplete: Bool {
    guard let summary else { return false }
    return !isContradictory && running.isEmpty && openSuites.isEmpty
      && cases.count == summary.tests && suiteCount == summary.suites
      && summary.hasFailed == (summary.errors > 0) && errorCount <= summary.errors
      && cases.contains { $0.status == .failed } == (errorCount > 0)
  }

  /// Problems that belong to no test, such as one that a task records after the end of its test.
  var errorsOutsideTests: Int { (summary?.errors ?? 0) - errorCount }

  // MARK: Lines

  /// The message without its symbol.
  ///
  /// XCTest puts a marker and invisible characters before it. A test can also have printed something
  /// without a line break. Then the end of a line counts only if it is the end of a test that runs, or
  /// if a wrong one would change the numbers.
  private static func message(in line: String, running: [String]) -> String? {
    var rest = line[...]
    while true {
      if rest.hasPrefix(barrier) {
        rest = rest.dropFirst(barrier.count)
      } else if rest.first == "\u{200B}" {
        rest = rest.dropFirst()
      } else {
        break
      }
    }
    if let first = rest.first, symbols.contains(first), rest.dropFirst().first == " " {
      return String(rest.dropFirst(2))
    }
    if let match = rest.firstMatch(of: /➜ (?<text>Test .+ skipped(?:\.|: ".*"))$/) {
      return String(match.text)
    }
    if let match = rest.firstMatch(of: /◇ (?<text>(?:Test|Suite) .+ started\.)$/) {
      return String(match.text)
    }
    for name in running {
      for symbol in ["✔", "✘", "━", "➜"] {
        guard let range = rest.range(of: "\(symbol) Test \(name) ", options: .backwards) else {
          continue
        }
        let text = String(rest[range.lowerBound...].dropFirst(2))
        if ending(of: text, "Test \(name)") != nil { return text }
      }
    }
    return nil
  }

  private static let barrier = "XCTestOutputBarrier"
  private static let startMessage = "Test run started."

  private mutating func read(_ text: String, isDetail: Bool, module: String) {
    if isDetail {
      if takesDetails, let last = running.indices.last {
        running[last].failure?.message += "\n" + text
        running[last].failure?.message.bound(to: 10_000)
      }
      return
    }
    takesDetails = false
    // Nothing follows the summary.
    guard summary == nil else {
      isContradictory = true
      return
    }
    if let summary = Self.summary(text) {
      self.summary = summary
    } else if text.hasPrefix("Suite ") {
      readSuite(text)
    } else if text.hasPrefix("Test case passing ") || text.hasPrefix("Attached ") {
      return
    } else if text.hasPrefix("Test ") {
      readTest(text, module: module)
    }
  }

  private mutating func readSuite(_ text: String) {
    if let name = text.between("Suite ", " started.") {
      openSuites.append(name)
      suiteCount += 1
    } else if let index = openSuites.lastIndex(where: {
      Self.ending(of: text, "Suite \($0)") != nil
    }) {
      openSuites.remove(at: index)
    } else if text.contains(" skipped") {
      suiteCount += 1
    } else if !text.contains(" recorded ") {
      isContradictory = true
    }
  }

  private mutating func readTest(_ text: String, module: String) {
    if let name = text.between("Test ", " started.") {
      // Tests of XCTest run one after another, and so do these here. Otherwise the innermost open
      // suite could be the one of another test.
      let suite =
        openSuites.isEmpty || !running.isEmpty ? module : openSuites.joined(separator: "/")
      running.append(
        .init(
          className: suite.bounded(to: 1000), methodName: name, status: .unknown(""), seconds: 0))
      return
    }
    for (index, test) in running.enumerated().reversed() {
      let name = "Test \(test.methodName)"
      if let ending = Self.ending(of: text, name) {
        var test = running.remove(at: index)
        test.methodName.bound(to: 1000)
        test.status = ending.status
        test.seconds = ending.seconds
        errorCount += ending.errors
        // Every failed test has a failure. Otherwise the user would not know why it failed.
        if ending.status != .failed {
          test.failure = nil
        } else if test.failure == nil {
          test.failure = .init(message: "The output of the tests contains the reason")
        }
        cases.append(test)
        return
      }
      if text.hasPrefix(name + " recorded ") {
        readIssue(String(text.dropFirst(name.count + " recorded ".count)), of: index)
        return
      }
    }
    if let match = text.firstMatch(of: /^Test (.+?) skipped(?:\.|: ".*)$/) {
      let suite = openSuites.isEmpty ? module : openSuites.joined(separator: "/")
      cases.append(
        .init(
          className: suite.bounded(to: 1000), methodName: String(match.1).bounded(to: 1000),
          status: .skipped, seconds: 0))
    } else if !text.contains(" recorded ") {
      // An issue can also belong to no test, or to one that has ended. The summary counts it.
      isContradictory = true
    }
  }

  /// Keeps the first issue. The others are in the output of the tests.
  private mutating func readIssue(_ text: String, of index: Int) {
    guard text.hasPrefix("an issue"), running[index].failure == nil else { return }
    if let match = text.firstMatch(of: /^an issue(?: with .*?)? at ([^:]+):(\d+):\d+: (.*)$/) {
      running[index].failure = .init(
        message: String(match.3).bounded(to: 10_000), file: String(match.1).bounded(to: 4000),
        line: Int(match.2))
    } else {
      running[index].failure = .init(message: text.bounded(to: 10_000))
    }
    // Only the last test can get them.
    takesDetails = index == running.indices.last
  }

  // MARK: Endings

  private struct Ending {
    let status: TestReport.Status
    let seconds: Double
    let errors: Int
  }

  /// Reads a text such as `Test name passed after 0.1 seconds with 1 known issue.`
  private static func ending(of text: String, _ name: String) -> Ending? {
    guard text.hasPrefix(name + " "),
      let match = text.dropFirst(name.count).wholeMatch(
        of: /(?: with \d+ test cases?)? (passed|failed|was cancelled) after ([0-9.]+) seconds(.*)/)
    else { return nil }
    let seconds = Double(match.2) ?? 0
    switch match.1 {
    case "was cancelled": return Ending(status: .skipped, seconds: seconds, errors: 0)
    case "failed":
      guard let issues = Issues(match.3), issues.errors > 0 else { return nil }
      return Ending(status: .failed, seconds: seconds, errors: issues.errors)
    default:
      guard let issues = Issues(match.3), issues.errors == 0 else { return nil }
      return Ending(
        status: issues.known > 0 ? .expectedFailure : .passed, seconds: seconds, errors: 0)
    }
  }

  private static func summary(_ text: String) -> Summary? {
    guard
      let match = text.wholeMatch(
        of: /Test run with (\d+) tests? in (\d+) suites? (passed|failed) after [0-9.]+ seconds(.*)/),
      let tests = Int(match.1), let suites = Int(match.2), let issues = Issues(match.4)
    else { return nil }
    return Summary(
      tests: tests, suites: suites, hasFailed: match.3 == "failed", errors: issues.errors)
  }

  /// The end of a line, such as ` with 10 issues (including 1 warning and 1 known issue).`
  private struct Issues {
    let errors: Int
    let known: Int

    init?(_ text: Substring) {
      let pattern =
        /(?: with (?:(\d+) issues?(?: \(including (?:(\d+) warnings?)?(?: and )?(?:(\d+) known issues?)?\))?|(?:(\d+) warnings?)?(?: and )?(?:(\d+) known issues?)?))?\./
      guard let match = text.wholeMatch(of: pattern) else { return nil }
      func number(_ text: Substring??) -> Int { (text ?? nil).flatMap { Int($0) } ?? 0 }
      known = number(match.3) + number(match.5)
      errors = max(0, number(match.1) - number(match.2) - number(match.3))
    }
  }
}

extension SwiftTestingOutput {
  /// The lines that can belong to Swift Testing. The whole output can be far too long to keep it.
  ///
  /// - Returns: The lines, and the place in the file where Swift Testing starts.
  static func relevantLines(in file: FileHandle) throws -> (lines: [String], start: UInt64?) {
    let startMark = Data("\(symbols[0]) \(startMessage)".utf8)
    var start: UInt64?
    var offset: UInt64 = 0
    let marks = symbols.map { Data(String($0).utf8) }
    var lines: [String] = []
    var rest = Data()
    while let part = try file.read(upToCount: 1 << 20), !part.isEmpty {
      rest += part
      let end = rest.lastIndex(of: UInt8(ascii: "\n")).map { $0 + 1 } ?? rest.startIndex
      for line in rest[..<end].split(separator: UInt8(ascii: "\n"))
      where line.count < 1 << 16 && marks.contains(where: { line.range(of: $0) != nil }) {
        if start == nil, line.range(of: startMark) != nil {
          start = offset + UInt64(line.startIndex - rest.startIndex)
        }
        // The iPhone ends its lines with both characters.
        let text = line.last == UInt8(ascii: "\r") ? line.dropLast() : line
        lines.append(String(decoding: text, as: UTF8.self))
      }
      offset += UInt64(end - rest.startIndex)
      rest = Data(rest[end...])
      // No message is that long.
      if rest.count > 1 << 20 {
        offset += UInt64(rest.count)
        rest = Data()
      }
    }
    return (lines, start)
  }
}

extension String {
  fileprivate func between(_ prefix: String, _ suffix: String) -> String? {
    guard hasPrefix(prefix), hasSuffix(suffix), count > prefix.count + suffix.count else {
      return nil
    }
    return String(dropFirst(prefix.count).dropLast(suffix.count))
  }

  fileprivate mutating func bound(to length: Int) { self = bounded(to: length) }
}
