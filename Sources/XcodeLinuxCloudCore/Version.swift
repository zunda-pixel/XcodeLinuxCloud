/// A dotted numeric version, such as an iOS or tool version. `18.1` equals `18.1.0`.
public struct Version: Hashable, Comparable, Sendable, Codable, CustomStringConvertible {
  /// The components without trailing zeros, so that equal versions have equal hashes.
  private let components: [Int]

  public init?(_ string: String) {
    let parts = string.split(separator: ".", omittingEmptySubsequences: false)
    guard (1...4).contains(parts.count) else { return nil }
    var components: [Int] = []
    for part in parts {
      // `Int` also accepts a sign, which no version has.
      guard part.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let number = Int(part) else {
        return nil
      }
      components.append(number)
    }
    while components.count > 1, components.last == 0 { components.removeLast() }
    self.components = components
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    let string = try container.decode(String.self)
    guard let version = Version(string) else {
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "Not a dotted numeric version")
    }
    self = version
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(description)
  }

  public var description: String { components.map(String.init).joined(separator: ".") }

  public static func < (left: Version, right: Version) -> Bool {
    left.components.lexicographicallyPrecedes(right.components)
  }
}
