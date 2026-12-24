import Foundation
import Testing

@testable import XcodeLinuxCloudCore

@Suite("Relative paths")
struct RelativePathTests {
  @Test(
    "Ordinary bundle paths are accepted unchanged",
    arguments: [
      "Info.plist", "Debug-iphoneos/App.app/Info.plist", "a/.hidden", "a/...", "a/..b", "名前 1.txt",
      "a/" + String(repeating: "x", count: 255),
    ])
  func valid(string: String) throws {
    #expect(try RelativePath(string).string.utf8.elementsEqual(string.utf8))
  }

  @Test(
    "Paths that could leave the directory or mislead a reader are rejected",
    arguments: [
      ("", .empty), ("/etc/passwd", .absolute), ("..", .dotComponent), ("a/../b", .dotComponent),
      ("a/..", .dotComponent), ("./a", .dotComponent), ("a//b", .emptyComponent),
      ("a/", .emptyComponent), ("a\\b", .backslash), ("a\0b", .controlCharacter),
      ("a\nb", .controlCharacter), ("a\u{1B}[2J", .controlCharacter),
      ("a\u{85}b", .controlCharacter), (String(repeating: "x", count: 256), .tooLong),
      // 86 characters of three bytes each exceed the limit of 255 bytes.
      (String(repeating: "あ", count: 86), .tooLong),
      (String(repeating: "x/", count: 64) + "x", .tooLong),
      (String(repeating: "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx/", count: 33) + "x", .tooLong),
      // A combining mark merges with the slash into one `Character`.
      ("a/\u{301}/../../b", .dotComponent), ("/\u{301}a", .absolute),
      ("..\u{2F}\u{338}/..", .dotComponent),
    ] as [(String, RelativePath.Problem)])
  func invalid(string: String, problem: RelativePath.Problem) {
    #expect(throws: problem) { try RelativePath(string) }
  }

  @Test("Invisible characters are visible in messages, but unchanged in the path")
  func description() throws {
    let path = try RelativePath("a\u{202E}b\u{200B}名.txt")
    #expect(path.description == #"a\u{202E}b\u{200B}名.txt"#)
    #expect(path.string == "a\u{202E}b\u{200B}名.txt")
  }

  @Test("Different spellings of the same name are different paths that collide")
  func unicodeSpelling() throws {
    let composed = try RelativePath("caf\u{E9}")
    let decomposed = try RelativePath("cafe\u{301}")
    #expect(composed != decomposed)
    #expect(Set([composed, decomposed]).count == 2)
    #expect(composed.collisionKey == decomposed.collisionKey)
  }
}
