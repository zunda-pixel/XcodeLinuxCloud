import Foundation
import XcodeLinuxCloudCore

/// Prints the results of the tests for people. Everything in them can come from a test.
package func showResults(_ report: TestReport?, _ conclusion: JobConclusion) {
  for test in report?.cases ?? [] {
    let name = "\(test.className).\(test.methodName)".neutralizedForTerminal
    let time = test.seconds.formatted(.number.precision(.fractionLength(3)))
    show("\(test.status.label)  \(name)  \(time) s")
    guard let failure = test.failure else { continue }
    let place = [failure.file, failure.line.map(String.init)].compactMap(\.self)
      .joined(separator: ":")
    for line in failure.message.split(whereSeparator: \.isNewline) {
      show("    \(String(line).neutralizedForTerminal)")
    }
    if !place.isEmpty { show("    \(place.neutralizedForTerminal)") }
  }
  if let count = report?.omittedCases {
    // Cases with a problem are left out only after all others.
    let harmless: Set<TestReport.Status> = [.passed, .skipped, .expectedFailure]
    let hasOthers = report?.cases.contains { harmless.contains($0.status) } == true
    show(
      "... and \(count) more\(hasOthers ? " without a problem" : ", possibly some with a problem"). The "
        + "report would be too large with them.")
  }
  let reason = conclusion.reason.map { ": \($0.neutralizedForTerminal)" } ?? ""
  show("Result: \(conclusion.outcome.rawValue)\(reason)")
}

extension TestReport.Status {
  fileprivate var label: String {
    switch self {
    case .passed: "passed"
    case .expectedFailure: "expected failure"
    case .failed: "FAILED"
    case .skipped: "skipped"
    case .crashed: "CRASHED"
    case .stalled: "stalled"
    case .unknown: "no result"
    }
  }
}

/// Calls the handler for each of these signals during the operation. Without it, they would end this
/// process at once.
package func withSignals<Result: Sendable>(
  _ signals: [Int32], _ handler: @escaping @Sendable () -> Void,
  during operation: () async throws -> Result
) async rethrows -> Result {
  let sources = signals.map { number in
    // Not on Linux, where Dispatch replaces the action itself. Until then, a signal would be lost.
    #if canImport(Darwin)
      signal(number, SIG_IGN)
    #endif
    let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
    source.setEventHandler(handler: handler)
    source.resume()
    return source
  }
  defer {
    for source in sources { source.cancel() }
    for number in signals { signal(number, SIG_DFL) }
  }
  return try await operation()
}
