import ArgumentParser
import Foundation
import XcodeLinuxCloudClient
import XcodeLinuxCloudCommandLine
import XcodeLinuxCloudCore

struct XLC: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "xlc",
    abstract: "Runs tests on an iPhone that is connected to a Linux PC.",
    subcommands: [
      Pair.self, Unpair.self, Submit.self, Jobs.self, Status.self, Wait.self, Results.self,
      Log.self,
      Cancel.self,
    ])
}

@main
enum Main {
  static func main() async { await run(XLC.self) }
}

/// Everything that a command needs to reach the coordinator.
func withCoordinator<Result: Sendable>(
  _ operation: @escaping @Sendable (CoordinatorConnection, Secret) async throws -> Result
) async throws -> Result {
  let store = PairingStore.standard(environment: ProcessInfo.processInfo.environment)
  guard let (coordinator, token) = try store.load() else { throw ClientFailure.notPaired }
  return try await CoordinatorConnection.withConnection(to: coordinator) {
    try await operation($0, token)
  }
}
