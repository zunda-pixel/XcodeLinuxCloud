import Foundation
import XcodeLinuxCloudCore

/// The results that Swift Testing prints, which XCTest starts after its own tests (issue #51).
///
/// go-ios leaves out functions that belong to no suite, so only this output is complete. Its format
/// comes from `Event.HumanReadableOutputRecorder` in the public source of Swift Testing. A test could
/// print the same lines, but only to fool its own author. Every number at the end has to fit to the
/// lines before it, so another format leads to a problem and never to a wrong result.
///
/// The output is untrusted. This works on bytes, looks at each of them only a few times, and has
/// limits for everything that it keeps. A regular expression could take hours for a single line.
struct SwiftTestingOutput: Hashable {
  /// In the order in which they ended. A function with arguments is one case.
  private(set) var cases: [TestReport.Case] = []
  /// The tests that have started and not ended.
  private(set) var running: [TestReport.Case] = []
  /// What Swift Testing says at the end. `nil` if the run did not come to its end.
  private(set) var summary: Summary?
  /// Lines that make no sense, such as the end of a test that never started, or far too many of them.
  private(set) var isUnclear = false

  struct Summary: Hashable {
    let tests: Int
    let suites: Int
    let hasFailed: Bool
    /// Without warnings and known issues.
    let errors: Int
  }

  /// Stands for the suite of a function that belongs to none.
  private let module: String
  private var openSuites: [Bytes] = []
  /// The names of ``running``, before anything shortened them.
  private var runningNames: [Bytes] = []
  private var suiteCount = 0
  private var errorCount = 0
  /// How much text the cases contain.
  private var size = 0
  /// The test that gets the next details of a failure.
  private var detailed: Int?

  fileprivate typealias Bytes = ArraySlice<UInt8>

  init(module: String) { self.module = module }

  /// Whether every test has a result, and all numbers agree.
  var isComplete: Bool {
    guard let summary else { return false }
    return !isUnclear && running.isEmpty && openSuites.isEmpty && cases.count == summary.tests
      && suiteCount == summary.suites && summary.hasFailed == (summary.errors > 0)
      && errorCount <= summary.errors
      && cases.contains { $0.status == .failed } == (errorCount > 0)
  }

  /// Problems that belong to no test, such as one that a task records after the end of its test.
  var errorsOutsideTests: Int { (summary?.errors ?? 0) - errorCount }

  // MARK: Lines

  private static let maximumRunning = 200
  private static let maximumSuites = 100
  private static let maximumCases = 100_000
  private static let maximumSize = 16 << 20

  /// Reads the next line, without its end.
  mutating func read(_ line: some Sequence<UInt8>) {
    guard !isUnclear else { return }
    var line = ArraySlice(Array(line))
    if line.last == UInt8(ascii: "\r") { line.removeLast() }
    // XCTest puts a marker and invisible characters before a message.
    while line.removePrefix(Mark.barrier) || line.removePrefix(Mark.invisible) {}
    if line.removePrefix(Mark.detail) { return readDetail(line) }
    if let mark = Mark.all.first(where: { line.starts(with: $0) }) {
      detailed = nil
      if !readMessage(line.dropFirst(mark.count)) { isUnclear = true }
    } else {
      readEnd(of: line)
    }
  }

  /// A test can print something without a line break. The next message is then in the same line.
  private mutating func readEnd(of line: Bytes) {
    for (word, isTest) in [(Mark.anyTest, true), (Mark.anySuite, false)] {
      for range in line.lastRanges(of: word, limit: 5) {
        // One of the symbols has to stand before it. Each of them has three bytes here.
        let symbol = range.lowerBound - 3
        guard symbol >= line.startIndex,
          Mark.all.contains(where: { line[symbol...].starts(with: $0) })
        else { continue }
        let text = line[(range.lowerBound + 1)...]
        detailed = nil
        // The text can also come from the test. Then it only counts if it fits.
        if isTest ? readStart(text) || readEnd(text) || readSkip(text) : readSuite(text) { return }
      }
    }
  }

  private mutating func readDetail(_ text: Bytes) {
    guard let detailed, running.indices.contains(detailed),
      let message = running[detailed].failure?.message, message.utf8.count < 10_000
    else { return }
    let text = String(decoding: text.prefix(10_000), as: UTF8.self).bounded(to: 10_000)
    running[detailed].failure?.message = "\(message)\n\(text)"
  }

  /// Returns whether the message makes sense.
  private mutating func readMessage(_ text: Bytes) -> Bool {
    // Nothing follows the summary.
    guard summary == nil else { return false }
    if let summary = Self.summary(text) {
      self.summary = summary
      return true
    }
    if text.starts(with: Word.suite) { return readSuite(text) }
    guard text.starts(with: Word.test), !text.starts(with: Word.testCase) else {
      // Such as an attachment. If it matters, the numbers do not fit in the end.
      return true
    }
    return readStart(text) || readEnd(text) || readIssue(text) || readSkip(text)
  }

  private mutating func readSuite(_ text: Bytes) -> Bool {
    let text = text.dropFirst(Word.suite.count)
    if text.hasSuffix(Word.started) {
      guard openSuites.count < Self.maximumSuites else { return false }
      openSuites.append(text.dropLast(Word.started.count))
      suiteCount += 1
      return true
    }
    if let (name, _) = Self.ending(text),
      let index = openSuites.lastIndex(where: { $0.elementsEqual(name) })
    {
      openSuites.remove(at: index)
      return true
    }
    if text.hasSuffix(Word.skipped) || text.firstRange(of: Word.skippedWithReason) != nil {
      suiteCount += 1
      return true
    }
    return text.firstRange(of: Word.recorded) != nil
  }

  // MARK: Tests

  private mutating func readStart(_ text: Bytes) -> Bool {
    let name = text.dropFirst(Word.test.count)
    guard name.hasSuffix(Word.started), running.count < Self.maximumRunning else { return false }
    // The tests run one after another here. Otherwise the innermost open suite could be the one of
    // another test.
    let suite = running.isEmpty ? self.suite : module
    runningNames.append(name.dropLast(Word.started.count))
    running.append(
      .init(
        className: suite, methodName: Self.text(name.dropLast(Word.started.count), 1000),
        status: .unknown(""), seconds: 0))
    return true
  }

  private var suite: String {
    guard !openSuites.isEmpty else { return module }
    return openSuites.map { Self.text($0, 200) }.joined(separator: "/").bounded(to: 1000)
  }

  private mutating func readEnd(_ text: Bytes) -> Bool {
    let text = text.dropFirst(Word.test.count)
    var found: (index: Int, ending: Ending)?
    if let (name, ending) = Self.ending(text), let index = runningIndex(of: name) {
      found = (index, ending)
    } else {
      // The reason comes from the author of the test and can contain anything.
      for range in text.ranges(of: Word.cancelled, limit: 5) {
        guard let index = runningIndex(of: text[..<range.lowerBound]),
          let seconds = Self.seconds(at: text[range.upperBound...])
        else { continue }
        found = (index, Ending(status: .skipped, seconds: seconds, errors: 0))
        break
      }
    }
    guard let (index, ending) = found else { return false }
    var test = running.remove(at: index)
    runningNames.remove(at: index)
    test.status = ending.status
    test.seconds = ending.seconds
    errorCount += ending.errors
    if ending.status != .failed {
      test.failure = nil
    } else if test.failure == nil {
      // Otherwise the user would not know where to look.
      test.failure = .init(message: "The output of the tests contains the reason")
    }
    return append(test)
  }

  private mutating func readSkip(_ text: Bytes) -> Bool {
    let text = text.dropFirst(Word.test.count)
    let name: Bytes
    if text.hasSuffix(Word.skipped) {
      name = text.dropLast(Word.skipped.count)
    } else if let range = text.firstRange(of: Word.skippedWithReason) {
      name = text[..<range.lowerBound]
    } else {
      return false
    }
    return append(
      .init(className: suite, methodName: Self.text(name, 1000), status: .skipped, seconds: 0))
  }

  private mutating func append(_ test: TestReport.Case) -> Bool {
    size += test.className.utf8.count + test.methodName.utf8.count
    size += test.failure.map { $0.message.utf8.count + ($0.file?.utf8.count ?? 0) } ?? 0
    guard cases.count < Self.maximumCases, size < Self.maximumSize else { return false }
    cases.append(test)
    return true
  }

  private func runningIndex(of name: Bytes) -> Int? {
    runningNames.lastIndex { $0.elementsEqual(name) }
  }

  /// Keeps the first issue. The others are in the output of the tests.
  private mutating func readIssue(_ text: Bytes) -> Bool {
    let text = text.dropFirst(Word.test.count)
    for range in text.ranges(of: Word.recorded, limit: 5) {
      let rest = text[range.upperBound...]
      guard let index = runningIndex(of: text[..<range.lowerBound]) else { continue }
      guard rest.starts(with: Word.anIssue), running[index].failure == nil else { return true }
      running[index].failure = Self.failure(rest.dropFirst(Word.anIssue.count))
      detailed = index
      return true
    }
    // An issue can also belong to no test, or to one that has ended. The summary counts it.
    return text.firstRange(of: Word.recorded) != nil
  }

  // MARK: Parts of a line

  /// Reads a text such as ` with 1 argument a → 1 at File.swift:1:2: Expectation failed`.
  private static func failure(_ text: Bytes) -> TestReport.Failure {
    for range in text.ranges(of: Word.at, limit: 20) {
      var rest = text[range.upperBound...]
      guard let end = rest.firstIndex(of: UInt8(ascii: ":")), end > rest.startIndex else {
        continue
      }
      let file = rest[..<end]
      rest = rest[(end + 1)...]
      guard let line = number(at: &rest), rest.removePrefix(Array(":".utf8)),
        number(at: &rest) != nil, rest.removePrefix(Array(": ".utf8))
      else { continue }
      return .init(message: Self.text(rest, 10_000), file: Self.text(file, 4000), line: line)
    }
    return .init(message: Self.text(text, 10_000))
  }

  private struct Ending {
    let status: TestReport.Status
    let seconds: Double
    let errors: Int
  }

  /// Reads a text such as `name with 2 test cases passed after 0.1 seconds with 1 known issue.`
  ///
  /// The last occurrence counts, because nothing after it comes from the author of the test.
  private static func ending(_ text: Bytes) -> (name: Bytes, Ending)? {
    let passed = text.lastRange(of: Word.passed)
    let failed = text.lastRange(of: Word.failed)
    guard
      let range = [passed, failed].compactMap(\.self).max(by: { $0.lowerBound < $1.lowerBound })
    else { return nil }
    var rest = text[range.upperBound...]
    guard let seconds = seconds(at: &rest), let issues = Issues(rest),
      (issues.errors > 0) == (range == failed)
    else { return nil }
    var name = text[..<range.lowerBound]
    // ` with 2 test cases`
    if name.hasSuffix(Word.testCases) || name.hasSuffix(Word.oneTestCase),
      let with = name.lastRange(of: Word.with)
    {
      var count = name[with.upperBound...]
      if number(at: &count) != nil,
        count.elementsEqual(Word.testCases) || count.elementsEqual(Word.oneTestCase)
      {
        name = name[..<with.lowerBound]
      }
    }
    let status: TestReport.Status =
      issues.errors > 0 ? .failed : issues.known > 0 ? .expectedFailure : .passed
    return (name, Ending(status: status, seconds: seconds, errors: issues.errors))
  }

  /// Reads `Test run with 2 tests in 1 suite failed after 0.1 seconds with 1 issue.`
  private static func summary(_ text: Bytes) -> Summary? {
    var rest = text
    guard rest.removePrefix(Word.run), let tests = number(at: &rest),
      rest.removePrefix(Array(" tests in ".utf8)) || rest.removePrefix(Array(" test in ".utf8)),
      let suites = number(at: &rest),
      rest.removePrefix(Array(" suites".utf8)) || rest.removePrefix(Array(" suite".utf8))
    else { return nil }
    let hasFailed = rest.starts(with: Word.failed)
    guard rest.removePrefix(hasFailed ? Word.failed : Word.passed), seconds(at: &rest) != nil,
      let issues = Issues(rest)
    else { return nil }
    return Summary(tests: tests, suites: suites, hasFailed: hasFailed, errors: issues.errors)
  }

  /// The end of a line, such as ` with 10 issues (including 1 warning and 1 known issue).`
  private struct Issues {
    let errors: Int
    let known: Int

    init?(_ text: Bytes) {
      var rest = text
      if rest.elementsEqual([UInt8(ascii: ".")]) {
        (errors, known) = (0, 0)
        return
      }
      guard rest.removePrefix(Word.with), let first = Self.count(at: &rest) else { return nil }
      var counts = [first]
      let isTotal = first.kind == .issue
      if isTotal, rest.removePrefix(Array(" (including ".utf8)) {
        guard let next = Self.count(at: &rest) else { return nil }
        counts.append(next)
      }
      if rest.removePrefix(Array(" and ".utf8)) {
        guard let next = Self.count(at: &rest) else { return nil }
        counts.append(next)
      }
      guard rest.elementsEqual(Array((counts.count > 1 && isTotal ? ")." : ".").utf8)),
        counts.dropFirst().allSatisfy({ $0.kind != .issue })
      else { return nil }
      func sum(_ kind: Kind) -> Int { counts.filter { $0.kind == kind }.map(\.number).reduce(0, +) }
      known = sum(.known)
      // Every number is small, so nothing can overflow.
      errors = isTotal ? sum(.issue) - sum(.warning) - known : 0
      guard errors >= 0, !isTotal || errors > 0 else { return nil }
    }

    private enum Kind { case issue, warning, known }

    private static func count(at rest: inout Bytes) -> (number: Int, kind: Kind)? {
      guard let number = SwiftTestingOutput.number(at: &rest) else { return nil }
      for (word, kind) in [
        (" known issue", Kind.known), (" warning", .warning), (" issue", .issue),
      ]
      where rest.removePrefix(Array(word.utf8)) {
        _ = rest.removePrefix(Array("s".utf8))
        return (number, kind)
      }
      return nil
    }
  }

  /// Up to seven digits. Nobody has more tests or issues.
  private static func number(at rest: inout Bytes) -> Int? {
    let digits = rest.prefix { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
    guard (1...7).contains(digits.count) else { return nil }
    rest = rest[digits.endIndex...]
    return digits.reduce(0) { $0 * 10 + Int($1 - UInt8(ascii: "0")) }
  }

  /// Reads `0.123 seconds`.
  private static func seconds(at rest: inout Bytes) -> Double? {
    let digits = rest.prefix { $0 != UInt8(ascii: " ") }
    guard digits.count <= 20, let value = Double(String(decoding: digits, as: UTF8.self)),
      value.isFinite, value >= 0
    else { return nil }
    rest = rest[digits.endIndex...]
    return rest.removePrefix(Array(" seconds".utf8)) ? value : nil
  }

  private static func seconds(at rest: Bytes) -> Double? {
    var rest = rest
    return seconds(at: &rest)
  }

  private static func text(_ bytes: Bytes, _ length: Int) -> String {
    // A character can have several bytes.
    String(decoding: bytes.prefix(4 * length), as: UTF8.self).bounded(to: length)
  }

  private enum Word {
    static let suite = Array("Suite ".utf8)
    static let test = Array("Test ".utf8)
    static let testCase = Array("Test case passing ".utf8)
    static let run = Array("Test run with ".utf8)
    static let started = Array(" started.".utf8)
    static let passed = Array(" passed after ".utf8)
    static let failed = Array(" failed after ".utf8)
    static let cancelled = Array(" was cancelled after ".utf8)
    static let skipped = Array(" skipped.".utf8)
    static let skippedWithReason = Array(" skipped: \"".utf8)
    static let recorded = Array(" recorded ".utf8)
    static let anIssue = Array("an issue".utf8)
    static let at = Array(" at ".utf8)
    static let with = Array(" with ".utf8)
    static let testCases = Array(" test cases".utf8)
    static let oneTestCase = Array(" test case".utf8)
  }

  fileprivate enum Mark {
    static let barrier = Array("XCTestOutputBarrier".utf8)
    static let invisible = Array("\u{200B}".utf8)
    static let detail = Array("↳ ".utf8)
    static let start = Array("◇ Test run started.".utf8)
    /// Every one with a space after it.
    static let all = ["◇", "✔", "✘", "➜", "━", "⚠︎", "⎙", "±"].map { Array("\($0) ".utf8) }
    static let anyTest = Array(" Test ".utf8)
    static let anySuite = Array(" Suite ".utf8)
  }
}

extension SwiftTestingOutput {
  /// Reads the output of the tests.
  ///
  /// - Parameters:
  ///   - module: Stands for the suite of a function that belongs to none.
  ///   - deadline: When to give up. The file can be very large.
  /// - Returns: The results and the place in the file where Swift Testing starts, or `nil` if it did
  ///   not start.
  static func read(
    _ file: FileHandle, module: String, deadline: ContinuousClock.Instant
  ) async throws -> (output: SwiftTestingOutput, start: UInt64)? {
    var output: SwiftTestingOutput?
    var start: UInt64 = 0
    var offset: UInt64 = 0
    var rest = Data()
    while let part = try file.read(upToCount: 1 << 18), !part.isEmpty {
      try Task.checkCancellation()
      guard ContinuousClock.now < deadline else { throw GoIOS.Problem.timedOut }
      // Another task can use this thread in between.
      await Task.yield()
      rest += part
      while let end = rest.firstIndex(of: UInt8(ascii: "\n")) {
        let line = rest[rest.startIndex..<end]
        if output != nil {
          // Only one run belongs to a job.
          if line.range(of: Data(Mark.start)) != nil { output?.isUnclear = true }
          // No message is that long. A test that is missing for this reason makes the numbers wrong.
          if line.count <= maximumLine { output?.read(line) }
        } else if line.count <= maximumLine, line.range(of: Data(Mark.start)) != nil {
          output = SwiftTestingOutput(module: module)
          start = offset
        }
        offset += UInt64(end + 1 - rest.startIndex)
        rest = rest[(end + 1)...]
      }
      rest = Data(rest)
      if rest.count > maximumLine {
        offset += UInt64(rest.count)
        rest = Data()
      }
    }
    // Every message ends its line. The rest is one that a crash has cut off.
    return output.map { ($0, start) }
  }

  private static let maximumLine = 1 << 16
}

extension ArraySlice<UInt8> {
  fileprivate mutating func removePrefix(_ prefix: [UInt8]) -> Bool {
    guard starts(with: prefix) else { return false }
    removeFirst(prefix.count)
    return true
  }

  fileprivate func hasSuffix(_ suffix: [UInt8]) -> Bool {
    self.suffix(suffix.count).elementsEqual(suffix)
  }

  /// The words are short, so each byte is looked at only a few times.
  fileprivate func firstRange(of word: [UInt8]) -> Range<Int>? { ranges(of: word, limit: 1).first }

  fileprivate func ranges(of word: [UInt8], limit: Int) -> [Range<Int>] {
    var ranges: [Range<Int>] = []
    var index = startIndex
    while index + word.count <= endIndex, ranges.count < limit {
      if self[index] == word[0], self[index...].starts(with: word) {
        ranges.append(index..<index + word.count)
      }
      index += 1
    }
    return ranges
  }

  fileprivate func lastRange(of word: [UInt8]) -> Range<Int>? {
    lastRanges(of: word, limit: 1).first
  }

  /// The last one comes first.
  fileprivate func lastRanges(of word: [UInt8], limit: Int) -> [Range<Int>] {
    var ranges: [Range<Int>] = []
    var index = endIndex - word.count
    while index >= startIndex, ranges.count < limit {
      if self[index] == word[0], self[index...].starts(with: word) {
        ranges.append(index..<index + word.count)
      }
      index -= 1
    }
    return ranges
  }
}
