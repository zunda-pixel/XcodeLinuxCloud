import Foundation

/// A property list of unknown structure, read from untrusted data.
package enum PropertyListValue: Hashable, Sendable {
  case boolean(Bool)
  case integer(Int)
  case real(Double)
  case string(String)
  case array([PropertyListValue])
  case dictionary([String: PropertyListValue])
  /// A date or data. No setting that we read has this type.
  case other

  package enum ReadingError: Error {
    case tooLarge
    case tooDeep
    case malformed
    /// Foundation reads something else from the same data.
    case ambiguous
  }

  package static let maximumBytes = 4 << 20
  static let maximumDepth = 32
  /// For one dictionary. Foundation looks only at parts of a long key when it chooses a place for it,
  /// so many similar keys would take a time that grows with the square of their number.
  static let maximumKeys = 2000

  /// Reads an XML or binary property list.
  ///
  /// Foundation's readers must not see untrusted data first. With Swift 6.4.4 on Linux, small files
  /// make them crash or run for minutes. Our own readers are strict and have limits. Foundation then
  /// reads the accepted data again, and the results must agree, because iOS and Xcode use the same
  /// family of readers.
  package init(untrusted data: Data) throws(ReadingError) {
    guard data.count <= Self.maximumBytes else { throw .tooLarge }
    let isBinary = data.starts(with: BinaryPropertyListReader.header)
    if isBinary {
      var reader = try BinaryPropertyListReader(data)
      self = try reader.root()
    } else {
      var reader = XMLPropertyListReader(data)
      self = try reader.root()
    }
    var format = PropertyListSerialization.PropertyListFormat.openStep
    guard let other = try? PropertyListSerialization.propertyList(from: data, format: &format),
      format == (isBinary ? .binary : .xml), agrees(with: other)
    else { throw .ambiguous }
  }

  /// Whether another reader found the same structure and the same strings, and no strange dates.
  private func agrees(with other: Any) -> Bool {
    switch self {
    case .string(let value):
      return (other as? String)?.utf8.elementsEqual(value.utf8) == true
    case .array(let values):
      guard let others = other as? [Any], others.count == values.count else { return false }
      return zip(values, others).allSatisfy { $0.agrees(with: $1) }
    case .dictionary(let values):
      guard let others = other as? [String: Any], others.count == values.count else { return false }
      return others.allSatisfy { key, other in
        guard let index = values.index(forKey: key) else { return false }
        return values[index].key.utf8.elementsEqual(key.utf8)
          && values[index].value.agrees(with: other)
      }
    case .boolean, .integer, .real, .other:
      // From the year 1 to 9999. Others do not exist in RFC 3339, which go-ios uses for its output.
      if let date = other as? Date {
        return (-62_135_596_800..<253_402_300_800).contains(date.timeIntervalSince1970)
      }
      return !(other is String || other is [Any] || other is [String: Any])
    }
  }

  package var string: String? {
    if case .string(let value) = self { value } else { nil }
  }

  package var array: [PropertyListValue]? {
    if case .array(let value) = self { value } else { nil }
  }

  package var dictionary: [String: PropertyListValue]? {
    if case .dictionary(let value) = self { value } else { nil }
  }

  /// Whether every number in it exists in JSON.
  var isFinite: Bool {
    switch self {
    case .real(let value): value.isFinite
    case .array(let values): values.allSatisfy(\.isFinite)
    case .dictionary(let values): values.values.allSatisfy(\.isFinite)
    case .boolean, .integer, .string, .other: true
    }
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

extension PropertyListValue: Encodable {
  package func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .boolean(let value): try container.encode(value)
    case .integer(let value): try container.encode(value)
    case .real(let value): try container.encode(value)
    case .string(let value): try container.encode(value)
    case .array(let values): try container.encode(values)
    case .dictionary(let values): try container.encode(values)
    case .other:
      throw EncodingError.invalidValue(
        self, .init(codingPath: encoder.codingPath, debugDescription: "The value is not known."))
    }
  }
}
