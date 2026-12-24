import Foundation

/// A random value that a client chooses for one attempt to pair. It is not secret.
public struct PairingNonce: Hashable, Sendable {
  private static let byteCount = 32

  let bytes: [UInt8]

  public init() {
    var generator = SystemRandomNumberGenerator()
    bytes = (0..<Self.byteCount).map { _ in generator.next() }
  }

  public init?(text: String) {
    guard let bytes = Hexadecimal.bytes(text), bytes.count == Self.byteCount else { return nil }
    self.bytes = bytes
  }

  public var text: String { Hexadecimal.text(bytes) }
}

/// The short code that both machines show, so that the owner can see that they talk to each other.
///
/// Each side computes it. It must never be sent, because a code that came from the other side
/// would prove nothing.
public struct PairingCode: Hashable, Sendable, CustomStringConvertible {
  public let description: String

  public init(secret: Secret, nonce: PairingNonce) {
    // The label keeps this value apart from any other use of the same secret.
    let code = secret.authenticationCode(for: Data("xlc pairing code".utf8) + nonce.bytes)
    let number = code.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 100_000_000
    let digits = String(number + 100_000_000).dropFirst()
    description = "\(digits.prefix(4)) \(digits.suffix(4))"
  }
}
