import Foundation

/// Reads a binary property list with a limit on depth and on the size of the result.
///
/// The format lets several containers refer to the same object, so a few bytes can describe a value
/// of any size, or one that contains itself. Every visit to an object uses up part of a budget.
///
/// The reader accepts only the layout that Apple's writer produces, in which the objects follow each
/// other without gaps. Free space could hold data that makes the file mean something else to a
/// reader that falls back to another format.
struct BinaryPropertyListReader {
  static let header = Data("bplist00".utf8)
  static let trailerSize = 32
  /// Limits the objects and the bytes of strings and data in the result.
  static let maximumResultSize = 1 << 20

  private let bytes: [UInt8]
  private let offsets: [Int]
  private let referenceSize: Int
  private let rootIndex: Int
  private var budget = maximumResultSize

  init(_ data: Data) throws(PropertyListValue.ReadingError) {
    bytes = Array(data)
    guard bytes.count >= Self.header.count + Self.trailerSize else { throw .malformed }
    let trailer = bytes.count - Self.trailerSize
    let offsetSize = Int(bytes[trailer + 6])
    referenceSize = Int(bytes[trailer + 7])
    guard (1...8).contains(offsetSize), (1...8).contains(referenceSize) else { throw .malformed }
    let count = try Self.integer(bytes, at: trailer + 8, size: 8)
    rootIndex = try Self.integer(bytes, at: trailer + 16, size: 8)
    let table = try Self.integer(bytes, at: trailer + 24, size: 8)
    guard bytes[trailer..<trailer + 6].allSatisfy({ $0 == 0 }), table >= Self.header.count,
      table <= trailer, (trailer - table).isMultiple(of: offsetSize),
      count == (trailer - table) / offsetSize
    else { throw .malformed }
    var offsets: [Int] = []
    for index in 0..<count {
      let offset = try Self.integer(bytes, at: table + index * offsetSize, size: offsetSize)
      guard offset >= Self.header.count, offset < table else { throw .malformed }
      offsets.append(offset)
    }
    self.offsets = offsets
    try checkLayout(end: table)
  }

  private func checkLayout(end: Int) throws(PropertyListValue.ReadingError) {
    var position = Self.header.count
    for offset in offsets {
      guard offset == position else { throw .malformed }
      position += try size(ofObjectAt: offset)
      guard position <= end else { throw .malformed }
    }
    guard position == end else { throw .malformed }
  }

  private func size(ofObjectAt offset: Int) throws(PropertyListValue.ReadingError) -> Int {
    let low = Int(bytes[offset] & 0x0F)
    switch bytes[offset] >> 4 {
    case 0x0: return 1
    case 0x1, 0x2:
      guard low <= 3 else { throw .malformed }
      return 1 + (1 << low)
    case 0x3:
      guard low == 3 else { throw .malformed }
      return 9
    case 0x4, 0x5: return try contentEnd(low, offset, elementSize: 1)
    case 0x6: return try contentEnd(low, offset, elementSize: 2)
    case 0xA: return try contentEnd(low, offset, elementSize: referenceSize)
    case 0xD: return try contentEnd(low, offset, elementSize: 2 * referenceSize)
    default: throw .malformed
    }
  }

  private func contentEnd(
    _ low: Int, _ offset: Int, elementSize: Int
  ) throws(PropertyListValue.ReadingError) -> Int {
    let (count, start) = try length(low, after: offset)
    return start - offset + count * elementSize
  }

  mutating func root() throws(PropertyListValue.ReadingError) -> PropertyListValue {
    try object(rootIndex, remainingDepth: PropertyListValue.maximumDepth)
  }

  private mutating func object(
    _ index: Int, remainingDepth: Int
  ) throws(PropertyListValue.ReadingError) -> PropertyListValue {
    guard offsets.indices.contains(index) else { throw .malformed }
    try spend(1)
    let offset = offsets[index]
    let marker = bytes[offset]
    let low = Int(marker & 0x0F)
    switch marker >> 4 {
    case 0x0:
      switch marker {
      case 0x08: return .boolean(false)
      case 0x09: return .boolean(true)
      default: throw .malformed
      }
    case 0x1:
      guard low <= 3 else { throw .malformed }
      return .integer(try signedInteger(at: offset + 1, size: 1 << low))
    case 0x2:
      switch low {
      case 2:
        let bits = try Self.unsignedInteger(bytes, at: offset + 1, size: 4)
        return .real(Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits))))
      case 3:
        return .real(
          Double(bitPattern: try Self.unsignedInteger(bytes, at: offset + 1, size: 8)))
      default: throw .malformed
      }
    case 0x3:
      return .other
    case 0x4:
      // Nobody needs the content, but Foundation copies it for every reference.
      let (count, start) = try length(low, after: offset)
      _ = try slice(at: start, count: count, elementSize: 1)
      return .other
    case 0x5:
      let (count, start) = try length(low, after: offset)
      let content = try slice(at: start, count: count, elementSize: 1)
      guard content.allSatisfy({ $0 < 0x80 }) else { throw .malformed }
      return .string(String(decoding: content, as: UTF8.self))
    case 0x6:
      let (count, start) = try length(low, after: offset)
      let content = Array(try slice(at: start, count: count, elementSize: 2))
      let units = stride(from: 0, to: content.count, by: 2).map {
        UInt16(content[$0]) << 8 | UInt16(content[$0 + 1])
      }
      let string = String(decoding: units, as: UTF16.self)
      // Decoding replaces a lone surrogate, which would hide that the name was invalid.
      guard string.utf16.elementsEqual(units), string.hasBoundedMarks else { throw .malformed }
      return .string(string)
    case 0xA:
      guard remainingDepth > 0 else { throw .tooDeep }
      let (count, start) = try length(low, after: offset)
      var values: [PropertyListValue] = []
      for reference in try references(at: start, count: count) {
        values.append(try object(reference, remainingDepth: remainingDepth - 1))
      }
      return .array(values)
    case 0xD:
      guard remainingDepth > 0 else { throw .tooDeep }
      let (count, start) = try length(low, after: offset)
      guard count <= PropertyListValue.maximumKeys else { throw .tooLarge }
      let keys = try references(at: start, count: count)
      let values = try references(at: start + count * referenceSize, count: count)
      var result: [String: PropertyListValue] = [:]
      for (key, value) in zip(keys, values) {
        guard case .string(let name) = try object(key, remainingDepth: 0) else { throw .malformed }
        let value = try object(value, remainingDepth: remainingDepth - 1)
        // Two readers could choose a different value for the same key.
        guard result.updateValue(value, forKey: name) == nil else { throw .malformed }
      }
      return .dictionary(result)
    default:
      throw .malformed
    }
  }

  private mutating func spend(_ amount: Int) throws(PropertyListValue.ReadingError) {
    guard amount <= budget else { throw .tooLarge }
    budget -= amount
  }

  /// Reads the length of a string or container and the position of its content.
  private func length(
    _ low: Int, after offset: Int
  ) throws(PropertyListValue.ReadingError) -> (count: Int, start: Int) {
    guard low == 0x0F else { return (low, offset + 1) }
    guard offset + 1 < bytes.count, bytes[offset + 1] >> 4 == 0x1 else { throw .malformed }
    let exponent = Int(bytes[offset + 1] & 0x0F)
    guard exponent <= 3 else { throw .malformed }
    let size = 1 << exponent
    let count = try Self.integer(bytes, at: offset + 2, size: size)
    // Nothing can hold more elements than the data has bytes. This also prevents an overflow below.
    guard count <= bytes.count else { throw .malformed }
    return (count, offset + 2 + size)
  }

  private mutating func slice(
    at start: Int, count: Int, elementSize: Int
  ) throws(PropertyListValue.ReadingError) -> ArraySlice<UInt8> {
    let size = count * elementSize
    guard start <= bytes.count, size <= bytes.count - start else { throw .malformed }
    try spend(size)
    return bytes[start..<start + size]
  }

  private mutating func references(
    at start: Int, count: Int
  ) throws(PropertyListValue.ReadingError) -> [Int] {
    _ = try slice(at: start, count: count, elementSize: referenceSize)
    var references: [Int] = []
    for index in 0..<count {
      references.append(
        try Self.integer(bytes, at: start + index * referenceSize, size: referenceSize))
    }
    return references
  }

  /// Only eight-byte integers have a sign.
  private func signedInteger(
    at offset: Int, size: Int
  ) throws(PropertyListValue.ReadingError) -> Int {
    let value = try Self.unsignedInteger(bytes, at: offset, size: size)
    return Int(truncatingIfNeeded: value)
  }

  private static func integer(
    _ bytes: [UInt8], at offset: Int, size: Int
  ) throws(PropertyListValue.ReadingError) -> Int {
    guard let value = Int(exactly: try unsignedInteger(bytes, at: offset, size: size)) else {
      throw .malformed
    }
    return value
  }

  private static func unsignedInteger(
    _ bytes: [UInt8], at offset: Int, size: Int
  ) throws(PropertyListValue.ReadingError) -> UInt64 {
    guard offset >= 0, offset <= bytes.count, size <= bytes.count - offset else {
      throw .malformed
    }
    return bytes[offset..<offset + size].reduce(0) { $0 << 8 | UInt64($1) }
  }
}
