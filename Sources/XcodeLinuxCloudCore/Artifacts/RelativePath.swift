import Foundation

/// A path inside an artifact that cannot leave the artifact's directory.
///
/// Two paths are equal only if their bytes are equal. `String` treats different spellings of `é`
/// as equal, but Linux does not, and a code signature covers the exact file name.
public struct RelativePath: Hashable, Sendable, Codable, CustomStringConvertible {
  /// The path as the client wrote it. Use it unchanged when creating the file.
  public let string: String

  public static let maximumComponentBytes = 255
  public static let maximumBytes = 1024
  public static let maximumComponents = 64

  public enum Problem: Error, Hashable, Sendable {
    case empty
    case absolute
    case tooLong
    case emptyComponent
    case dotComponent
    case backslash
    case controlCharacter
    /// More combining marks in a row than any text needs.
    case tooManyMarks
  }

  public init(_ string: String) throws(Problem) {
    guard !string.isEmpty else { throw .empty }
    guard string.utf8.first != UInt8(ascii: "/") else { throw .absolute }
    guard string.utf8.count <= Self.maximumBytes else { throw .tooLong }
    for scalar in string.unicodeScalars {
      if scalar == "\\" { throw .backslash }
      if scalar.properties.generalCategory == .control { throw .controlCharacter }
    }
    guard string.hasBoundedMarks else { throw .tooManyMarks }
    // Split bytes, not characters. A combining mark after "/" would hide the separator.
    let components = string.utf8.split(
      separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
    guard components.count <= Self.maximumComponents else { throw .tooLong }
    for component in components {
      if component.isEmpty { throw .emptyComponent }
      if component.count > Self.maximumComponentBytes { throw .tooLong }
      if component.elementsEqual(".".utf8) || component.elementsEqual("..".utf8) {
        throw .dotComponent
      }
    }
    self.string = string
  }

  public init(from decoder: any Decoder) throws {
    try self.init(decoder.singleValueContainer().decode(String.self))
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(string)
  }

  public static func == (left: RelativePath, right: RelativePath) -> Bool {
    left.string.utf8.elementsEqual(right.string.utf8)
  }

  public func hash(into hasher: inout Hasher) {
    for byte in string.utf8 { hasher.combine(byte) }
    hasher.combine(UInt8.max)
  }

  /// The path for a message. Invisible characters are escaped, because they can make one name look
  /// like another.
  public var description: String { string.escapingInvisibleCharacters }

  /// Whether the last component has this extension and a name in front of it.
  package func hasName(endingIn suffix: String) -> Bool {
    let name = string.utf8.split(separator: UInt8(ascii: "/")).last ?? string.utf8[...]
    return name.count > suffix.utf8.count && name.reversed().starts(with: suffix.utf8.reversed())
  }

  /// The path of `name` inside this directory.
  public func appending(_ name: String) throws(Problem) -> RelativePath {
    try RelativePath("\(string)/\(name)")
  }

  /// The directory that contains this file, or `nil` at the top level.
  public var parent: RelativePath? {
    guard let slash = string.utf8.lastIndex(of: UInt8(ascii: "/")) else { return nil }
    return try? RelativePath(String(decoding: string.utf8[..<slash], as: UTF8.self))
  }

  /// A form in which paths that some file systems treat as the same file are equal.
  var collisionKey: [UInt8] {
    let folded = string.precomposedStringWithCanonicalMapping
      .folding(options: .caseInsensitive, locale: nil)
      .precomposedStringWithCanonicalMapping
    return Array(folded.utf8)
  }
}

extension String {
  var escapingInvisibleCharacters: String {
    var marks = MarkCounter()
    return unicodeScalars.reduce(into: "") { result, scalar in
      if marks.allows(scalar), scalar.isHarmlessInTerminal {
        result.unicodeScalars.append(scalar)
      } else {
        result += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
      }
    }
  }
}
