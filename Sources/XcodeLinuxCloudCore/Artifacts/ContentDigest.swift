import Crypto
import Foundation

/// A SHA-256 digest, written as 64 lowercase hexadecimal digits.
public struct ContentDigest: Hashable, Sendable, Codable, CustomStringConvertible {
  public let hexadecimal: String

  /// Accepts only the lowercase form, so that a digest has one spelling.
  public init?(hexadecimal: String) {
    let isValid =
      hexadecimal.utf8.count == 64
      && hexadecimal.utf8.allSatisfy { byte in
        (0x30...0x39).contains(byte) || (0x61...0x66).contains(byte)
      }
    guard isValid else { return nil }
    self.hexadecimal = hexadecimal
  }

  public init(of data: some DataProtocol) {
    self.init(SHA256.hash(data: data))
  }

  /// Takes the result of hashing a file in parts.
  public init(_ digest: SHA256.Digest) {
    let digits = Array("0123456789abcdef".utf8)
    var text: [UInt8] = []
    for byte in digest {
      text.append(digits[Int(byte >> 4)])
      text.append(digits[Int(byte & 0x0F)])
    }
    hexadecimal = String(decoding: text, as: UTF8.self)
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
