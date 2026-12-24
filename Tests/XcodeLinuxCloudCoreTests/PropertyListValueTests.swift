import Foundation
import Testing

@testable import XcodeLinuxCloudCore

@Suite("Untrusted property lists")
struct PropertyListValueTests {
  static let formats: [PropertyListSerialization.PropertyListFormat] = [.xml, .binary]

  /// Builds arrays in which each one refers to the next `fanout` times.
  static func nested(_ count: Int, fanout: Int = 1, isCyclic: Bool = false) -> Data {
    var data = BinaryPropertyListReader.header
    var offsets: [Int] = []
    func append(_ value: Int, size: Int) {
      for shift in (0..<size).reversed() {
        data.append(UInt8(truncatingIfNeeded: value >> (8 * shift)))
      }
    }
    for index in 0..<count {
      offsets.append(data.count)
      data.append(0xA0 | UInt8(fanout))
      let next = index + 1 == count && isCyclic ? 0 : index + 1
      for _ in 0..<fanout { append(next, size: 3) }
    }
    offsets.append(data.count)
    data.append(0x09)
    let table = data.count
    for offset in offsets { append(offset, size: 4) }
    data.append(contentsOf: [0, 0, 0, 0, 0, 0, 4, 3])
    append(offsets.count, size: 8)
    append(0, size: 8)
    append(table, size: 8)
    return data
  }

  @Test("Every kind of value is read the same way from both formats", arguments: formats)
  func values(format: PropertyListSerialization.PropertyListFormat) throws {
    let long = String(repeating: "x", count: 300)
    let content: [String: Any] = [
      "true": true, "false": false, "zero": 0, "one": 1, "large": 70_000, "negative": -5,
      "maximum": Int.max, "real": 1.5, "text": "text", "unicode": "名前😀", "long": long,
      "array": Array(0..<20), "empty": [String](), "nested": ["a": ["b": "c"]],
      "date": Date(timeIntervalSince1970: 0), "data": Data([1, 2]),
    ]
    let data = try PropertyListSerialization.data(
      fromPropertyList: content, format: format, options: 0)
    #expect(
      try PropertyListValue(untrusted: data)
        == .dictionary([
          "true": .boolean(true), "false": .boolean(false), "zero": .integer(0),
          "one": .integer(1), "large": .integer(70_000), "negative": .integer(-5),
          "maximum": .integer(.max), "real": .real(1.5), "text": .string("text"),
          "unicode": .string("名前😀"), "long": .string(long),
          "array": .array((0..<20).map { .integer($0) }), "empty": .array([]),
          "nested": .dictionary(["a": .dictionary(["b": .string("c")])]), "date": .other,
          "data": .other,
        ]))
  }

  @Test("Nesting up to the limit is read, and one level more is refused")
  func depth() throws {
    let limit = PropertyListValue.maximumDepth
    #expect(throws: Never.self) { try PropertyListValue(untrusted: Self.nested(limit)) }
    #expect(throws: PropertyListValue.ReadingError.tooDeep) {
      try PropertyListValue(untrusted: Self.nested(limit + 1))
    }
    func xml(_ depth: Int) -> Data {
      let open = String(repeating: "<array>", count: depth)
      let close = String(repeating: "</array>", count: depth)
      return Data("<plist version=\"1.0\">\(open)<true/>\(close)</plist>".utf8)
    }
    #expect(throws: Never.self) { try PropertyListValue(untrusted: xml(limit)) }
    for depth in [limit + 1, 400, 100_000] {
      #expect(throws: PropertyListValue.ReadingError.self) {
        try PropertyListValue(untrusted: xml(depth))
      }
    }
  }

  @Test("A binary list that contains itself or expands without end is refused quickly")
  func expansion() {
    #expect(throws: PropertyListValue.ReadingError.tooDeep) {
      try PropertyListValue(untrusted: Self.nested(2, isCyclic: true))
    }
    #expect(throws: PropertyListValue.ReadingError.tooDeep) {
      try PropertyListValue(untrusted: Self.nested(100_000))
    }
    #expect(throws: PropertyListValue.ReadingError.tooLarge) {
      try PropertyListValue(untrusted: Self.nested(30, fanout: 14))
    }
  }

  @Test("Data over the size limit and other formats are refused")
  func otherData() {
    let large = Data(count: PropertyListValue.maximumBytes + 1)
    #expect(throws: PropertyListValue.ReadingError.tooLarge) {
      try PropertyListValue(untrusted: large)
    }
    for text in ["", "{ a = b; }", "bplist00", "bplist01" + String(repeating: "x", count: 40)] {
      #expect(throws: PropertyListValue.ReadingError.malformed) {
        try PropertyListValue(untrusted: Data(text.utf8))
      }
    }
  }

  @Test("Damaged binary lists never crash the reader")
  func damage() throws {
    let content: [String: Any] = ["a": [1, 2.5, "text"], "名": ["b": true], "c": Data([1])]
    let original = try PropertyListSerialization.data(
      fromPropertyList: content, format: .binary, options: 0)
    var generator = SystemRandomNumberGenerator()
    for index in original.indices {
      for value in [0, 1, 0x0F, 0x1F, 0x7F, 0x80, 0xAF, 0xDF, 0xFF, UInt8.random(in: 0...255)] {
        var data = original
        data[index] = value
        _ = try? PropertyListValue(untrusted: data)
      }
      _ = try? PropertyListValue(untrusted: original.prefix(index))
    }
    for _ in 0..<5_000 {
      var data = original
      for _ in 0..<4 {
        data[Int.random(in: 0..<data.count, using: &generator)] = .random(in: 0...255)
      }
      _ = try? PropertyListValue(untrusted: data)
    }
  }
}
