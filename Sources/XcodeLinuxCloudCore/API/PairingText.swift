import Foundation

/// The block of text that the owner carries from the coordinator to a new client (ADR-0007).
///
/// Whoever has it can present the secret in it once, so nobody else may see it.
public struct PairingText: Sendable {
  public let address: String
  public let port: Int
  /// The certificate of the coordinator as PEM. The client trusts exactly this one.
  public let certificate: String
  public let secret: Secret

  private static let begin = "-----BEGIN XLC PAIRING-----"
  private static let end = "-----END XLC PAIRING-----"
  private static let maximumLength = 16 * 1024

  private struct Content: Codable {
    let formatVersion: Int
    let address: String
    let port: Int
    let certificate: String
    let secret: String
  }

  public init(address: String, port: Int, certificate: String, secret: Secret) {
    self.address = address
    self.port = port
    self.certificate = certificate
    self.secret = secret
  }

  public var text: String {
    get throws {
      let content = Content(
        formatVersion: 1, address: address, port: port, certificate: certificate,
        secret: secret.text)
      let encoder = JSONEncoder()
      encoder.outputFormatting = .sortedKeys
      let lines = try encoder.encode(content).base64EncodedString(options: [
        .lineLength64Characters, .endLineWithLineFeed,
      ])
      return [Self.begin, lines, Self.end].joined(separator: "\n")
    }
  }

  /// Reads the block, also with other text around it. Returns `nil` if it is damaged.
  public init?(text: String) {
    guard text.utf8.count <= Self.maximumLength,
      let begin = text.range(of: Self.begin),
      let end = text.range(of: Self.end, range: begin.upperBound..<text.endIndex)
    else { return nil }
    let lines = text[begin.upperBound..<end.lowerBound].filter { !$0.isWhitespace }
    guard let data = Data(base64Encoded: String(lines)),
      let content = try? JSONDecoder().decode(Content.self, from: data),
      content.formatVersion == 1, (1...65535).contains(content.port),
      let secret = Secret(text: content.secret)
    else { return nil }
    self.init(
      address: content.address, port: content.port, certificate: content.certificate,
      secret: secret)
  }
}
