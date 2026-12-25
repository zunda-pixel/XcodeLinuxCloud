import Foundation
import Testing

@testable import XcodeLinuxCloudCore

/// The long texts here would keep the readers busy for minutes in a debug build. A test must not
/// hash or compare one either, so it puts them together as bytes.
@Suite("Text with many combining marks")
struct BoundedTextTests {
  struct Content: Decodable {
    let value: Int
  }

  /// Marks in an order that Swift has to change.
  static func marks(_ count: Int) -> String {
    String(repeating: "\u{301}\u{323}", count: count / 2)
      + (count.isMultiple(of: 2) ? "" : "\u{301}")
  }

  static func decode(_ json: String, _ encoding: String.Encoding = .utf8) throws -> Content {
    let data = try #require(json.data(using: encoding))
    return try JSONDecoder().decode(Content.self, untrusted: data)
  }

  @Test("JSON may contain as many marks as Unicode allows in a row, but not more")
  func json() throws {
    let astral = #"\ud834\udd65"#
    for (allowed, refused) in [
      (Self.marks(30), Self.marks(31)), (Self.marks(30), Self.marks(500_000)),
      (String(repeating: #"\u0301"#, count: 30), String(repeating: #"\u0301"#, count: 31)),
      (Self.marks(15) + String(repeating: #"\u0301"#, count: 15), Self.marks(30) + #"\u0301"#),
      (String(repeating: astral, count: 30), String(repeating: astral, count: 31)),
      // A mark that has no class, but consists of two that have one.
      (String(repeating: "\u{F73}", count: 30), String(repeating: "\u{F73}", count: 31)),
    ] {
      // As a value, and as a key that nobody asked for.
      for (start, end) in [(#"{"value":1,"key":"a"#, #""}"#), (#"{"value":1,"a"#, #"":0}"#)] {
        #expect(try Self.decode(start + allowed + end).value == 1)
        #expect(throws: JSONDecoder.UnboundedText.self) {
          try Self.decode(start + refused + end)
        }
      }
    }
  }

  @Test("The JSON of the API is checked")
  func api() throws {
    for (count, isValid) in [(30, true), (31, false)] {
      let data = Data((#"{"value":1,"a"# + Self.marks(count) + #"":0}"#).utf8)
      #expect((try? APICoding.decode(Content.self, from: data).value) == (isValid ? 1 : nil))
    }
  }

  @Test("Other escapes in JSON are not taken for marks")
  func escapes() throws {
    let escapes = String(repeating: #"\\u0301\"\n\/\u0061"#, count: 40)
    #expect(try Self.decode(#"{"value":1,"\#(escapes)":"\#(escapes)"}"#).value == 1)
    // Marks on both sides of something else are two runs.
    let text = Self.marks(30) + #"\\"# + Self.marks(30) + #"\u0061"# + Self.marks(30)
    #expect(try Self.decode(#"{"value":1,"a":"a\#(text)"}"#).value == 1)
  }

  @Test("JSON is read only as UTF-8, because the check sees nothing else")
  func encodings() throws {
    #expect(try Self.decode(#"{"value":1}"#).value == 1)
    for encoding in [
      String.Encoding.utf16, .utf16LittleEndian, .utf16BigEndian, .utf32, .utf32LittleEndian,
    ] {
      #expect(throws: JSONDecoder.UnboundedText.self) {
        try Self.decode(#"{"value":1}"#, encoding)
      }
    }
  }

  @Test("Real text is accepted")
  func realText() throws {
    for text in [
      "Tiếng Việt".decomposedStringWithCanonicalMapping, "שָׁלוֹם", "ကြွေး ပြုံ့", "किंतु",
      "བསྒྲུབས", "한국어".decomposedStringWithCanonicalMapping, "👩🏽‍👩🏽‍👧🏽‍👦🏽",
    ] {
      let repeated = String(repeating: text, count: 100)
      #expect(repeated.hasBoundedMarks)
      #expect(try Self.decode(#"{"value":1,"\#(repeated)":0}"#).value == 1)
    }
  }

  @Test("A property list with too many marks is refused", arguments: PropertyListValueTests.formats)
  func propertyList(format: PropertyListSerialization.PropertyListFormat) throws {
    /// Reads a dictionary with one key.
    func read(_ key: String) throws -> PropertyListValue {
      if format == .xml {
        return try PropertyListValue(
          untrusted: Data(
            "<plist version=\"1.0\"><dict><key>\(key)</key><true/></dict></plist>".utf8))
      }
      func bytes(_ value: Int, _ size: Int) -> [UInt8] {
        (0..<size).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
      }
      let units = Array(key.utf16)
      var name: [UInt8] = [0x6F, 0x12]
      name += bytes(units.count, 4)
      for unit in units { name += bytes(Int(unit), 2) }
      let table = 8 + 3 + name.count + 1
      var data = BinaryPropertyListReader.header
      data += [0xD1, 1, 2]
      data += name
      data.append(0x09)
      for offset in [8, 11, 11 + name.count] { data += bytes(offset, 4) }
      data += [0, 0, 0, 0, 0, 0, 4, 1]
      for number in [3, 0, table] { data += bytes(number, 8) }
      return try PropertyListValue(untrusted: data)
    }
    let allowed = "a" + Self.marks(30)
    #expect(try read(allowed) == .dictionary([allowed: .boolean(true)]))
    for count in [31, 200_000] {
      #expect(throws: PropertyListValue.ReadingError.malformed) {
        try read("a" + Self.marks(count))
      }
    }
  }

  @Test("A path with too many marks is refused")
  func path() {
    #expect(throws: Never.self) { try RelativePath("a" + Self.marks(30)) }
    #expect(throws: RelativePath.Problem.tooManyMarks) {
      try RelativePath("a" + Self.marks(31))
    }
  }

  @Test(
    "A dictionary with too many keys is refused", arguments: PropertyListValueTests.formats)
  func manyKeys(format: PropertyListSerialization.PropertyListFormat) throws {
    for (count, isValid) in [(2000, true), (2001, false)] {
      let content = Dictionary(uniqueKeysWithValues: (0..<count).map { ("key\($0)", true) })
      let data = try PropertyListSerialization.data(
        fromPropertyList: content, format: format, options: 0)
      if isValid {
        #expect(try PropertyListValue(untrusted: data).dictionary?.count == count)
      } else {
        #expect(throws: PropertyListValue.ReadingError.tooLarge) {
          try PropertyListValue(untrusted: data)
        }
      }
    }
  }

  @Test("A manifest with too many marks is refused")
  func manifest() throws {
    // An unknown key. The coordinator would otherwise read it again at every start.
    let json = String(decoding: try ArtifactFixture().json().dropLast(), as: UTF8.self)
    for (count, isValid) in [(30, true), (200_000, false)] {
      let data = Data((json + #","a"# + Self.marks(count) + #"":0}"#).utf8)
      let limits = ArtifactManifest.Limits.standard
      let id = ContentDigest(of: data)
      if isValid {
        #expect(throws: Never.self) {
          try ArtifactManifest(untrusted: data, id: id, limits: limits)
        }
      } else {
        #expect(throws: ArtifactManifest.Rejection.malformed) {
          try ArtifactManifest(untrusted: data, id: id, limits: limits)
        }
      }
    }
  }
}
