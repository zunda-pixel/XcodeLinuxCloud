import Foundation
import XcodeLinuxCloudCommandLine
import XcodeLinuxCloudRunner

func checkSurroundings() throws {
  try checkRights()
  guard NetworkIsolation.isIsolated else {
    throw UsageError(
      """
      This process can reach a network, so others could reach the ports of go-ios and control the \
      iPhone. See "xlc-runner test --help".
      """)
  }
}

func checkRights() throws {
  guard geteuid() != 0 else { throw UsageError("Do not run this as root.") }
  guard try !hasCapabilities() else {
    throw UsageError(
      """
      This process has special rights of the system, which it does not need. Start it with setpriv, \
      see "xlc-runner test --help".
      """)
  }
}

/// Whether this process can do something that an ordinary one cannot, such as changing its network.
private func hasCapabilities() throws -> Bool {
  #if os(Linux)
    let status = try String(contentsOfFile: "/proc/self/status", encoding: .utf8)
    let sets = status.split(separator: "\n").compactMap { line -> Substring? in
      let parts = line.split(whereSeparator: \.isWhitespace)
      let names = ["CapInh:", "CapPrm:", "CapEff:", "CapAmb:"]
      return parts.count == 2 && names.contains(String(parts[0])) ? parts[1] : nil
    }
    return sets.count != 4 || !sets.allSatisfy { $0.allSatisfy { $0 == "0" } }
  #else
    return false
  #endif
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
func withSignals<Success: Sendable>(
  cancelling task: Task<Success, any Error>
) async throws -> Success {
  try await withSignals([SIGINT, SIGTERM]) {
    warn("Stopping and removing the apps ...")
    task.cancel()
  } during: {
    try await task.value
  }
}

/// The only connected iPhone, or the one that the variable names.
func connectedDevice(_ program: URL, _ directory: URL) async throws -> String {
  let devices = try await GoIOS.devices(executable: program, directory: directory)
  if let name = ProcessInfo.processInfo.environment["GO_IOS_UDID"], !name.isEmpty {
    guard devices.contains(name) else {
      throw DeviceUnavailable(description: "The iPhone in GO_IOS_UDID is not connected.")
    }
    return name
  }
  guard let device = devices.first else {
    throw DeviceUnavailable(description: "No iPhone is connected.")
  }
  guard devices.count == 1 else {
    throw UsageError(
      "More than one iPhone is connected. Disconnect the others, or name one in GO_IOS_UDID.")
  }
  return device
}
