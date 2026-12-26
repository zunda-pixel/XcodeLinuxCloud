import Foundation

/// Finds long runs of combining marks.
///
/// Swift puts such marks into a canonical order before it hashes or compares a `String`, and the
/// time for that grows with the square of their number. A key of 512 KiB could keep a program busy
/// for a minute. No text needs more than a few, and Unicode allows 30 in its Stream-Safe Text Format
/// (UAX #15).
struct MarkRun {
  private static let maximum = 30
  private var count = 0

  /// Returns `false` if the run is too long.
  mutating func accepts(_ scalar: Unicode.Scalar) -> Bool {
    // Most text. Looking up the properties would take longer than decoding it.
    if scalar.isASCII {
      count = 0
      return true
    }
    let properties = scalar.properties
    // Some marks have the class 0 themselves, but consist of others.
    if properties.canonicalCombiningClass == .notReordered && !scalar.isMark {
      count = 0
      return true
    }
    count += 1
    return count <= Self.maximum
  }
}

extension String {
  /// Whether hashing and comparing this text takes a time that depends only on its length.
  var hasBoundedMarks: Bool {
    var run = MarkRun()
    return unicodeScalars.allSatisfy { run.accepts($0) }
  }

  /// This text without the marks that are too many, and cut off after a number of scalars.
  ///
  /// Use it for text of a test. Its result must stay readable, whatever the test prints.
  package func bounded(to maximum: Int) -> String {
    var run = MarkRun()
    var result = String.UnicodeScalarView()
    var count = 0
    for scalar in unicodeScalars where run.accepts(scalar) {
      guard count < maximum else {
        result.append("…")
        break
      }
      result.append(scalar)
      count += 1
    }
    return String(result)
  }
}

extension JSONDecoder {
  struct UnboundedText: Error {}

  /// Decodes data from another machine. Use this for every such data, because a decoder compares
  /// all keys, also unknown ones.
  func decode<Value: Decodable>(_ type: Value.Type, untrusted data: Data) throws -> Value {
    guard Self.hasBoundedMarks(data) else { throw UnboundedText() }
    return try decode(type, from: data)
  }

  /// Checks the whole data as text, because marks are harmless outside of strings. It need not be
  /// valid JSON, and some data is refused that a decoder accepts, such as a broken escape in a value
  /// that nobody reads.
  static func hasBoundedMarks(_ data: Data) -> Bool {
    // The decoder also reads UTF-16 and UTF-32, where the check would see other characters. JSON in
    // these encodings contains zero bytes or is not valid UTF-8.
    // `String(validating:as:)` would need macOS 15.
    guard let text = String(bytes: data, encoding: .utf8), !data.contains(0) else { return false }
    var run = MarkRun()
    var scalars = text.unicodeScalars.makeIterator()
    var highSurrogate: UInt32?
    while let scalar = scalars.next() {
      guard scalar == "\\" else {
        highSurrogate = nil
        guard run.accepts(scalar) else { return false }
        continue
      }
      guard let kind = scalars.next() else { return true }
      guard kind == "u" else {
        highSurrogate = nil
        _ = run.accepts("\\")
        continue
      }
      var unit: UInt32 = 0
      for _ in 0..<4 {
        // An incomplete escape is not JSON.
        guard let digit = scalars.next(), let value = Character(digit).hexDigitValue else {
          return false
        }
        unit = unit << 4 | UInt32(value)
      }
      switch unit {
      case 0xD800..<0xDC00: highSurrogate = unit
      case 0xDC00..<0xE000:
        // One without the other is not JSON. The first one alone is left to the decoder.
        guard let high = highSurrogate,
          let scalar = Unicode.Scalar((high - 0xD800) << 10 + (unit - 0xDC00) + 0x10000)
        else { return false }
        highSurrogate = nil
        guard run.accepts(scalar) else { return false }
      default:
        highSurrogate = nil
        guard let scalar = Unicode.Scalar(unit), run.accepts(scalar) else { return false }
      }
    }
    return true
  }
}
