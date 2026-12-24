/// The name that a machine gives itself. It proves nothing and only helps the owner to recognize it.
///
/// The owner sees it in a terminal, so it must not contain anything that could change what the
/// terminal shows, such as control characters, a change of the writing direction, or invisible
/// letters.
public struct MachineName: Hashable, Sendable, CustomStringConvertible {
  private static let maximumLength = 64

  public let description: String

  public init?(_ text: String) {
    let scalars = text.unicodeScalars
    guard (1...Self.maximumLength).contains(scalars.count), scalars.allSatisfy(Self.isAllowed),
      // Anything else could change the character before the name or look like a prompt.
      let first = scalars.first,
      first.properties.isAlphabetic || first.properties.numericType != nil,
      !Self.isMark(first), scalars.last != " ", !text.contains("  ")
    else { return nil }
    var marks = 0
    for scalar in scalars {
      marks = Self.isMark(scalar) ? marks + 1 : 0
      // Real words need at most a few. A pile of them covers the lines above.
      guard marks <= 3 else { return nil }
    }
    description = text
  }

  private static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
    // The space here is the only one, because others look the same or are invisible.
    if scalar.isASCII { return (0x20...0x7E).contains(scalar.value) }
    guard !scalar.properties.isDefaultIgnorableCodePoint,
      // Controls and blanks among the hieroglyphs, which Unicode counts as letters or marks.
      !(0x13430...0x1345F).contains(scalar.value)
    else { return false }
    return switch scalar.properties.generalCategory {
    case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
      .decimalNumber, .letterNumber, .otherNumber, .connectorPunctuation, .dashPunctuation,
      .openPunctuation, .closePunctuation, .initialPunctuation, .finalPunctuation,
      .otherPunctuation:
      true
    // Symbols are not allowed, because some of them are blank.
    default:
      isMark(scalar)
    }
  }

  private static func isMark(_ scalar: Unicode.Scalar) -> Bool {
    [.nonspacingMark, .spacingMark].contains(scalar.properties.generalCategory)
  }
}

extension MachineName: Codable {
  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    guard let name = MachineName(try container.decode(String.self)) else {
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "Not a name for a machine")
    }
    self = name
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(description)
  }
}
