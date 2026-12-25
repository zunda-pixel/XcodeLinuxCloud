extension String {
  private static let maximumTerminalLength = 2000

  /// This text on one line, without anything that could change what a terminal shows, such as control
  /// characters, a change of the writing direction, invisible letters, or piles of marks.
  ///
  /// Use it for every text that comes from another machine or from a test. A long text is shortened.
  public var neutralizedForTerminal: String {
    var result = String.UnicodeScalarView()
    var marks = MarkCounter()
    var length = 0
    for scalar in unicodeScalars {
      guard length < Self.maximumTerminalLength else {
        result.append("…")
        break
      }
      if scalar.isHarmlessInTerminal {
        guard marks.allows(scalar) else { continue }
        result.append(scalar)
        length += 1
      } else if scalar.properties.isWhitespace {
        // Keeps words apart that a line break separated.
        result.append(" ")
        length += 1
      }
    }
    return String(result)
  }

  /// This JSON with the same content, but with every character escaped that is invisible or controls
  /// a terminal. An encoder escapes only a few of them. Piles of marks stay, because they are
  /// content.
  public var jsonNeutralizedForTerminal: String {
    var result = ""
    for scalar in unicodeScalars {
      if scalar.isHarmlessInTerminal || scalar == "\n" {
        result.unicodeScalars.append(scalar)
      } else {
        for unit in String(scalar).utf16 {
          let digits = String(unit, radix: 16)
          result += "\\u" + String(repeating: "0", count: 4 - digits.count) + digits
        }
      }
    }
    return result
  }
}

/// Finds piles of marks on one letter, which can cover other lines.
struct MarkCounter {
  private var count = 0

  mutating func allows(_ scalar: Unicode.Scalar) -> Bool {
    count = scalar.isMark ? count + 1 : 0
    // Real words need a few. Burmese has syllables with four.
    return count <= 6
  }
}

extension Unicode.Scalar {
  var isMark: Bool {
    [.nonspacingMark, .spacingMark, .enclosingMark].contains(properties.generalCategory)
  }

  /// Whether this is visible, or a normal space.
  var isHarmlessInTerminal: Bool {
    guard !properties.isDefaultIgnorableCodePoint,
      // The blank Braille pattern, and controls and blanks among the hieroglyphs.
      value != 0x2800, !(0x13430...0x1345F).contains(value)
    else { return false }
    return switch properties.generalCategory {
    case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse,
      .unassigned:
      false
    case .spaceSeparator: self == " "
    default: true
    }
  }
}
