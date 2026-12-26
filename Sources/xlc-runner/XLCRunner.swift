import ArgumentParser
import Foundation
import XcodeLinuxCloudClient
import XcodeLinuxCloudCommandLine
import XcodeLinuxCloudCore
import XcodeLinuxCloudRunner

struct XLCRunner: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "xlc-runner",
    abstract: "Runs tests on an iPhone that is connected to this PC.", subcommands: [Test.self])
}

@main
enum Main {
  static func main() async { await run(XLCRunner.self) }
}

struct Test: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Runs tests from a directory on this PC, without a coordinator.",
    discussion: """
      Installs the apps of the tests, runs the tests, and removes the apps. Start it in namespaces of \
      its own. go-ios opens ports without a password, and must not keep running if this program is \
      killed. The capabilities are only needed to set up the network:

        unshare --user --map-current-user --keep-caps --net --pid --fork --kill-child \\
          --mount-proc sh -c 'ip link set lo up && exec setpriv --inh-caps=-all \\
          --ambient-caps=-all --bounding-set=-all xlc-runner test "$@"' sh ...

      This protects only the ports. A program that takes over go-ios could still reach other programs \
      of your account through their sockets. End the command with Ctrl-C or with a signal to \
      xlc-runner itself, because unshare ignores signals. If the terminal is closed, the apps stay on \
      the iPhone until the next start.

      If more than one iPhone is connected, name one in the variable GO_IOS_UDID. The developer disk \
      image has to be mounted already.
      """)

  @Argument(
    help: "The directory of the products, which contains the .xctestrun file, or that file.",
    completion: .file())
  var path: String
  @Option(name: .customLong("go-ios"), help: "The program \"ios\" of go-ios 1.3.2.")
  var goIOS: String
  @Option(help: "Seconds until the installation and the tests have to be finished.")
  var timeLimit = 600
  @Option(help: "A new file for what the tests print.")
  var log: String?

  func validate() throws {
    guard timeLimit > 0 else { throw ValidationError("The time limit must be positive.") }
    guard !path.isEmpty else { throw ValidationError("The path of the products is empty.") }
  }

  func run() async throws {
    guard geteuid() != 0 else { throw UsageError("Do not run this as root.") }
    guard NetworkIsolation.isIsolated else {
      throw UsageError(
        """
        This process can reach a network, so others could reach the ports of go-ios and control the \
        iPhone. See "xlc-runner test --help".
        """)
    }
    let products = try Products(at: URL(filePath: path))
    try checkLog()
    let directories = try Directories()
    defer { directories.remove() }
    let program = try GoIOS.verifiedCopy(of: URL(filePath: goIOS), in: directories.program)

    let task = Task { try await run(products, program, directories) }
    let result: DeviceTestRun.Result
    do { result = try await withSignals(cancelling: task) { try await task.value } } catch let error
      where error is DeviceUnavailable || error is GoIOS.Problem
    {
      warn("Error: \("\(error)".neutralizedForTerminal)")
      throw ExitCode(CommandStatus.unavailable)
    }
    // The most important first. Everything after it can fail, and a failure of the output ends this
    // process at once.
    if let problem = result.deviceProblem { warn("Warning: \(problem.neutralizedForTerminal)") }
    saveLog(directories)
    directories.remove()
    report(result)
    let code = CommandStatus.code(for: result.conclusion.outcome)
    if code != 0 { throw ExitCode(code) }
  }

  private func run(
    _ products: Products, _ program: URL, _ directories: Directories
  ) async throws -> DeviceTestRun.Result {
    let udid = try await device(program, directories.work)
    let leases = directories.leases
    let agent = TunnelAgent(executable: program, udid: udid, directory: directories.agent)
    let goIOS = GoIOS(executable: program, udid: udid, directory: directories.work)
    return try await agent.withTunnel {
      let problem = try await DeviceTestRun.recover(goIOS, leases: leases) { bundles in
        let names = bundles.map(\.string).joined(separator: ", ")
        warn("Removing what an earlier run left on the iPhone: \(names)")
      }
      if let problem { throw DeviceUnavailable(description: problem) }
      return await DeviceTestRun(
        goIOS: goIOS, artifact: products.directory, manifest: products.manifest,
        directory: directories.run, leases: leases,
        limits: TimeLimits(queue: 0, preparation: 60, run: timeLimit, cleanup: 60)
      ).run()
    }
  }

  private func device(_ program: URL, _ directory: URL) async throws -> String {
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
      throw UsageError("More than one iPhone is connected. Name one in the variable GO_IOS_UDID.")
    }
    return device
  }

  private func report(_ result: DeviceTestRun.Result) {
    for test in result.report.cases {
      let name = "\(test.className).\(test.methodName)".neutralizedForTerminal
      let time = test.seconds.formatted(.number.precision(.fractionLength(3)))
      show("\(test.status.label)  \(name)  \(time) s")
      guard let failure = test.failure else { continue }
      let place = [failure.file, failure.line.map(String.init)].compactMap(\.self)
        .joined(separator: ":")
      show("    \(failure.message.neutralizedForTerminal)")
      if !place.isEmpty { show("    \(place.neutralizedForTerminal)") }
    }
    let reason = result.conclusion.reason.map { ": \($0.neutralizedForTerminal)" } ?? ""
    show("Result: \(result.conclusion.outcome.rawValue)\(reason)")
  }

  /// Before the run, so that nobody waits for a result that cannot be saved.
  private func checkLog() throws {
    guard let log else { return }
    let url = URL(filePath: log)
    guard !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else {
      throw UsageError("The file for the log exists already.")
    }
    let directory = url.deletingLastPathComponent().path(percentEncoded: false)
    guard FileManager.default.isWritableFile(atPath: directory) else {
      throw UsageError("The file for the log cannot be created.")
    }
  }

  /// A problem here does not change the result of the tests.
  private func saveLog(_ directories: Directories) {
    guard let log else { return }
    let source = directories.run.appending(path: "tests.log")
    guard FileManager.default.fileExists(atPath: source.path(percentEncoded: false)) else {
      warn("The tests did not start, so there is no log.")
      return
    }
    do {
      // It can contain secrets, and go-ios lets everybody read it.
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: source.path(percentEncoded: false))
      try FileManager.default.moveItem(at: source, to: URL(filePath: log))
    } catch { warn("Warning: The log could not be saved: \(error)") }
  }
}

struct DeviceUnavailable: Error, CustomStringConvertible {
  let description: String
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

/// The files of this program. Only this user can enter the directories.
private struct Directories: Sendable {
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
private func withSignals<Result: Sendable, Success: Sendable>(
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
