import Foundation

/// A random value that one side chooses for one attempt to pair. It is not secret.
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

/// The short code that the client shows and that the owner types at the coordinator.
///
/// It proves that both sides took part in the same attempt. Each side computes it, and nobody sends
/// it. Both sides choose a nonce. If only the client did, somebody who knows the secret could try
/// nonces until the code equals the one on the other client.
public struct PairingCode: Hashable, Sendable, CustomStringConvertible {
  private let digits: String

  public init(secret: Secret, clientNonce: PairingNonce, coordinatorNonce: PairingNonce) {
    // The label keeps this value apart from any other use of the same secret.
    let message = Data("xlc pairing code".utf8) + clientNonce.bytes + coordinatorNonce.bytes
    let code = secret.authenticationCode(for: message)
    let number = code.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) } % 100_000_000
    digits = String(String(number + 100_000_000).dropFirst())
  }

  public var description: String { "\(digits.prefix(4)) \(digits.suffix(4))" }

  /// Compares with what the owner typed, with or without spaces.
  public func matches(typed text: String) -> Bool {
    text.filter { $0 != " " } == digits
  }
}
