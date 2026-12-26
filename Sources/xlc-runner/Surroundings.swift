import Foundation
import XcodeLinuxCloudCommandLine
import XcodeLinuxCloudRunner

func checkSurroundings() throws {
  guard geteuid() != 0 else { throw UsageError("Do not run this as root.") }
  guard NetworkIsolation.isIsolated else {
    throw UsageError(
      """
      This process can reach a network, so others could reach the ports of go-ios and control the \
      iPhone. See "xlc-runner test --help".
      """)
  }
}

/// The files of this program. Only this user can enter the directories.
struct Directories: Sendable {
  let leases: DeviceLeases
  private let current: URL
  var work: URL { current.appending(path: "work") }
  var agent: URL { current.appending(path: "agent") }
  var run: URL { current.appending(path: "run") }
  var program: URL { current.appending(path: "program") }

  init() throws {
    let environment = ProcessInfo.processInfo.environment
    guard
      let state = environment["XDG_STATE_HOME"].flatMap({ $0.hasPrefix("/") ? $0 : nil })
        ?? environment["HOME"].map({ $0 + "/.local/state" })
    else { throw UsageError("The variable HOME is missing.") }
    let root = URL(filePath: state).appending(path: "xlc-runner")
    let leases = root.appending(path: "leases")
    let isPrivate: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
    try FileManager.default.createDirectory(
      at: leases, withIntermediateDirectories: true, attributes: isPrivate)
    // From here on, no other process uses the directories. A killed one may have left files.
    self.leases = try DeviceLeases(directory: leases)
    current = root.appending(path: "current")
    remove()
    for directory in [current, work, agent, run, program] {
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: false, attributes: isPrivate)
    }
  }

  func remove() { try? FileManager.default.removeItem(at: current) }
}

/// Cancels the task on Ctrl-C and SIGTERM, so that the iPhone is cleaned up before the end.
func withSignals<Result: Sendable, Success: Sendable>(
  cancelling task: Task<Success, any Error>, _ operation: () async throws -> Result
) async rethrows -> Result {
  let sources = [SIGINT, SIGTERM].map { number in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
    source.setEventHandler {
      warn("Stopping and removing the apps ...")
      task.cancel()
    }
    source.resume()
    return source
  }
  defer { for source in sources { source.cancel() } }
  return try await operation()
}
