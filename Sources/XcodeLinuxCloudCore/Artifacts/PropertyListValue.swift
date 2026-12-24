import Foundation

/// A property list of unknown structure, read from untrusted data.
enum PropertyListValue: Hashable, Sendable {
  case boolean(Bool)
  case integer(Int)
  case real(Double)
  case string(String)
  case array([PropertyListValue])
  case dictionary([String: PropertyListValue])
  /// A date or data. No setting that we read has this type.
  case other

  enum ReadingError: Error {
    case tooLarge
    case tooDeep
    case malformed
  }

  static let maximumBytes = 4 << 20
  static let maximumDepth = 32

  /// Reads an XML or binary property list.
  ///
  /// On Linux with Swift 6.4.4, `PropertyListDecoder` overflows the stack on deeply nested data.
  /// `PropertyListSerialization` refuses such data, but it needs exponential time for a binary list
  /// whose arrays share elements. Neither may see untrusted data that was not checked first.
  init(untrusted data: Data) throws(ReadingError) {
    guard data.count <= Self.maximumBytes else { throw .tooLarge }
    if data.starts(with: BinaryPropertyListReader.header) {
      var reader = try BinaryPropertyListReader(data)
      self = try reader.root()
      return
    }
    var format = PropertyListSerialization.PropertyListFormat.xml
    guard let content = try? PropertyListSerialization.propertyList(from: data, format: &format),
      format == .xml
    else { throw .malformed }
    guard Self.isShallow(content, remainingDepth: Self.maximumDepth) else { throw .tooDeep }
    do {
      self = try PropertyListDecoder().decode(XMLValue.self, from: data).value
    } catch {
      throw .malformed
    }
  }

  private static func isShallow(_ content: Any, remainingDepth: Int) -> Bool {
    let children: [Any]
    if let array = content as? [Any] {
      children = array
    } else if let dictionary = content as? [String: Any] {
      children = Array(dictionary.values)
    } else {
      return true
    }
    return remainingDepth > 0
      && children.allSatisfy { isShallow($0, remainingDepth: remainingDepth - 1) }
  }

  /// Decodes an XML list whose depth is known to be safe.
  private struct XMLValue: Decodable {
    let value: PropertyListValue

    init(from decoder: any Decoder) throws {
      let container = try decoder.singleValueContainer()
      if let value = try? container.decode(Bool.self) {
        self.value = .boolean(value)
      } else if let value = try? container.decode(Int.self) {
        self.value = .integer(value)
      } else if let value = try? container.decode(Double.self) {
        self.value = .real(value)
      } else if let value = try? container.decode(String.self) {
        self.value = .string(value)
      } else if let value = try? container.decode([XMLValue].self) {
        self.value = .array(value.map(\.value))
      } else if let value = try? container.decode([String: XMLValue].self) {
        self.value = .dictionary(value.mapValues(\.value))
      } else {
        self.value = .other
      }
    }
  }

  var string: String? {
    if case .string(let value) = self { value } else { nil }
  }

  var array: [PropertyListValue]? {
    if case .array(let value) = self { value } else { nil }
  }

  var dictionary: [String: PropertyListValue]? {
    if case .dictionary(let value) = self { value } else { nil }
  }

  var isEmpty: Bool {
    switch self {
    case .string(let value): value.isEmpty
    case .array(let value): value.isEmpty
    case .dictionary(let value): value.isEmpty
    case .boolean, .integer, .real, .other: false
    }
  }
}
