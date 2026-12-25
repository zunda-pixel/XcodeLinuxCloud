import ArgumentParser
import Foundation
import XcodeLinuxCloudClient
import XcodeLinuxCloudCore

struct XLC: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "xlc",
    abstract: "Runs tests on an iPhone that is connected to a Linux PC.",
    subcommands: [Pair.self, Unpair.self, Jobs.self, Status.self, Cancel.self])
}

/// Chooses the exit code for every error. Swift Argument Parser would end with 1 for most of them,
/// which would look like a failed test (ADR-0002).
@main
enum Main {
  static func main() async {
    do {
      var command = try XLC.parseAsRoot()
      if var command = command as? any AsyncParsableCommand {
        try await command.run()
      } else {
        try command.run()
      }
    } catch let code as ExitCode {
      Foundation.exit(code.rawValue)
    } catch {
      let code = XLC.exitCode(for: error)
      // Help, or wrong usage.
      if code == .success || code == .validationFailure { XLC.exit(withError: error) }
      FileHandle.standardError.write(Data("Error: \(error)\n".utf8))
      Foundation.exit(CommandStatus.code(for: error))
    }
  }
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

/// Prints at once, also if the output is not a terminal.
func show(_ text: String) {
  print(text)
  fflush(nil)
}
