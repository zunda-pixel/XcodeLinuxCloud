import Crypto
import Foundation
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles

/// The commands of go-ios that a job needs, for one iPhone (ADR-0005).
public struct GoIOS: Sendable {
  public let udid: String
  private let process: ChildProcess
  private let agentPort: UInt16
  /// A cleanup that knows no better way gives up on the list of apps after this time.
  var listPatience = Duration.seconds(15)

  public enum Problem: Error, Hashable, Sendable, CustomStringConvertible {
    /// The program is not the one that was tried with an iPhone.
    case unknownProgram
    case timedOut
    case tooMuchOutput
    /// The answer of this command cannot be read.
    case unreadable(command: String)
    case failed(String)

    public var description: String {
      switch self {
      case .unknownProgram: "This is not go-ios 1.3.2 for Linux on x86_64."
      case .timedOut: "The iPhone did not answer in time"
      case .tooMuchOutput: "The tests or go-ios wrote too much output"
      case .unreadable(let command): "go-ios \(command) printed something unexpected"
      case .failed(let reason): reason
      }
    }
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

  /// Copies the program into a private directory and checks that the copy is the known one.
  ///
  /// Start only the copy. Somebody could replace the original after the check.
  public static func verifiedCopy(of executable: URL, in directory: URL) throws -> URL {
    let file = try FileDescriptor.openForReading(executable.path(percentEncoded: false))
    let copy = directory.appending(path: "ios")
    let path = copy.path(percentEncoded: false)
    try write(file, to: path)
    guard chmod(path, 0o500) == 0 else { throw SystemError("Making go-ios executable") }
    return copy
  }

  /// The new file is closed at the end. The system refuses to start a file that is open for writing.
  private static func write(_ file: borrowing FileDescriptor, to path: String) throws {
    let copy = try FileDescriptor.create(path)
    var hash = SHA256()
    while true {
      let part = try file.read(upTo: 1 << 20)
      if part.isEmpty { break }
      hash.update(data: part)
      try copy.write(part)
    }
    guard ContentDigest(hash.finalize()).hexadecimal == digest else {
      throw Problem.unknownProgram
    }
  }

  // MARK: Commands

  struct App: Decodable, Hashable {
    let identifier: String
    let name: String?
    /// Every installation has a directory of its own.
    let path: String?

    private enum CodingKeys: String, CodingKey {
      case identifier = "CFBundleIdentifier"
      case name = "CFBundleName"
      case path = "Path"
    }

    /// Any app on the iPhone chooses its own name. Comparing one with very many marks takes minutes,
    /// and one strange entry must not hide the others.
    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      func text(_ key: CodingKeys) -> String? {
        (try? container.decodeIfPresent(String.self, forKey: key)) ?? nil
      }
      identifier = text(.identifier)?.bounded(to: 1000) ?? ""
      name = text(.name)?.bounded(to: 1000)
      path = text(.path).map(GoIOS.comparable)
    }
  }

  struct RunningProcess: Decodable, Hashable {
    let name: String
    let id: Int
    let path: String

    private enum CodingKeys: String, CodingKey {
      case name = "Name"
      case id = "Pid"
      case path = "RealAppName"
    }

    init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      name = try container.decode(String.self, forKey: .name).bounded(to: 1000)
      id = try container.decode(Int.self, forKey: .id)
      path = GoIOS.comparable(try container.decode(String.self, forKey: .path))
    }
  }

  /// The iPhone writes the same directory with and without the link `/var`. The same letter can also
  /// have two forms, so this uses one of them.
  private static func comparable(_ path: String) -> String {
    let path = path.bounded(to: 4000).decomposedStringWithCanonicalMapping
    return path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : path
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

  /// What decides whether the iPhone fits a job and can run it now.
  struct DeviceInfo: Decodable, Hashable {
    /// Such as `iPhone16,1`.
    let model: String
    let version: String
    /// Whether the iPhone needs its passcode before it can start an app.
    let isLocked: Bool

    private enum CodingKeys: String, CodingKey {
      case model = "ProductType"
      case version = "ProductVersion"
      case isLocked = "PasswordProtected"
    }
  }

  func info(timeout: Duration) async throws -> DeviceInfo {
    try await answer(DeviceInfo.self, ["info"], timeout: timeout)
  }

  /// Whether a developer disk image is mounted. Without one, no test can start.
  func hasDeveloperImage(timeout: Duration) async throws -> Bool {
    struct Record: Decodable {
      let msg: String
    }
    let result = try await run(process, ["image", "list"], timeout: timeout)
    try check(result, "image")
    // go-ios writes the answer to its log.
    return result.log.split(separator: UInt8(ascii: "\n"))
      .contains { (try? JSONDecoder().decode(Record.self, from: $0))?.msg == "image signature" }
  }

  /// Asks the iPhone to trust this PC. A person has to accept on the iPhone.
  func pair(timeout: Duration) async throws { try await command(["pair"], timeout: timeout) }

  /// The only certificate that go-ios trusts for a connection to a server.
  struct Trust {
    let file: URL
    let emptyDirectory: URL
  }

  func mountImage(_ image: URL, trust: Trust, timeout: Duration) async throws {
    var environment = Self.environment(udid: udid, directory: process.directory)
    environment["SSL_CERT_FILE"] = trust.file.path(percentEncoded: false)
    environment["SSL_CERT_DIR"] = trust.emptyDirectory.path(percentEncoded: false)
    let process = ChildProcess(
      executable: process.executable, environment: environment, directory: process.directory,
      maximumBytes: process.maximumBytes)
    let path = image.path(percentEncoded: false)
    let result = try await run(process, ["image", "mount", "--path=\(path)"], timeout: timeout)
    try check(result, "image")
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
  ///   - swiftTesting: The settings, if the test bundle uses Swift Testing. Check them with
  ///     `checkForSwiftTesting()` first.
  func runTests(
    _ xctestrun: URL, in directory: URL, testLog: URL, swiftTesting: XCTestRunFile? = nil,
    timeout: Duration
  ) async throws -> GoIOSTestOutput {
    let process = ChildProcess(
      executable: process.executable,
      environment: Self.environment(udid: udid, directory: directory), directory: directory,
      maximumBytes: process.maximumBytes)
    var arguments = [
      "runxctest", "--xctestrun-file-path=\(xctestrun.path(percentEncoded: false))",
    ]
    if let settings = swiftTesting {
      // `runxctest` gives no variable to a unit test. Without this one, a failed assertion of XCTest in
      // a test of Swift Testing would only be a warning, and the test would pass.
      arguments = [
        "runtest", "--xctest", "--test-runner-bundle-id=\(settings.testHost)",
        "--xctest-config=\(settings.testBundleName).xctest",
        "--env=SWIFT_TESTING_XCTEST_INTEROP_MODE=\(settings.interopMode)",
      ]
    }
    arguments.append("--log-output=\(testLog.path(percentEncoded: false))")
    let result = try await run(process, arguments, timeout: timeout)
    // The run has ended in time, so its result counts. Reading takes some seconds at most.
    let deadline = ContinuousClock.now + .seconds(60)
    let found = try await swiftTestingOutput(
      in: testLog, module: swiftTesting?.testBundleName ?? "", deadline)
    var output = GoIOSTestOutput(
      exitCode: result.exitCode, standardOutput: result.output, log: result.log,
      testLog: try end(of: testLog, before: found?.start), udid: udid)
    output.swiftTesting =
      switch (swiftTesting != nil, found) {
      case (true, let found?): .found(found.output)
      case (true, nil): .missing
      // Such as tests in a framework, which nobody has looked for.
      case (false, let found?): .unexpected(found.output)
      case (false, nil): nil
      }
    return output
  }

  private func swiftTestingOutput(
    in testLog: URL, module: String, _ deadline: ContinuousClock.Instant
  ) async throws -> (output: SwiftTestingOutput, start: UInt64)? {
    let path = testLog.path(percentEncoded: false)
    guard try FileDescriptor.exists(path) else { return nil }
    let file = try FileDescriptor.openForReading(path).takeHandle()
    defer { try? file.close() }
    return try await SwiftTestingOutput.read(file, module: module, deadline: deadline)
  }

  /// The file is missing if no test started.
  ///
  /// - Parameter limit: Where something else begins that is not of interest.
  private func end(of testLog: URL, before limit: UInt64?) throws -> Data {
    let path = testLog.path(percentEncoded: false)
    guard try FileDescriptor.exists(path) else { return Data() }
    let file = try FileDescriptor.openForReading(path).takeHandle()
    let end = try limit ?? file.seekToEnd()
    let size = min(end, UInt64(XCTestSummary.relevantBytes))
    try file.seek(toOffset: end - size)
    return try file.read(upToCount: Int(size)) ?? Data()
  }

  // MARK: Running

  private func answer<Answer: Decodable>(
    _ type: Answer.Type, _ arguments: [String], timeout: Duration
  ) async throws -> Answer {
    let output = try await command(arguments, timeout: timeout)
    do { return try JSONDecoder().decode(type, from: output) } catch {
      throw Problem.unreadable(command: arguments[0])
    }
  }

  /// Runs a command whose exit code says whether it worked.
  @discardableResult
  private func command(_ arguments: [String], timeout: Duration) async throws -> Data {
    let result = try await run(process, arguments, timeout: timeout)
    try check(result, arguments[0])
    return result.output
  }

  private func check(
    _ result: (exitCode: Int32, output: Data, log: Data), _ command: String
  ) throws {
    guard result.exitCode == 0 else {
      throw Problem.failed("go-ios \(command) failed\(Self.reason(in: result.log, udid: udid))")
    }
  }

  /// The last error in the log, without the identifier of the iPhone.
  static func reason(in log: Data, udid: String) -> String {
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
    // Without the identifier, nothing could be hidden.
    return udid.isEmpty ? "" : ": " + text.hidingIdentifier(udid).bounded(to: 500)
  }

  /// For the results and answers, but not for the log, which can be larger.
  private static let maximumOutput = 64 << 20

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
      // Reading results with many small tests needs more than ten times their size.
      let size = try FileManager.default.attributesOfItem(
        atPath: output.path(percentEncoded: false))[.size]
      guard let size = size as? Int, size <= Self.maximumOutput else {
        throw Problem.tooMuchOutput
      }
      return (code, try Data(contentsOf: output), try Data(contentsOf: log))
    case .signalled(let signal):
      throw Problem.failed("Signal \(signal) ended go-ios \(arguments[0])")
    case .timedOut: throw Problem.timedOut
    case .tooMuchOutput: throw Problem.tooMuchOutput
    case .cancelled: throw CancellationError()
    }
  }
}
