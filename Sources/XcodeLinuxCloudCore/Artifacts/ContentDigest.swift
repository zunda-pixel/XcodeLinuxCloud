import Crypto
import Foundation

/// A SHA-256 digest, written as 64 lowercase hexadecimal digits.
public struct ContentDigest: Hashable, Sendable, Codable, CustomStringConvertible {
  public let hexadecimal: String

  /// Accepts only the lowercase form, so that a digest has one spelling.
  public init?(hexadecimal: String) {
    guard Hexadecimal.bytes(hexadecimal)?.count == SHA256.byteCount else { return nil }
    self.hexadecimal = hexadecimal
  }

  public init(of data: some DataProtocol) {
    self.init(SHA256.hash(data: data))
  }

  /// Takes the result of hashing a file in parts.
  public init(_ digest: SHA256.Digest) {
    hexadecimal = Hexadecimal.text(digest)
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    guard let digest = ContentDigest(hexadecimal: try container.decode(String.self)) else {
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "Not a lowercase SHA-256 digest")
    }
    self = digest
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(hexadecimal)
  }

  public var description: String { hexadecimal }
}
