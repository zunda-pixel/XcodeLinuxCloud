import Foundation

extension String {
  /// This text without the identifier of an iPhone, whatever the case of its letters is, and with or
  /// without the dash. The USB serial number is the form without it.
  func hidingIdentifier(_ udid: String) -> String {
    // Bytes, because a mark after the identifier would make its last character another one.
    String(decoding: Data(utf8).hidingIdentifier(udid), as: UTF8.self)
  }
}

extension Data {
  func hidingIdentifier(_ udid: String) -> Data {
    let replacement = Data("<iPhone>".utf8)
    var result = Data(self)
    for form in [udid, udid.filter { $0 != "-" }] where !form.isEmpty {
      let form = Data(form.utf8).lowercasedASCII
      // Has the same length, so the places are the same.
      let text = result.lowercasedASCII
      var parts = Data()
      var index = text.startIndex
      while let range = text[index...].range(of: form) {
        parts += result[index..<range.lowerBound] + replacement
        index = range.upperBound
      }
      if index != text.startIndex { result = parts + result[index...] }
    }
    return result
  }

  private var lowercasedASCII: Data {
    var copy = Data(self)
    copy.withUnsafeMutableBytes { bytes in
      for index in bytes.indices where (0x41...0x5A).contains(bytes[index]) { bytes[index] += 0x20 }
    }
    return copy
  }
}
