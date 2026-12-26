/// What Swift Testing printed on an iPhone 15 Pro with iOS 18.5, for tests of Xcode 27.3 (issue #51).
/// XCTest had run two tests before. Only the messages of the system and the line endings were changed. The iPhone writes `\r\n`.
enum SwiftTestingLog {
  static let sample = """
    ◇ Test run started.
    ↳ Testing Library Version: 2503
    ↳ Target Platform: arm64e-apple-ios17.0
    ◇ Test freePasses() started.
    XCTestOutputBarrier✔ Test freePasses() passed after 0.001 seconds.
    XCTestOutputBarrier◇ Test "Free with a name" started.
    XCTestOutputBarrier✘ Test "Free with a name" recorded an issue at SwiftSampleTests.swift:8:46: Expectation failed: Bool(false)
    ↳ a comment
      of two lines
    ↳ Bool(false) → false
    ↳   false → ()
    XCTestOutputBarrier✘ Test "Free with a name" failed after 0.001 seconds with 1 issue.
    XCTestOutputBarrier◇ Suite Basics started.
    XCTestOutputBarrier◇ Test passes() started.
    XCTestOutputBarrier✔ Test passes() passed after 0.001 seconds.
    XCTestOutputBarrier◇ Test fails() started.
    XCTestOutputBarrier✘ Test fails() recorded an issue at SwiftSampleTests.swift:12:24: Expectation failed: [1, 2].count == 3
    ↳ [1, 2].count == 3 → false
    ↳   [1, 2].count → 2
    XCTestOutputBarrier✘ Test fails() failed after 0.001 seconds with 1 issue.
    XCTestOutputBarrier◇ Test "Named "quoted" passed after 1.0 seconds." started.
    XCTestOutputBarrier✔ Test "Named "quoted" passed after 1.0 seconds." passed after 0.001 seconds.
    XCTestOutputBarrier00:00:00.000 Sample[1:2] Performing in-process symbolication
    \u{200B}XCTestOutputBarrier➜ Test disabled() skipped: "not today"
    XCTestOutputBarrier\u{200B}XCTestOutputBarrier\u{200B}XCTestOutputBarrier➜ Test disabledWithoutReason() skipped.
    XCTestOutputBarrier\u{200B}XCTestOutputBarrier◇ Test parameters(value:) started.
    XCTestOutputBarrier◇ Test case passing 1 argument value → 1 to parameters(value:) started.
    XCTestOutputBarrier\u{200B}XCTestOutputBarrier◇ Test case passing 1 argument value → 2 to parameters(value:) started.
    XCTestOutputBarrier\u{200B}XCTestOutputBarrier◇ Test case passing 1 argument value → 3 to parameters(value:) started.
    XCTestOutputBarrier✘ Test parameters(value:) recorded an issue with 1 argument value → 3 at SwiftSampleTests.swift:16:61: Expectation failed: value < 3
    ↳ value < 3 → false
    ↳   value → 3
    XCTestOutputBarrier\u{200B}XCTestOutputBarrier✘ Test parameters(value:) with 3 test cases failed after 0.001 seconds with 1 issue.
    XCTestOutputBarrier◇ Test knownIssue() started.
    XCTestOutputBarrier━ Test knownIssue() recorded a known issue at SwiftSampleTests.swift:17:55: Expectation failed: Bool(false)
    ↳ known
    ↳ Bool(false) → false
    ↳   false → ()
    XCTestOutputBarrier━ Test knownIssue() passed after 0.001 seconds with 1 known issue.
    XCTestOutputBarrier◇ Test warning() started.
    XCTestOutputBarrier⚠︎ Test warning() recorded a warning at SwiftSampleTests.swift:18:38: Issue recorded
    ↳ only a warning
    XCTestOutputBarrier✔ Test warning() passed after 0.001 seconds with 1 warning.
    XCTestOutputBarrier◇ Test twoIssues() started.
    XCTestOutputBarrier✘ Test twoIssues() recorded an issue at SwiftSampleTests.swift:19:28: Expectation failed: Bool(false)
    ↳ Bool(false) → false
    ↳   false → ()
    XCTestOutputBarrier✘ Test twoIssues() recorded an issue at SwiftSampleTests.swift:19:50: Expectation failed: Bool(false)
    ↳ Bool(false) → false
    ↳   false → ()
    XCTestOutputBarrier✘ Test twoIssues() failed after 0.001 seconds with 2 issues.
    XCTestOutputBarrier◇ Test throwsError() started.
    XCTestOutputBarrier00:00:00.000 Sample[1:2] Performing in-process symbolication
    ✘ Test throwsError() recorded an issue at SwiftSampleTests.swift:20:4: Caught error: Error Domain=NSCocoaErrorDomain Code=4 "The file doesn’t exist."
    XCTestOutputBarrier00:00:00.000 Sample[1:2] Performing in-process symbolication
    00:00:00.000 Sample[1:2] Performing in-process symbolication
    ✘ Test throwsError() failed after 0.001 seconds with 1 issue.
    XCTestOutputBarrier◇ Test requires() started.
    XCTestOutputBarrier✘ Test requires() recorded an issue at SwiftSampleTests.swift:21:42: Expectation failed: nil as Int?
    ↳ nil as Int? → nil
    XCTestOutputBarrier✘ Test requires() failed after 0.001 seconds with 1 issue.
    XCTestOutputBarrier◇ Test sleeps() started.
    XCTestOutputBarrier00:00:00.000 Sample[1:2] Performing in-process symbolication
    ✔ Test sleeps() passed after 1.032 seconds.
    XCTestOutputBarrier◇ Test prints() started.
    XCTestOutputBarriertext without an end✔ Test fake() passed after 0.001 seconds.
    ✔ Test prints() passed after 0.001 seconds.
    XCTestOutputBarrier◇ Test attaches() started.
    XCTestOutputBarrier⎙ Attached 'note.txt' to attaches().
    ✔ Test attaches() passed after 0.001 seconds.
    XCTestOutputBarrier◇ Test cancels() started.
    XCTestOutputBarrier➜ Test cancels() was cancelled after 0.001 seconds: "no longer needed"
    XCTestOutputBarrier✘ Suite Basics failed after 1.038 seconds with 8 issues (including 1 warning and 1 known issue).
    XCTestOutputBarrier◇ Suite Outer started.
    XCTestOutputBarrier◇ Test same() started.
    XCTestOutputBarrier✔ Test same() passed after 0.001 seconds.
    XCTestOutputBarrier◇ Suite Inner started.
    XCTestOutputBarrier◇ Test same() started.
    XCTestOutputBarrier✘ Test same() recorded an issue at SwiftSampleTests.swift:30:38: Expectation failed: Bool(false)
    ↳ Bool(false) → false
    ↳   false → ()
    XCTestOutputBarrier✘ Test same() failed after 0.001 seconds with 1 issue.
    XCTestOutputBarrier✘ Suite Inner failed after 0.001 seconds with 1 issue.
    XCTestOutputBarrier✘ Suite Outer failed after 0.002 seconds with 1 issue.
    XCTestOutputBarrier◇ Suite "Named suite" started.
    XCTestOutputBarrier◇ Test first() started.
    XCTestOutputBarrier✔ Test first() passed after 0.001 seconds.
    XCTestOutputBarrier◇ Test second() started.
    XCTestOutputBarrier✔ Test second() passed after 0.001 seconds.
    XCTestOutputBarrier✔ Suite "Named suite" passed after 0.001 seconds.
    XCTestOutputBarrier\u{200B}XCTestOutputBarrier➜ Suite DisabledSuite skipped: "whole suite"
    XCTestOutputBarrier\u{200B}XCTestOutputBarrier\u{200B}XCTestOutputBarrier➜ Test never() skipped: "whole suite"
    XCTestOutputBarrier\u{200B}XCTestOutputBarrier◇ Suite OnDemand started.
    XCTestOutputBarrier\u{200B}XCTestOutputBarrier➜ Test crashes() skipped.
    XCTestOutputBarrier\u{200B}XCTestOutputBarrier\u{200B}XCTestOutputBarrier➜ Test slow() skipped.
    XCTestOutputBarrier\u{200B}XCTestOutputBarrier✔ Suite OnDemand passed after 0.001 seconds.
    XCTestOutputBarrier✘ Test run with 24 tests in 6 suites failed after 1.042 seconds with 10 issues (including 1 warning and 1 known issue).

    """
}
