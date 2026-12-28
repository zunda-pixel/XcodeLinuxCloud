import ArgumentParser
import Foundation
import XcodeLinuxCloudClient

/// Ends this process if one of these signals arrives before it handles them. Call this first.
///
/// That is what happens anyway, except for the first process of a PID namespace, such as a service
/// with `PrivatePIDs=`. The kernel drops every signal that such a process does not handle, and
/// stopping the service would take until its timeout.
package func endOnEarlySignals() {
  guard getpid() == 1 else { return }
  for number in [SIGINT, SIGTERM] {
    signal(number) { _ in _exit(CommandStatus.cancelled) }
  }
}

/// Runs the command that the arguments name, and chooses the exit code for every error. Swift
/// Argument Parser would end with 1 for most of them, which would look like a failed test (ADR-0002).
package func run<Root: AsyncParsableCommand>(_ root: Root.Type) async {
  prepareStreams()
  do {
    var command = try Root.parseAsRoot()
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
    switch Root.exitCode(for: error) {
    case .success: show(Root.fullMessage(for: error))
    case .validationFailure:
      warn(Root.fullMessage(for: error))
      exit(CommandStatus.usage)
    default:
      warn("Error: \(error)")
      exit(CommandStatus.code(for: error))
    }
  }
}

/// Wrong input that the parser of the arguments cannot find.
package struct UsageError: Error {
  package let message: String

  package init(_ message: String) { self.message = message }
}
