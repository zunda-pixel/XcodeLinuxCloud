import Foundation

/// Reads the XML property lists that Apple's tools write, and nothing else.
///
/// Other readers disagree about rare XML, such as a `>` inside a quoted DOCTYPE, comments, or text
/// after the end. A file could then mean one thing here and another in go-ios. This reader refuses
/// everything that a property list does not need, so that no such difference remains.
struct XMLPropertyListReader {
  private static let declaration = Array(#"<?xml version="1.0" encoding="UTF-8"?>"#.utf8)
  private static let documentTypes = ["Apple", "Apple Computer"].map { owner in
    Array(
      (#"<!DOCTYPE plist PUBLIC "-//\#(owner)//DTD PLIST 1.0//EN" "#
        + #""http://www.apple.com/DTDs/PropertyList-1.0.dtd">"#).utf8)
  }
  private static let start = Array(#"<plist version="1.0">"#.utf8)
  private static let end = Array("</plist>".utf8)

  private let bytes: [UInt8]
  private var position = 0

  init(_ data: Data) {
    bytes = Array(data)
  }

  mutating func root() throws(PropertyListValue.ReadingError) -> PropertyListValue {
    if skip(Self.declaration) { skipWhitespace() }
    for documentType in Self.documentTypes where skip(documentType) {
      skipWhitespace()
      break
    }
    guard skip(Self.start) else { throw .malformed }
    skipWhitespace()
    guard let tag = try openingTag() else { throw .malformed }
    let value = try element(tag, remainingDepth: PropertyListValue.maximumDepth)
    skipWhitespace()
    guard skip(Self.end) else { throw .malformed }
    skipWhitespace()
    guard position == bytes.count else { throw .malformed }
    return value
  }

  private struct Tag {
    let name: String
    let isEmpty: Bool
  }

  /// Reads the rest of an element whose opening tag was just read.
  private mutating func element(
    _ tag: Tag, remainingDepth: Int
  ) throws(PropertyListValue.ReadingError) -> PropertyListValue {
    switch tag.name {
    case "true", "false":
      guard tag.isEmpty else { throw .malformed }
      return .boolean(tag.name == "true")
    case "string":
      return .string(try text(in: tag))
    case "integer":
      let text = try text(in: tag)
      let digits = text.utf8.first == UInt8(ascii: "-") ? text.utf8.dropFirst() : text.utf8[...]
      guard !digits.isEmpty, digits.allSatisfy({ (0x30...0x39).contains($0) }),
        let value = Int(text)
      else { throw .malformed }
      return .integer(value)
    case "real":
      guard let value = Double(try text(in: tag)), value.isFinite else { throw .malformed }
      return .real(value)
    case "date", "data":
      _ = try text(in: tag)
      return .other
    case "array":
      var values: [PropertyListValue] = []
      try children(of: tag, remainingDepth) {
        reader, child throws(PropertyListValue.ReadingError) in
        values.append(try reader.element(child, remainingDepth: remainingDepth - 1))
      }
      return .array(values)
    case "dict":
      var result: [String: PropertyListValue] = [:]
      try children(of: tag, remainingDepth) {
        reader, child throws(PropertyListValue.ReadingError) in
        guard child.name == "key", !child.isEmpty else { throw .malformed }
        guard result.count < PropertyListValue.maximumKeys else { throw .tooLarge }
        let key = try reader.text(in: child)
        reader.skipWhitespace()
        guard let valueTag = try reader.openingTag() else { throw .malformed }
        let value = try reader.element(valueTag, remainingDepth: remainingDepth - 1)
        // Swift treats different spellings of `é` as one key, but go-ios does not.
        guard result.updateValue(value, forKey: key) == nil else { throw .malformed }
      }
      return .dictionary(result)
    default:
      throw .malformed
    }
  }

  private mutating func children(
    of tag: Tag, _ remainingDepth: Int,
    read: (inout Self, Tag) throws(PropertyListValue.ReadingError) -> Void
  ) throws(PropertyListValue.ReadingError) {
    guard remainingDepth > 0 else { throw .tooDeep }
    if tag.isEmpty { return }
    while true {
      skipWhitespace()
      guard let child = try openingTag() else { break }
      try read(&self, child)
    }
    try close(tag)
  }

  /// Reads `<name>` or `<name/>`. Returns `nil`, without moving, in front of a closing tag.
  private mutating func openingTag() throws(PropertyListValue.ReadingError) -> Tag? {
    guard position < bytes.count, bytes[position] == UInt8(ascii: "<") else { throw .malformed }
    guard position + 1 < bytes.count else { throw .malformed }
    if bytes[position + 1] == UInt8(ascii: "/") { return nil }
    let nameStart = position + 1
    var index = nameStart
    while index < bytes.count, (0x61...0x7A).contains(bytes[index]) { index += 1 }
    let name = String(decoding: bytes[nameStart..<index], as: UTF8.self)
    position = index
    if skip(Array("/>".utf8)) { return Tag(name: name, isEmpty: true) }
    guard skip(Array(">".utf8)) else { throw .malformed }
    return Tag(name: name, isEmpty: false)
  }

  private mutating func close(_ tag: Tag) throws(PropertyListValue.ReadingError) {
    guard skip(Array("</\(tag.name)>".utf8)) else { throw .malformed }
  }

  /// Reads the text up to the closing tag and replaces character references.
  private mutating func text(in tag: Tag) throws(PropertyListValue.ReadingError) -> String {
    if tag.isEmpty { return "" }
    var content: [UInt8] = []
    while position < bytes.count, bytes[position] != UInt8(ascii: "<") {
      let byte = bytes[position]
      if byte == UInt8(ascii: "&") {
        content.append(contentsOf: Array(String(try reference()).utf8))
      } else {
        content.append(byte)
        position += 1
      }
    }
    try close(tag)
    guard let text = String(bytes: content, encoding: .utf8),
      text.utf8.elementsEqual(content), text.unicodeScalars.allSatisfy(Self.isAllowed),
      text.hasBoundedMarks
    else { throw .malformed }
    return text
  }

  private mutating func reference() throws(PropertyListValue.ReadingError) -> Unicode.Scalar {
    // The longest reference is `&#x10FFFF;`.
    let limit = min(position + 12, bytes.count)
    guard let end = bytes[position..<limit].firstIndex(of: UInt8(ascii: ";")) else {
      throw .malformed
    }
    let name = String(decoding: bytes[(position + 1)..<end], as: UTF8.self)
    position = end + 1
    switch name {
    case "amp": return "&"
    case "lt": return "<"
    case "gt": return ">"
    case "quot": return "\""
    case "apos": return "'"
    default:
      let isHexadecimal = name.hasPrefix("#x")
      let digits = name.dropFirst(isHexadecimal ? 2 : 1)
      guard name.hasPrefix("#"), digits.utf8.first != UInt8(ascii: "+"),
        let value = UInt32(digits, radix: isHexadecimal ? 16 : 10),
        let scalar = Unicode.Scalar(value)
      else { throw .malformed }
      return scalar
    }
  }

  /// Refuses characters that other readers drop or change: a carriage return, other control
  /// characters, and the byte order mark.
  private static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x09, 0x0A: true
    case 0..<0x20, 0x7F..<0xA0, 0xFEFF, 0xFFFE, 0xFFFF: false
    default: true
    }
  }

  private mutating func skip(_ expected: [UInt8]) -> Bool {
    guard bytes[position...].starts(with: expected) else { return false }
    position += expected.count
    return true
  }

  private mutating func skipWhitespace() {
    while position < bytes.count, [0x09, 0x0A, 0x20].contains(bytes[position]) { position += 1 }
  }
}
