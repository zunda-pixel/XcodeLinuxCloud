import Foundation

/// The numbers that XCTest prints at the end of a run.
///
/// They exist only if the run came to its end. The code under test can print the same lines, but only
/// to fool its own author.
struct XCTestSummary: Hashable {
  /// Includes the skipped ones.
  let executed: Int
  let skipped: Int
  /// One test can have several. Expected failures do not count.
  let failures: Int

  /// The size of the part of the output that has to contain the summary.
  static let relevantBytes = 4 << 20

  init?(in log: Data) {
    // The whole run is one suite with one of these names. XCTest can print something else on the
    // same line before it.
    let endings = ["All tests", "Selected tests"].flatMap { name in
      ["passed", "failed"].map { Array("Test Suite '\(name)' \($0) at ".utf8) }
    }
    let lines = log.suffix(Self.relevantBytes).split(separator: UInt8(ascii: "\n"))
    guard
      let index = lines.lastIndex(where: { line in endings.contains { line.contains($0) } }),
      index + 1 < lines.count,
      let match = String(decoding: lines[index + 1], as: UTF8.self).firstMatch(
        of:
          /Executed (\d{1,7}) tests?, with (?:(\d{1,7}) tests? skipped and )?(\d{1,7}) failures? \(/
      ),
      let executed = Int(match.1), let failures = Int(match.3)
    else { return nil }
    self.executed = executed
    self.failures = failures
    skipped = match.2.flatMap { Int($0) } ?? 0
  }
}
