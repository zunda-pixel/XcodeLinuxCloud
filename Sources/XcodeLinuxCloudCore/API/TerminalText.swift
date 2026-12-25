extension String {
  /// This text on one line, without anything that could change what a terminal shows, such as control
  /// characters or a change of the writing direction.
  ///
  /// Use it for every text that comes from another machine or from a test.
  public var neutralizedForTerminal: String {
    var result = String.UnicodeScalarView()
    for scalar in unicodeScalars {
      switch scalar.properties.generalCategory {
      case .control, .lineSeparator, .paragraphSeparator:
        // Keeps words apart that a line break separated.
        if scalar.properties.isWhitespace { result.append(" ") }
      case .format, .surrogate, .privateUse, .unassigned: break
      default: result.append(scalar)
      }
    }
    return String(result)
  }
}
