import ArgumentParser
import Foundation
import Logging
import XcodeLinuxCloudCoordinator
import XcodeLinuxCloudCore

@main
struct XLCCoordinator: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "xlc-coordinator",
    abstract: "Accepts artifacts and jobs from paired machines in the home network.",
    subcommands: [Setup.self, Serve.self, Pair.self, Tokens.self])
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
  var client: ControlClient { ControlClient(directory: directory) }
}

struct Setup: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Creates the certificate. Run this once.")

  @OptionGroup var data: DataOptions

  func run() async throws {
    let identity = try Coordinator.setUp(try data.directories())
    print("Created the certificate. It is valid until \(identity.expiresAt.formatted(.iso8601)).")
  }
}

struct Serve: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Runs the coordinator until it gets SIGTERM or SIGINT.")

  @OptionGroup var data: DataOptions
  @OptionGroup var control: ControlOptions
  @Option(help: "A private address of this PC. There is no default, because this opens a port.")
  var address: ListenAddress
  @Option(help: "The port for clients.")
  var port: UInt16 = 7443

  func run() async throws {
    LoggingSystem.bootstrap { StreamLogHandler.standardError(label: $0) }
    let logger = Logger(label: "xlc-coordinator")
    let coordinator = try Coordinator(
      directories: try data.directories(), controlDirectory: control.directory,
      configuration: .init(address: address, port: Int(port), limits: .standard), logger: logger)
    try await coordinator.run { port in
      logger.info("Clients can connect", metadata: ["address": "\(address)", "port": "\(port)"])
    }
  }
}

extension ListenAddress: ExpressibleByArgument {
  public init?(argument: String) { self.init(argument) }
}
