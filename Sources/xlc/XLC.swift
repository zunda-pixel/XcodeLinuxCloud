import ArgumentParser
import Foundation
import XcodeLinuxCloudClient
import XcodeLinuxCloudCore

struct XLC: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "xlc",
    abstract: "Runs tests on an iPhone that is connected to a Linux PC.",
    subcommands: [Pair.self, Unpair.self, Submit.self, Jobs.self, Status.self, Cancel.self])
}

/// Chooses the exit code for every error. Swift Argument Parser would end with 1 for most of them,
/// which would look like a failed test (ADR-0002).
@main
enum Main {
  static func main() async {
    prepareStreams()
    do {
      var command = try XLC.parseAsRoot()
      if var command = command as? any AsyncParsableCommand {
        try await command.run()
      } else {
        try command.run()
      }
    } catch let code as ExitCode {
      exit(code.rawValue)
    } catch let error as UsageError {
      warn("Error: \(error.message)")
      exit(CommandStatus.usage)
    } catch {
      switch XLC.exitCode(for: error) {
      case .success: show(XLC.fullMessage(for: error))
      case .validationFailure:
        warn(XLC.fullMessage(for: error))
        exit(CommandStatus.usage)
      default:
        warn("Error: \(error)")
        exit(CommandStatus.code(for: error))
      }
    }
  }
}

/// Wrong input that the parser of the arguments cannot find.
struct UsageError: Error {
  let message: String

  init(_ message: String) { self.message = message }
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
