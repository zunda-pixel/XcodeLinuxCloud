import Foundation
import Testing

@testable import XcodeLinuxCloudCore

@Suite("Untrusted property lists")
struct PropertyListValueTests {
  static let formats: [PropertyListSerialization.PropertyListFormat] = [.xml, .binary]

  /// Builds arrays in which each one refers to the next `fanout` times, and the last one to `leaf`.
  static func nested(
    _ count: Int, fanout: Int = 1, isCyclic: Bool = false, leaf: Data = Data([0x09])
  ) -> Data {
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
    data.append(leaf)
    let table = data.count
    for offset in offsets { append(offset, size: 4) }
    data.append(contentsOf: [0, 0, 0, 0, 0, 0, 4, 3])
    append(offsets.count, size: 8)
    append(0, size: 8)
    append(table, size: 8)
    return data
  }

  @Test("Foundation and our reader read what we write")
  func writing() throws {
    let lengths = [0, 1, 14, 15, 16, 255, 256, 300]
    let value = PropertyListValue.dictionary([
      "true": .boolean(true), "false": .boolean(false), "zero": .integer(0),
      "negative": .integer(-5), "maximum": .integer(.max), "minimum": .integer(.min),
      "real": .real(-1.5), "unicode": .string("名前😀"), "control": .string("a\r\u{0}\u{1}\u{FEFF}"),
      "texts": .array(lengths.map { .string(String(repeating: "x", count: $0)) }),
      "wide texts": .array(lengths.map { .string(String(repeating: "é", count: $0)) }),
      "many": .array((0..<70_000).map { .integer($0) }),
      "nested": .dictionary(["a": .dictionary(["": .array([.dictionary([:]), .array([])])])]),
    ])
    let data = try BinaryPropertyListWriter.data(for: value)
    #expect(try PropertyListValue(untrusted: data) == value)
    let other = try PropertyListSerialization.propertyList(from: data, format: nil)
    let root = try #require(other as? [String: Any])
    #expect(root["true"] as? Bool == true)
    #expect(root["minimum"] as? Int == .min)
    #expect(root["real"] as? Double == -1.5)
    #expect(root["control"] as? String == "a\r\u{0}\u{1}\u{FEFF}")
    #expect((root["many"] as? [Int])?.count == 70_000)
  }

  @Test("Two spellings of the same text stay different")
  func spellings() throws {
    let texts = ["caf\u{E9}", "cafe\u{301}", "\u{212B}", "\u{C5}", "A\u{30A}"]
    #expect(texts[0] == texts[1])
    let value = PropertyListValue.array(texts.map { .dictionary([$0: .string(texts[1])]) })
    let data = try BinaryPropertyListWriter.data(for: value)
    let copy = try #require(try PropertyListValue(untrusted: data).array)
    let entries = copy.compactMap(\.dictionary?.first)
    // "==" would not see a difference.
    #expect(entries.map { Array($0.key.utf8) } == texts.map { Array($0.utf8) })
    #expect(entries.allSatisfy { $0.value.string.map { Array($0.utf8) } == Array(texts[1].utf8) })
  }

  @Test("A value without content cannot be written")
  func unknownValue() {
    #expect(throws: PropertyListValue.WritingError.unknownValue) {
      try BinaryPropertyListWriter.data(for: .array([.other]))
    }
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

  @Test("Data that many objects share counts each time")
  func sharedData() throws {
    let size = 200_000
    let leaf =
      Data([0x4F, 0x12, 0, UInt8(size >> 16), UInt8(size >> 8 & 0xFF), UInt8(size & 0xFF)])
      + Data(count: size)
    #expect(
      try PropertyListValue(untrusted: Self.nested(1, fanout: 4, leaf: leaf))
        == .array([.other, .other, .other, .other]))
    #expect(throws: PropertyListValue.ReadingError.tooLarge) {
      try PropertyListValue(untrusted: Self.nested(1, fanout: 14, leaf: leaf))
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

  @Test("Data over the size limit is refused")
  func size() {
    #expect(throws: PropertyListValue.ReadingError.tooLarge) {
      try PropertyListValue(untrusted: Data(count: PropertyListValue.maximumBytes + 1))
    }
  }

  @Test(
    "Everything but the XML that Apple writes is refused",
    arguments: [
      "", "{ a = b; }", "<true/>", "<plist><true/></plist>", "<plist version=\"1.0\"></plist>",
      "<plist version=\"1.0\"><true/><true/></plist>",
      "<plist version=\"1.0\"><true/></plist><plist version=\"1.0\"><false/></plist>",
      "<plist version=\"1.0\"><!-- --><true/></plist>",
      "<plist version=\"1.0\"><string><![CDATA[a]]></string></plist>",
      "<plist version=\"1.0\"><string a=\"b\">a</string></plist>",
      "<plist version=\"1.0\"><string>&other;</string></plist>",
      "<plist version=\"1.0\"><string>&#0;</string></plist>",
      "<plist version=\"1.0\"><string>a\r</string></plist>",
      "<plist version=\"1.0\"><string>\u{FEFF}a</string></plist>",
      "\u{FEFF}<plist version=\"1.0\"><true/></plist>",
      "<plist version=\"1.0\"><dict><key>a</key></dict></plist>",
      "<plist version=\"1.0\"><dict><string>a</string><true/></dict></plist>",
      "<plist version=\"1.0\"><integer>0x10</integer></plist>",
      ["Apple", "Apple Computer"].map { owner in
        "<!DOCTYPE plist PUBLIC \"-//\(owner)//DTD PLIST 1.0//EN\" "
          + "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">"
      }.joined() + "<plist version=\"1.0\"><true/></plist>",
      "<!DOCTYPE plist [<!ENTITY a \"b\">]><plist version=\"1.0\"><true/></plist>",
      // go-ios would read the second list, and Foundation the first.
      "<!DOCTYPE plist \"><plist version='1.0'><true/></plist><!-- \"><plist><false/></plist> -->",
    ])
  func unusualXML(text: String) {
    #expect(throws: PropertyListValue.ReadingError.malformed) {
      try PropertyListValue(untrusted: Data(text.utf8))
    }
  }

  @Test(
    "Two spellings of one key are refused",
    arguments: [("a", "a"), ("\u{E9}", "e\u{301}"), ("a", "&#97;"), ("a", "\u{FEFF}a")])
  func duplicateKeys(first: String, second: String) {
    let text =
      "<plist version=\"1.0\"><dict><key>\(first)</key><true/><key>\(second)</key><false/></dict></plist>"
    #expect(throws: PropertyListValue.ReadingError.malformed) {
      try PropertyListValue(untrusted: Data(text.utf8))
    }
  }

  @Test("Character references are replaced")
  func references() throws {
    let text =
      "<plist version=\"1.0\"><string>&lt;&amp;&#x1F600;&#97;&apos;&quot;&gt;</string></plist>"
    #expect(try PropertyListValue(untrusted: Data(text.utf8)) == .string("<&😀a'\">"))
  }

  @Test("Only the binary version that our reader knows reaches any reader")
  func otherBinaryVersions() {
    // With this header, Foundation on Linux crashed on the second input.
    var bomb = Self.nested(24, fanout: 2)
    bomb[7] = UInt8(ascii: "1")
    let crash =
      "62706c6973743031cf130000000000000001010251621200010000000000080000001400000016000000"
      + "000000040100000000000000030000000000000000000000000000001b"
    for data in [bomb, Self.bytes(crash)] {
      #expect(throws: PropertyListValue.ReadingError.malformed) {
        try PropertyListValue(untrusted: data)
      }
    }
  }

  static func bytes(_ hexadecimal: String) -> Data {
    let digits = Array(hexadecimal.utf8).map { UInt8($0 > 0x39 ? $0 - 0x57 : $0 - 0x30) }
    return Data(stride(from: 0, to: digits.count, by: 2).map { digits[$0] << 4 | digits[$0 + 1] })
  }

  @Test("A binary list with free space that could hold another format is refused")
  func freeSpace() throws {
    let content = ["CFBundleIdentifier": "a.host"]
    let original = try PropertyListSerialization.data(
      fromPropertyList: content, format: .binary, options: 0)
    #expect(throws: Never.self) { try PropertyListValue(untrusted: original) }
    // Moves every object back to make room for text after the header.
    let text = Data(#"=x;CFBundleIdentifier="com.owner.app";//"#.utf8)
    let trailer = original.count - BinaryPropertyListReader.trailerSize
    let table = Int(original[original.count - 1])
    var changed = original[..<8] + text + original[8..<table]
    changed += Data(original[table..<trailer].map { $0 + UInt8(text.count) })
    changed += original[trailer..<(original.count - 1)]
    changed.append(UInt8(table + text.count))
    #expect(throws: PropertyListValue.ReadingError.malformed) {
      try PropertyListValue(untrusted: Data(changed))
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
