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

  /// See issue #56. The problem does not appear every time, so this repeats it.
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
    for task in long { task.cancel() }
    for task in long { #expect(try await task.value == .cancelled) }
  }
}
