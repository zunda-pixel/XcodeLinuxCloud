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
      let tokens = try await control.client().credentials()
      if tokens.isEmpty {
        try? FileHandle.standardError.write(contentsOf: Data("There are no tokens.\n".utf8))
      }
      for token in tokens {
        let date = token.issuedAt.formatted(.iso8601)
        let warning = token.isRevocationUnfinished ? "  REVOCATION NOT FINISHED, REPEAT IT" : ""
        print("\(token.id)  \(token.kind.rawValue)  \(date)\(warning)")
        // On a line of its own, because the other machine chose it. A long line would wrap and could
        // look like another token.
        print("    \(token.name)")
      }
    }
  }

  struct Revoke: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Revokes one token, closes its connections, and cancels the jobs of its client.")

    @OptionGroup var control: ControlOptions
    @Argument(help: "The ID from the list.")
    var id: String

    func run() async throws {
      guard let uuid = UUID(uuidString: id) else {
        throw ValidationError("This is not the ID of a token.")
      }
      try await control.client().revoke(CredentialID(uuid))
      print("Revoked.")
    }
  }

  struct RevokeAll: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Revokes every token, ends an open pairing, and cancels all jobs.")

    @OptionGroup var control: ControlOptions

    func run() async throws {
      try await control.client().revokeAll()
      print("Revoked all tokens.")
    }
  }
}
