import ArgumentParser
import Foundation
import XcodeLinuxCloudCoordinator

struct Pair: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Pairs a new client.",
    discussion: "Interrupting this command ends the pairing.")

  @OptionGroup var control: ControlOptions

  func run() async throws {
    let paired = try await control.client().pair(
      .init(
        showText: { text in
          show(
            """
            Give this text to "xlc pair" on the new machine within 10 minutes. Show it to nobody
            else. It works once.

            \(text)

            Waiting for the new machine ...
            """)
        },
        askForCode: { address, name in
          // The name comes last and has a line of its own, because the other machine chooses it.
          show(
            """

            A machine with the address \(address) wants to be paired. It calls itself:
            \(name)

            Type the code shown on your Mac. If it shows none, press Return to decline.
            """)
          // What the owner typed while they waited must not decline.
          if isatty(STDIN_FILENO) == 1 { tcflush(STDIN_FILENO, TCIFLUSH) }
          show("Code: ", terminator: "")
          let line = await Task.detached { readLine() }.value
          guard let line, !line.allSatisfy(\.isWhitespace) else { return nil }
          return line
        },
        reportWrongCode: { show("This is not the code that the machine shows. Try again.") }))
    guard let paired else {
      print("Declined. Nobody got a token.")
      throw ExitCode.failure
    }
    print("Paired. The ID of the new token is \(paired.id).")
  }
}

/// Prints at once, also if the output is not a terminal. The owner has to react to it.
private func show(_ text: String, terminator: String = "\n") {
  print(text, terminator: terminator)
  fflush(nil)
}
