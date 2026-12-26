import Foundation
import XcodeLinuxCloudFiles

/// How a program ended that this process started.
enum ProcessEnding: Hashable, Sendable {
  case exited(Int32)
  case signalled(Int32)
  /// This process stopped the program, for one of these reasons.
  case timedOut
  case tooMuchOutput
  case cancelled
}

/// Starts a program and does not return before it has ended.
struct ChildProcess: Sendable {
  let executable: URL
  /// Everything that the program gets to see. It inherits nothing.
  let environment: [String: String]
  /// The only place where the program should write. Its size is limited.
  let directory: URL
  let maximumBytes: Int

  /// Runs the program with its output in two new files.
  ///
  /// Files instead of pipes, because a pipe that nobody empties would block the program.
  func run(
    _ arguments: [String], output: URL, log: URL, timeout: Duration
  ) async throws -> ProcessEnding {
    let deadline = ContinuousClock.now + timeout
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    process.environment = environment
    process.currentDirectoryURL = directory
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = try FileDescriptor.create(output.path(percentEncoded: false))
      .takeHandle()
    process.standardError = try FileDescriptor.create(log.path(percentEncoded: false)).takeHandle()
    try Task.checkCancellation()
    try Self.withoutBlockedSignals { try process.run() }

    // Asking again and again instead of waiting for a callback, because the time and the size have
    // to be checked anyway.
    while process.isRunning {
      let reason: ProcessEnding? =
        if Task.isCancelled { .cancelled } else if ContinuousClock.now >= deadline {
          .timedOut
        } else if size() > maximumBytes { .tooMuchOutput } else { nil }
      if let reason {
        await stop(process)
        return reason
      }
      try? await Task.sleep(for: .milliseconds(50))
    }
    if size() > maximumBytes { return .tooMuchOutput }
    return process.terminationReason == .exit
      ? .exited(process.terminationStatus) : .signalled(process.terminationStatus)
  }

  /// On Linux, the program inherits the blocked signals of this thread, and the threads of tasks block
  /// SIGTERM. Remove this together with issue #49.
  private static func withoutBlockedSignals(_ operation: () throws -> Void) rethrows {
    var none = sigset_t()
    var previous = sigset_t()
    sigemptyset(&none)
    pthread_sigmask(SIG_SETMASK, &none, &previous)
    defer { pthread_sigmask(SIG_SETMASK, &previous, nil) }
    try operation()
  }

  /// Also waits if the task is cancelled. Otherwise the program could still use the iPhone.
  private func stop(_ process: Process) async {
    await Task {
      process.terminate()
      for _ in 0..<100 where process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
      while process.isRunning {
        kill(process.processIdentifier, SIGKILL)
        try? await Task.sleep(for: .milliseconds(50))
      }
    }.value
  }

  private func size() -> Int {
    let files = FileManager.default.enumerator(
      at: directory, includingPropertiesForKeys: [.fileSizeKey])
    var sum = 0
    while let file = files?.nextObject() as? URL {
      sum += (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }
    return sum
  }
}
