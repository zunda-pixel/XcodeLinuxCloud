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
    // Before anything is typed, and until the end. A second pairing would leave a token that nobody
    // uses.
    let change = try store.beginChange()
    guard try change.load() == nil else { throw ClientFailure.alreadyPaired }
    let name = try name ?? Self.hostName()
    if isatty(STDIN_FILENO) == 1 { show("Paste the text that the PC shows, and press Return:") }
    // What was pasted after the text would otherwise run as commands of the shell.
    defer { if isatty(STDIN_FILENO) == 1 { tcflush(STDIN_FILENO, TCIFLUSH) } }
    guard let text = PairingText(text: Self.readText()) else {
      throw UsageError(
        """
        This is not a complete pairing text. Copy it again from "-----BEGIN" to the last dashes, \
        without quotes or changed characters.
        """)
    }
    let coordinator = PairedCoordinator(text)
    show("Asking the coordinator at \(coordinator.address) port \(coordinator.port) ...")
    try await CoordinatorConnection.withConnection(to: coordinator) { connection in
      let token = try await connection.pair(text.secret, name: name) { code in
        show(
          """

          Type this code on the PC:

              \(code)

          Waiting for the PC ...
          """)
      }
      do {
        // The coordinator revokes a token that is not used soon, and storing it can take long.
        _ = try await connection.jobs(token: token)
        try change.save(coordinator, token: token)
      } catch {
        warn(
          """
          The PC has accepted this machine, but the pairing could not be finished here. Revoke the \
          newest token on the PC with "xlc-coordinator tokens", and pair again.
          """)
        throw error
      }
    }
    show("This machine is paired.")
  }

  /// Reads until the end of the block, so that the user does not have to end the input.
  private static func readText() -> String {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while data.count < 32 * 1024 {
      // Not `FileHandle`, which ends the process if the input cannot be read, or waits for a whole
      // buffer.
      let count = read(STDIN_FILENO, &buffer, buffer.count)
      if count < 0 && errno == EINTR { continue }
      if count <= 0 { break }
      data += buffer[..<count]
      if data.range(of: Data("-----END XLC PAIRING-----".utf8)) != nil { break }
    }
    return String(decoding: data, as: UTF8.self)
  }

  private static func hostName() throws -> MachineName {
    guard let name = MachineName(ProcessInfo.processInfo.hostName) else {
      throw UsageError("The host name cannot be shown. Choose another one with --name.")
    }
    return name
  }
}

struct Unpair: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Forgets the coordinator and the token of this machine.")

  func run() async throws {
    try PairingStore.standard(environment: ProcessInfo.processInfo.environment).beginChange()
      .remove()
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
