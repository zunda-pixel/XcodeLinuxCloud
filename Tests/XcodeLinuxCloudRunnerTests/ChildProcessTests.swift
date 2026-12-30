import Foundation
import Testing

@testable import XcodeLinuxCloudRunner

@Suite("Programs that this process starts", .timeLimit(.minutes(1)))
struct ChildProcessTests {
  #if os(Linux)
    /// See issue #57.
    @Test("The files for the output of a program are closed when it has ended")
    func openFiles() async throws {
      let fake = try FakeGoIOS()
      let goIOS = fake.goIOS()
      for _ in 0..<20 { _ = try await goIOS.info(timeout: .seconds(20)) }
      // Other tests have open files too.
      let files = try FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd").compactMap {
        try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/fd/\($0)")
      }
      #expect(files.filter { $0.contains(fake.root.lastPathComponent) } == [])
    }
  #endif

  /// See issue #80. Foundation on Linux learns of the end when the last copy of a socket is closed. The
  /// program in the background keeps one, so Foundation misses the end for as long as that one runs.
  @Test(
    "The end of a program is noticed although Foundation misses it",
    arguments: [("exit 3", ProcessEnding.exited(3)), ("kill -KILL $$", .signalled(SIGKILL))])
  func missedEnd(last: String, expected: ProcessEnding) async throws {
    let directory = FileManager.default.temporaryDirectory.appending(
      path: "xlc-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let output = directory.appending(path: "out")
    let ending = try await ChildProcess(
      executable: URL(filePath: "/bin/sh"), environment: [:], directory: directory,
      maximumBytes: 1000
    ).run(
      ["-c", "/bin/sleep 50 & echo $!; \(last)"], output: output,
      log: directory.appending(path: "log"), timeout: .seconds(30))
    let background = try #require(
      pid_t(
        String(contentsOf: output, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
      ))
    // It must still run. Otherwise Foundation did not have to miss anything.
    #expect(kill(background, SIGKILL) == 0)
    #expect(ending == expected)
  }

  /// See issue #56. The problem does not appear every time, so this repeats it. `ChildProcess` notices the
  /// end without Foundation (issue #80), so the zombies show if Foundation missed it.
  @Test("The end of a program is noticed while others that started at the same time still run")
  func simultaneousStarts() async throws {
    // One round after another, because other tests need the machine too.
    for _ in 0..<5 { try await startManyPrograms() }
  }

  private func startManyPrograms() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "xlc-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    @Sendable func run(_ name: String, seconds: String) async throws -> ProcessEnding {
      let directory = root.appending(path: name)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
      return try await ChildProcess(
        executable: URL(filePath: "/bin/sleep"), environment: [:], directory: directory,
        maximumBytes: 1000
      ).run(
        [seconds], output: directory.appending(path: "out"), log: directory.appending(path: "log"),
        timeout: .seconds(40))
    }
    let long = (0..<30).map { number in
      Task { try await run("long-\(number)", seconds: "50") }
    }
    try await withThrowingTaskGroup(of: ProcessEnding.self) { group in
      for number in 0..<100 { group.addTask { try await run("short-\(number)", seconds: "0") } }
      for try await ending in group { #expect(ending == .exited(0)) }
    }
    #if os(Linux)
      // Foundation may need a moment.
      let limit = ContinuousClock.now + .seconds(10)
      var missed = zombies()
      while missed > 0, ContinuousClock.now < limit {
        try await Task.sleep(for: .milliseconds(50))
        missed = zombies()
      }
      #expect(missed == 0)
    #endif
    for task in long { task.cancel() }
    for task in long { #expect(try await task.value == .cancelled) }
  }

  #if os(Linux)
    /// How many `sleep` of this process have ended without Foundation noticing it. Other tests start
    /// other programs.
    private func zombies() -> Int {
      let numbers = (try? FileManager.default.contentsOfDirectory(atPath: "/proc")) ?? []
      return numbers.count { number in
        guard Int(number) != nil,
          let line = try? String(contentsOfFile: "/proc/\(number)/stat", encoding: .utf8)
        else { return false }
        return line.hasPrefix("\(number) (sleep) Z \(getpid()) ")
      }
    }
  #endif
}
