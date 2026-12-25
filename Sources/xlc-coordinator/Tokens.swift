import ArgumentParser
import Foundation
import XcodeLinuxCloudCoordinator

struct Tokens: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Lists and revokes the tokens of paired machines.",
    subcommands: [List.self, Revoke.self, RevokeAll.self], defaultSubcommand: List.self)

  struct List: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Lists all tokens.")

    @OptionGroup var control: ControlOptions

    func run() async throws {
      for token in try await control.client.credentials() {
        let date = token.issuedAt.formatted(.iso8601)
        let warning = token.isRevocationUnfinished ? "  REVOCATION NOT FINISHED, REPEAT IT" : ""
        // The name comes last, because the other machine chose it.
        print("\(token.id)  \(token.kind.rawValue)  \(date)\(warning)  \(token.name)")
      }
    }
  }

  struct Revoke: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Revokes one token and closes its connections.")

    @OptionGroup var control: ControlOptions
    @Argument(help: "The ID from the list.")
    var id: String

    func run() async throws {
      guard let uuid = UUID(uuidString: id) else {
        throw ValidationError("This is not the ID of a token.")
      }
      try await control.client.revoke(CredentialID(uuid))
      print("Revoked.")
    }
  }

  struct RevokeAll: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Revokes every token and ends an open pairing.")

    @OptionGroup var control: ControlOptions

    func run() async throws {
      try await control.client.revokeAll()
      print("Revoked all tokens.")
    }
  }
}
