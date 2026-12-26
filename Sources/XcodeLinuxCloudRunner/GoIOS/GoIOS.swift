import Crypto
import Foundation
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

/// The commands of go-ios that a job needs, for one iPhone (ADR-0005).
public struct GoIOS: Sendable {
  public let udid: String
  private let process: ChildProcess
  private let agentPort: UInt16

  public enum Problem: Error, Hashable, Sendable {
    /// The program is not the one that was tried with an iPhone.
    case unknownProgram
    case timedOut
    case tooMuchOutput
    case failed(String)
  }

  /// SHA-256 of `ios` from `go-ios-linux.zip` of release 1.3.2, for x86_64.
  public static let digest = "24d6149a9d9ab65e17e55313312bcc59c98a7d51d692f9c37b0a0ba26f57623e"

  /// - Parameters:
  ///   - udid: Never leave it out. go-ios would take the first iPhone that it finds.
  ///   - directory: A private directory for the files of go-ios.
  ///   - agentPort: The port of the tunnel agent, see ``TunnelAgent``.
  public init(
    executable: URL, udid: String, directory: URL, agentPort: UInt16 = 28100,
    maximumBytes: Int = 256 << 20
  ) {
    self.udid = udid
    self.agentPort = agentPort
    process = ChildProcess(
      executable: executable, environment: Self.environment(udid: udid, directory: directory),
      directory: directory, maximumBytes: maximumBytes)
  }

  /// Other variables could change where go-ios listens.
  static func environment(udid: String?, directory: URL) -> [String: String] {
    var environment = ["TMPDIR": directory.path(percentEncoded: false)]
    // Not an argument, because other users can read those.
    environment["GO_IOS_UDID"] = udid
    let socket = "USBMUXD_SOCKET_ADDRESS"
    environment[socket] = ProcessInfo.processInfo.environment[socket]
    return environment
  }

  /// Checks that the program is the known one. Call this once, before anything else.
  public static func verify(_ executable: URL) throws {
    let file = try FileDescriptor.openForReading(executable.path(percentEncoded: false))
    var hash = SHA256()
    while true {
      let part = try file.read(upTo: 1 << 20)
      if part.isEmpty { break }
      hash.update(data: part)
    }
    guard ContentDigest(hash.finalize()).hexadecimal == digest else {
      throw Problem.unknownProgram
    }
  }

  // MARK: Commands

  struct App: Decodable, Hashable {
    let identifier: String
    let name: String?

    private enum CodingKeys: String, CodingKey {
      case identifier = "CFBundleIdentifier"
      case name = "CFBundleName"
    }
  }

  struct RunningProcess: Decodable, Hashable {
    let name: String
    let id: Int

    private enum CodingKeys: String, CodingKey {
      case name = "Name"
      case id = "Pid"
    }
  }

  /// A connection to the iPhone. One that starts again has another random address.
  struct Tunnel: Decodable, Hashable {
    let udid: String
    let address: String
    let rsdPort: Int
  }

  /// The identifiers of all connected iPhones.
  public static func devices(executable: URL, directory: URL) async throws -> [String] {
    struct Answer: Decodable {
      let deviceList: [String]?
    }
    let program = GoIOS(executable: executable, udid: "", directory: directory)
    return try await program.answer(Answer.self, ["list"], timeout: .seconds(10)).deviceList ?? []
  }

  /// Whether the iPhone needs its passcode before it can start an app.
  func isLocked(timeout: Duration) async throws -> Bool {
    struct Answer: Decodable {
      let isLocked: Bool

      private enum CodingKeys: String, CodingKey {
        case isLocked = "PasswordProtected"
      }
    }
    return try await answer(Answer.self, ["info"], timeout: timeout).isLocked
  }

  /// The apps that a person or a job installed. The list is private to the owner, so keep only what
  /// concerns the job.
  func apps(timeout: Duration) async throws -> [App] {
    try await answer([App]?.self, ["apps"], timeout: timeout) ?? []
  }

  func processes(timeout: Duration) async throws -> [RunningProcess] {
    let processes = try await answer([RunningProcess]?.self, ["ps"], timeout: timeout) ?? []
    // go-ios ignores an error here. An iPhone always runs this process.
    guard processes.contains(where: { $0.name == "SpringBoard" }) else {
      throw Problem.failed("go-ios could not list the processes of the iPhone")
    }
    return processes
  }

  func tunnel(timeout: Duration) async throws -> Tunnel? {
    try await answer([Tunnel]?.self, ["tunnel", "ls"], timeout: timeout)?
      .first { $0.udid == udid }
  }

  func install(_ bundle: URL, timeout: Duration) async throws {
    let path = bundle.path(percentEncoded: false)
    try await command(
      ["install", "--path=\(path.hasSuffix("/") ? String(path.dropLast()) : path)"],
      timeout: timeout)
  }

  func uninstall(_ identifier: BundleIdentifier, timeout: Duration) async throws {
    try await command(["uninstall", identifier.string], timeout: timeout)
  }

  /// - Parameters:
  ///   - directory: Takes everything that the tests write. Its limit is separate, so that the other
  ///     commands still work if the tests have written too much.
  ///   - testLog: A new file in this directory for what the tests print.
  func runTests(
    _ xctestrun: URL, in directory: URL, testLog: URL, timeout: Duration
  ) async throws -> GoIOSTestOutput {
    let process = ChildProcess(
      executable: process.executable,
      environment: Self.environment(udid: udid, directory: directory), directory: directory,
      maximumBytes: process.maximumBytes)
    let result = try await run(
      process,
      [
        "runxctest", "--xctestrun-file-path=\(xctestrun.path(percentEncoded: false))",
        "--log-output=\(testLog.path(percentEncoded: false))",
      ], timeout: timeout)
    return GoIOSTestOutput(
      exitCode: result.exitCode, standardOutput: result.output, log: result.log,
      testLog: try end(of: testLog), udid: udid)
  }

  /// The file is missing if no test started.
  private func end(of testLog: URL) throws -> Data {
    let path = testLog.path(percentEncoded: false)
    guard try FileDescriptor.exists(path) else { return Data() }
    let file = try FileDescriptor.openForReading(path).takeHandle()
    let size = try file.seekToEnd()
    try file.seek(toOffset: size - min(size, UInt64(XCTestSummary.relevantBytes)))
    return try file.readToEnd() ?? Data()
  }

  // MARK: Running

  private func answer<Answer: Decodable>(
    _ type: Answer.Type, _ arguments: [String], timeout: Duration
  ) async throws -> Answer {
    let output = try await command(arguments, timeout: timeout)
    do { return try JSONDecoder().decode(type, from: output) } catch {
      throw Problem.failed("go-ios \(arguments[0]) printed something unexpected")
    }
  }

  /// Runs a command whose exit code says whether it worked.
  @discardableResult
  private func command(_ arguments: [String], timeout: Duration) async throws -> Data {
    let result = try await run(process, arguments, timeout: timeout)
    guard result.exitCode == 0 else {
      throw Problem.failed(
        "go-ios \(arguments[0]) failed\(Self.reason(in: result.log, udid: udid))")
    }
    return result.output
  }

  /// The last error in the log, without the identifier of the iPhone.
  private static func reason(in log: Data, udid: String) -> String {
    struct Record: Decodable {
      let level: String
      let msg: String
      let err: String?
      let error: String?
    }
    let records = log.split(separator: UInt8(ascii: "\n")).suffix(20)
      .compactMap { try? JSONDecoder().decode(Record.self, from: $0) }
    guard let record = records.last(where: { !["DEBUG", "INFO", "WARN"].contains($0.level) }) else {
      return ""
    }
    let text = [record.msg, record.err ?? record.error].compactMap(\.self).joined(separator: ": ")
    return ": " + (udid.isEmpty ? text : text.replacing(udid, with: "<iPhone>")).bounded(to: 500)
  }

  private func run(
    _ process: ChildProcess, _ arguments: [String], timeout: Duration
  ) async throws -> (exitCode: Int32, output: Data, log: Data) {
    let name = UUID().uuidString.lowercased()
    let output = process.directory.appending(path: "\(name).out")
    let log = process.directory.appending(path: "\(name).log")
    defer {
      try? FileManager.default.removeItem(at: output)
      try? FileManager.default.removeItem(at: log)
    }
    let ending = try await process.run(
      arguments + ["--tunnel-info-port=\(agentPort)"], output: output, log: log, timeout: timeout)
    switch ending {
    case .exited(let code):
      return (code, try Data(contentsOf: output), try Data(contentsOf: log))
    case .signalled(let signal):
      throw Problem.failed("Signal \(signal) ended go-ios \(arguments[0])")
    case .timedOut: throw Problem.timedOut
    case .tooMuchOutput: throw Problem.tooMuchOutput
    case .cancelled: throw CancellationError()
    }
  }
}
