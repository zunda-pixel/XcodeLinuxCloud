import Foundation

/// Writes a binary property list and keeps every string as it is.
///
/// Not one of the writers of Foundation, as of Swift 6.4.4 on Linux:
/// - `PropertyListSerialization` cannot write arrays in a program with a static Swift runtime, which is
///   what the owner installs (https://github.com/zunda-pixel/XcodeLinuxCloud/issues/71).
/// - `PropertyListEncoder` writes two strings that Swift considers equal only once. If they have
///   different characters, such as "é" and "e" with an accent, one of them changes.
struct BinaryPropertyListWriter {
  private static let referenceSize = 4
  private static let offsetSize = 8

  /// In the order in which they refer to each other. The first one is the root.
  private var objects: [Data] = []

  static func data(for value: PropertyListValue) throws(PropertyListValue.WritingError) -> Data {
    var writer = BinaryPropertyListWriter()
    _ = try writer.add(value)
    var data = BinaryPropertyListReader.header
    var offsets = Data()
    for object in writer.objects {
      offsets.append(data.count, size: offsetSize)
      data.append(object)
    }
    let table = data.count
    data.append(offsets)
    data.append(contentsOf: [0, 0, 0, 0, 0, 0, UInt8(offsetSize), UInt8(referenceSize)])
    data.append(writer.objects.count, size: 8)
    data.append(0, size: 8)
    data.append(table, size: 8)
    return data
  }

  /// Returns the index of the new object.
  private mutating func add(
    _ value: PropertyListValue
  ) throws(PropertyListValue.WritingError) -> Int {
    let index = objects.count
    objects.append(Data())
    var object = Data()
    switch value {
    case .boolean(let value):
      object.append(value ? 0x09 : 0x08)
    case .integer(let value):
      object.append(0x13)
      object.append(value, size: 8)
    case .real(let value):
      object.append(0x23)
      object.append(Int(bitPattern: UInt(value.bitPattern)), size: 8)
    case .string(let value):
      if value.utf8.allSatisfy({ $0 < 0x80 }) {
        object.append(kind: 0x50, count: value.utf8.count)
        object.append(contentsOf: value.utf8)
      } else {
        object.append(kind: 0x60, count: value.utf16.count)
        for unit in value.utf16 { object.append(Int(unit), size: 2) }
      }
    case .array(let values):
      object.append(kind: 0xA0, count: values.count)
      for value in values { object.append(try add(value), size: Self.referenceSize) }
    case .dictionary(let values):
      let values = values.sorted { $0.key < $1.key }
      object.append(kind: 0xD0, count: values.count)
      for (key, _) in values { object.append(try add(.string(key)), size: Self.referenceSize) }
      for (_, value) in values { object.append(try add(value), size: Self.referenceSize) }
    case .other:
      throw .unknownValue
    }
    objects[index] = object
    return index
  }
}

extension Data {
  /// Appends an integer with the most significant byte first.
  fileprivate mutating func append(_ value: Int, size: Int) {
    for shift in (0..<size).reversed() {
      append(UInt8(truncatingIfNeeded: value >> (8 * shift)))
    }
  }

  /// Appends the first byte of an object and the number of its elements.
  fileprivate mutating func append(kind: UInt8, count: Int) {
    if count < 0x0F {
      append(kind | UInt8(count))
    } else {
      append(contentsOf: [kind | 0x0F, 0x13])
      append(count, size: 8)
    }
  }
}
