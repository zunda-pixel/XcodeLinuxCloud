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
      scalars.first != " ", scalars.last != " "
    else { return nil }
    description = text
  }

  private static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
    guard !scalar.properties.isDefaultIgnorableCodePoint else { return false }
    return switch scalar.properties.generalCategory {
    case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
      .nonspacingMark, .spacingMark, .decimalNumber, .letterNumber, .otherNumber,
      .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
      .initialPunctuation, .finalPunctuation, .otherPunctuation, .mathSymbol, .currencySymbol,
      .modifierSymbol, .otherSymbol:
      true
    default:
      // The only space, because others look the same or are invisible.
      scalar == " "
    }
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
