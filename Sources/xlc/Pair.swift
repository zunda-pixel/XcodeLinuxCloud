import ArgumentParser
import Foundation
import XcodeLinuxCloudClient
import XcodeLinuxCloudCore

struct Pair: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Pairs this machine with a coordinator.",
    discussion: """
      Run "xlc-coordinator pair" on the PC first, and give its text to this command on standard \
      input. The text contains a secret, so it cannot be an argument.
      """)

  @Option(help: "How the coordinator shows this machine. The default is its host name.")
  var name: MachineName?

  func run() async throws {
    let store = PairingStore.standard(environment: ProcessInfo.processInfo.environment)
    // Before anything is typed. A second pairing would leave a token that nobody uses.
    guard try store.load() == nil else { throw ClientFailure.alreadyPaired }
    let name = try name ?? Self.hostName()
    if isatty(STDIN_FILENO) == 1 { show("Paste the text that the PC shows, and press Return:") }
    guard let text = PairingText(text: Self.readText()) else {
      throw ValidationError(
        """
        This is not a complete pairing text. Copy it again from "-----BEGIN" to the last dashes, \
        without quotes or changed characters.
        """)
    }
    let coordinator = PairedCoordinator(text)
    let token = try await CoordinatorConnection.withConnection(to: coordinator) { connection in
      let token = try await connection.pair(text.secret, name: name) { code in
        show(
          """

          Type this code on the PC:

              \(code)

          Waiting for the PC ...
          """)
      }
      // The coordinator revokes a token that is not used soon, and storing it can take long.
      _ = try await connection.jobs(token: token)
      return token
    }
    do {
      try store.save(coordinator, token: token)
    } catch {
      FileHandle.standardError.write(
        Data("The token could not be stored. Revoke it on the PC.\n".utf8))
      throw error
    }
    show("This machine is paired.")
  }

  /// Reads until the end of the block, so that the user does not have to end the input.
  private static func readText() -> String {
    var text = ""
    while text.utf8.count < 32 * 1024, let line = readLine(strippingNewline: false) {
      text += line
      if line.contains("-----END XLC PAIRING-----") { break }
    }
    return text
  }

  private static func hostName() throws -> MachineName {
    guard let name = MachineName(ProcessInfo.processInfo.hostName) else {
      throw ValidationError("The host name cannot be shown. Choose another one with --name.")
    }
    return name
  }
}

struct Unpair: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Forgets the coordinator and the token of this machine.")

  func run() async throws {
    try PairingStore.standard(environment: ProcessInfo.processInfo.environment).remove()
    show(
      """
      This machine is no longer paired. The coordinator still accepts the old token. Revoke it on \
      the PC with "xlc-coordinator tokens".
      """)
  }
}

extension MachineName: ExpressibleByArgument {
  public init?(argument: String) { self.init(argument) }
}
