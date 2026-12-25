import Foundation
import Testing

@testable import XcodeLinuxCloudCore

@Suite("Text from other machines")
struct TextTests {
  @Test(
    "Text cannot change what a terminal shows",
    arguments: [
      ("plain text, 日本語 👍", "plain text, 日本語 👍"), ("\u{1B}[2Ja\u{7}", "[2Ja"),
      ("a\u{9B}31mb", "a31mb"), ("a\r\nb\tc", "a  b c"), ("a\u{202E}b\u{2066}c", "abc"),
      ("a\u{2028}b\u{85}c", "a b c"), ("a\u{200B}\u{FEFF}b", "ab"), ("a\u{E000}b\0", "ab"),
    ])
  func neutralized(text: String, result: String) {
    #expect(text.neutralizedForTerminal == result)
  }

  @Test("Lines arrive one by one, whatever the parts are")
  func lines() async throws {
    let parts = ["a", "b\nc\n\n", "", "日", "本\nrest"].map { Array($0.utf8) }
    let stream = AsyncStream<[UInt8]> { continuation in
      for part in parts { continuation.yield(part) }
      continuation.finish()
    }
    var lines: [String] = []
    for try await line in stream.byteLines(upTo: 10) { lines.append(line) }
    #expect(lines == ["ab", "c", "日本"])
  }

  @Test("A line without an end does not fill the memory")
  func longLine() async throws {
    let stream = AsyncStream<[UInt8]> { $0.yield(Array(repeating: 0x61, count: 11)) }
    await #expect(throws: LineTooLong.self) {
      for try await _ in stream.byteLines(upTo: 10) {}
    }
  }
}
