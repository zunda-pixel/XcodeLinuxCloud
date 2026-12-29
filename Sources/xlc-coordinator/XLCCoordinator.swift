import ArgumentParser
import Foundation
import Logging
import XcodeLinuxCloudCommandLine
import XcodeLinuxCloudCoordinator
import XcodeLinuxCloudCore

@main
struct XLCCoordinator: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "xlc-coordinator",
    abstract: "Accepts artifacts and jobs from paired machines in the home network.",
    subcommands: [
      Setup.self, Serve.self, Pair.self, AddRunner.self, Tokens.self, ReplaceCertificate.self,
    ])

  static func main() async {
    endOnEarlySignals()
    await main(nil)
  }
}

struct DataOptions: ParsableArguments {
  @Option(name: .customLong("data"), help: "The directory that contains everything stored.")
  var path = "/var/lib/xlc-coordinator"

  func directories() throws -> Coordinator.Directories {
    try Coordinator.Directories(root: URL(filePath: path))
  }
}

struct ControlOptions: ParsableArguments {
  @Option(
    name: .customLong("control"),
    help: "The directory of the socket through which the owner controls the coordinator.")
  var path = "/run/xlc-coordinator"

  var directory: URL { URL(filePath: path) }
  func client() throws -> ControlClient {
    try refuseRoot()
    return ControlClient(directory: directory)
  }
}

struct Setup: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Creates the certificate. Run this once.")

  @OptionGroup var data: DataOptions

  func run() async throws {
    try refuseRoot()
    let identity = try Coordinator.setUp(try data.directories())
    print("Created the certificate. It is valid until \(identity.expiresAt.formatted(.iso8601)).")
  }
}

struct ReplaceCertificate: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract:
      "Revokes every token and creates a new certificate, while the coordinator is stopped.",
    discussion: """
      Use "sudo xlc-service replace-certificate" instead. It also stops and starts the services, and \
      gives the runner a new token.
      """)

  @OptionGroup var data: DataOptions

  func run() async throws {
    try refuseRoot()
    let identity = try await Coordinator.replaceCertificate(try data.directories())
    print(
      "Revoked all tokens, and created a new certificate. It is valid until "
        + "\(identity.expiresAt.formatted(.iso8601)).")
  }
}

struct Serve: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Runs the coordinator until it gets SIGTERM or SIGINT.")

  @OptionGroup var data: DataOptions
  @OptionGroup var control: ControlOptions
  @Option(
    name: .customLong("runners"),
    help: "The directory of the socket for the runner. The runner must be able to enter it.")
  var runners = "/run/xlc-coordinator-runner"
  @Option(help: "A private address of this PC. There is no default, because this opens a port.")
  var address: PrivateAddress
  @Option(help: "The port for clients.")
  var port: UInt16 = 7443

  func run() async throws {
    try refuseRoot()
    LoggingSystem.bootstrap { StreamLogHandler.standardError(label: $0) }
    let logger = Logger(label: "xlc-coordinator")
    let coordinator = try Coordinator(
      directories: try data.directories(), controlDirectory: control.directory,
      runnerDirectory: URL(filePath: runners),
      configuration: .init(address: address, port: Int(port), limits: .standard), logger: logger)
    try await coordinator.run { port in
      logger.info("Clients can connect", metadata: ["address": "\(address)", "port": "\(port)"])
    }
  }
}

/// As root, the service would have more rights than it needs, and its own user could not read what it
/// has written. The other commands could be led to a socket that only root may use.
func refuseRoot() throws {
  guard geteuid() != 0 else {
    throw ValidationError(
      "Do not run this as root. Use the user of the service: sudo -u xlc-coordinator ...")
  }
}

extension PrivateAddress: ExpressibleByArgument {
  public init?(argument: String) { self.init(argument) }
}
