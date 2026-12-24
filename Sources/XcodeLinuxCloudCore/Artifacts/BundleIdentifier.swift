/// The bundle identifier of an app.
///
/// It is passed to command-line tools, so it can never look like an option.
public struct BundleIdentifier: Hashable, Sendable, Codable, CustomStringConvertible {
  public let string: String

  /// Fails unless the identifier starts with an ASCII letter or digit and contains only ASCII
  /// letters, digits, `-`, `_`, and `.`.
  public init?(_ string: String) {
    func isAlphanumeric(_ byte: UInt8) -> Bool {
      (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }
    guard let first = string.utf8.first, isAlphanumeric(first), string.utf8.count <= 255,
      string.utf8.allSatisfy({ byte in
        isAlphanumeric(byte) || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_")
          || byte == UInt8(ascii: ".")
      })
    else { return nil }
    self.string = string
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    guard let identifier = BundleIdentifier(try container.decode(String.self)) else {
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "Not a bundle identifier")
    }
    self = identifier
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(string)
  }

  public var description: String { string }
}
