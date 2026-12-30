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
    let outputFile = try FileDescriptor.create(output.path(percentEncoded: false)).takeHandle()
    // Foundation on Linux keeps them open for good (issue #57). After some hundred programs, this
    // process could open no more files.
    defer { try? outputFile.close() }
    let logFile = try FileDescriptor.create(log.path(percentEncoded: false)).takeHandle()
    defer { try? logFile.close() }
    process.standardOutput = outputFile
    process.standardError = logFile
    try Task.checkCancellation()
    try Self.start(process)

    // Asking again and again instead of waiting for a callback, because the time and the size have
    // to be checked anyway.
    while true {
      if let ending = Self.ending(of: process) {
        return size() > maximumBytes ? .tooMuchOutput : ending
      }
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
  }

  /// How the program ended, or `nil` if it still runs.
  static func ending(of process: Process) -> ProcessEnding? {
    guard process.isRunning else {
      return process.terminationReason == .exit
        ? .exited(process.terminationStatus) : .signalled(process.terminationStatus)
    }
    #if os(Linux)
      // Foundation can miss the end, for example while this process may not send to 127.0.0.1. Remove
      // this together with issue #80.
      //
      // WNOWAIT, because Foundation waits for the same number if it notices the end later. By then,
      // the number could belong to another program.
      var info = siginfo_t()
      guard
        waitid(P_PID, id_t(process.processIdentifier), &info, WEXITED | WNOHANG | WNOWAIT) == 0,
        info.si_signo == SIGCHLD
      else { return nil }
      let status = info._sifields._sigchld.si_status
      return info.si_code == CLD_EXITED ? .exited(status) : .signalled(status)
    #else
      return nil
    #endif
  }

  private static let startLock = NSLock()

  /// Every program has to start here, because of two bugs of Foundation on Linux.
  ///
  /// - One at a time. Otherwise a program can inherit the socket that reports the end of another one,
  ///   which then stays a zombie for as long as this one runs. Remove the lock together with issue #56.
  /// - The program inherits the blocked signals of this thread, and the threads of tasks block SIGTERM.
  ///   Remove this together with issue #49.
  static func start(_ process: Process) throws {
    try startLock.withLock {
      var none = sigset_t()
      var previous = sigset_t()
      sigemptyset(&none)
      pthread_sigmask(SIG_SETMASK, &none, &previous)
      defer { pthread_sigmask(SIG_SETMASK, &previous, nil) }
      try process.run()
    }
  }

  /// Also waits if the task is cancelled. Otherwise the program could still use the iPhone.
  private func stop(_ process: Process) async {
    await Task {
      process.terminate()
      for _ in 0..<100 where Self.ending(of: process) == nil {
        try? await Task.sleep(for: .milliseconds(50))
      }
      while Self.ending(of: process) == nil {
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
