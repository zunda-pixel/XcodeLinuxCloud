import Foundation

extension String {
  /// This text without the identifier of an iPhone, in upper or lower case and with or without the
  /// dash. The USB serial number is the form without it.
  func hidingIdentifier(_ udid: String) -> String {
    // Bytes, because a mark after the identifier would make its last character another one.
    String(decoding: Data(utf8).hidingIdentifier(udid), as: UTF8.self)
  }
}

extension Data {
  func hidingIdentifier(_ udid: String) -> Data {
    let forms = [udid, udid.filter { $0 != "-" }].filter { !$0.isEmpty }
    guard !forms.isEmpty else { return self }
    let replacement = Data("<iPhone>".utf8)
    var result = self
    for form in Set(forms.flatMap { [$0, $0.lowercased(), $0.uppercased()] }) {
      let form = Data(form.utf8)
      var parts = Data()
      var rest = result[...]
      while let range = rest.range(of: form) {
        parts += rest[rest.startIndex..<range.lowerBound] + replacement
        rest = rest[range.upperBound...]
      }
      if !parts.isEmpty { result = parts + rest }
    }
    return result
  }
}
