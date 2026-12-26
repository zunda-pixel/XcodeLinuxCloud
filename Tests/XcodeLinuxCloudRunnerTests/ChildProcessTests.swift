import Foundation
import Testing

@testable import XcodeLinuxCloudRunner

@Suite("Programs that this process starts", .timeLimit(.minutes(1)))
struct ChildProcessTests {
  @Test("The end of a program is noticed while others that started at the same time still run")
  func simultaneousStarts() async throws {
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
