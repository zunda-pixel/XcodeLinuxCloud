import ArgumentParser
import Foundation
import XcodeLinuxCloudCoordinator
import XcodeLinuxCloudCore

struct AddRunner: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Creates a token for a runner on this PC and prints it.",
    discussion: """
      The token allows taking jobs and reading their artifacts. Write it to a new file that only the \
      user of the runner can read. A file that exists already would keep its mode:

        (umask 077 && set -C && xlc-coordinator add-runner > runner-token)
      """)

  @OptionGroup var control: ControlOptions
  @Option(help: "The name in the list of tokens.")
  var name = "Runner"

  func run() async throws {
    guard let name = MachineName(name) else { throw ValidationError("This name is not allowed.") }
    // A terminal keeps what it shows, and others may see it.
    guard isatty(STDOUT_FILENO) == 0 else {
      throw ValidationError("The token is secret. Write it to a file, as the help shows.")
    }
    print(try await control.client().addRunner(named: name).text)
  }
}
