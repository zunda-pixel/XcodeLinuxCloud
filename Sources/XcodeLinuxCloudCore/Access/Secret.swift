import Crypto
import Foundation

/// 256 random bits that prove who somebody is, such as a token (ADR-0007).
///
/// Printing a secret does not reveal it. Only ``text`` does, so every use of it needs a reason.
public struct Secret: Sendable {
  private static let byteCount = 32

  /// Clears its own memory when it is no longer used. That does not cover ``text``.
  private let key: SymmetricKey

  /// Creates a new secret.
  public init() {
    key = SymmetricKey(size: .bits256)
  }

  /// Reads the form that ``text`` returns.
  public init?(text: String) {
    guard let bytes = Hexadecimal.bytes(text), bytes.count == Self.byteCount else { return nil }
    key = SymmetricKey(data: bytes)
  }

  /// The secret itself. Never put it into a log, an argument, or a URL.
  public var text: String { key.withUnsafeBytes { Hexadecimal.text($0) } }

  /// What to store instead of the secret. A slow hash would add nothing to 256 random bits.
  public var digest: ContentDigest {
    ContentDigest(key.withUnsafeBytes { SHA256.hash(data: $0) })
  }

  /// Compares in constant time, so that the time does not tell how much of a guess was right.
  public func matches(_ digest: ContentDigest) -> Bool {
    let difference = zip(self.digest.hexadecimal.utf8, digest.hexadecimal.utf8)
      .reduce(0) { $0 | ($1.0 ^ $1.1) }
    return difference == 0
  }

  func authenticationCode(for data: some DataProtocol) -> [UInt8] {
    Array(HMAC<SHA256>.authenticationCode(for: data, using: key))
  }
}

extension Secret: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
  public var description: String { "(secret)" }
  public var debugDescription: String { description }
  public var customMirror: Mirror { Mirror(self, children: [:]) }
}
