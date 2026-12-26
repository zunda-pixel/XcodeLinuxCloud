import ArgumentParser
import Foundation
import Logging
import XcodeLinuxCloudCommandLine
import XcodeLinuxCloudCore
import XcodeLinuxCloudFiles
import XcodeLinuxCloudRunner

struct Serve: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Takes jobs from the coordinator on this PC until it gets SIGTERM or SIGINT.",
    discussion: """
      Start it in namespaces of its own, like "xlc-runner test". See the help of that command. The \
      developer disk image has to be mounted on the iPhone, and the iPhone must not lock itself.
      """)

  @Option(name: .customLong("go-ios"), help: "The program \"ios\" of go-ios 1.3.2.")
  var goIOS: String
  @Option(help: "The directory of the socket of the coordinator.")
  var coordinator = "/run/xlc-coordinator-runner"
  @Option(
    help: ArgumentHelp(
      "The user of the coordinator, if it is another one than yours. The token goes to nobody else.",
      valueName: "name"))
  var coordinatorUser: String?
  @Option(
    name: .customLong("token"),
    help: "The file with the token from \"xlc-coordinator add-runner\". Only you may read it.")
  var tokenFile: String

  func run() async throws {
    try checkSurroundings()
    LoggingSystem.bootstrap { StreamLogHandler.standardError(label: $0) }
    let logger = Logger(label: "xlc-runner")
    let token = try readToken()
    let directories = try Directories()
    defer { directories.remove() }
    let runner = Runner(
      connection: RunnerConnection(
        directory: URL(filePath: coordinator), token: token, owner: try owner()),
      configuration: .init(
        program: try GoIOS.verifiedCopy(of: URL(filePath: goIOS), in: directories.program),
        directory: directories.work, leases: directories.leases), logger: logger)
    let task = Task { try await runner.run() }
    try await withSignals(cancelling: task)
  }

  private func owner() throws -> uid_t {
    guard let coordinatorUser else { return geteuid() }
    guard let user = getpwnam(coordinatorUser) else {
      throw UsageError("There is no user \(coordinatorUser.neutralizedForTerminal).")
    }
    return user.pointee.pw_uid
  }

  private func readToken() throws -> Secret {
    let file: FileDescriptor
    do { file = try FileDescriptor.openForReading(tokenFile) } catch {
      throw UsageError("The file with the token cannot be read. \(error)")
    }
    let status = try file.status()
    guard status.st_uid == geteuid(), status.st_mode & 0o077 == 0 else {
      throw UsageError("Others can read the file with the token. Its mode must be 0600.")
    }
    let text = String(decoding: try file.read(upTo: 200), as: UTF8.self)
    guard let token = Secret(text: text.trimmingCharacters(in: .newlines)) else {
      throw UsageError("The file does not contain a token.")
    }
    return token
  }
}
