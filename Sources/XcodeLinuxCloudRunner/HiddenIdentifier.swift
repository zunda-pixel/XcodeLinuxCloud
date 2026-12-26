extension String {
  /// This text without the identifier of an iPhone, in upper or lower case and with or without the
  /// dash. The USB serial number is the form without it.
  func hidingIdentifier(_ udid: String) -> String {
    // Bytes, because a mark after the identifier would make its last character another one.
    func lowercase(_ bytes: some Sequence<UInt8>) -> [UInt8] {
      bytes.map { (0x41...0x5A).contains($0) ? $0 + 0x20 : $0 }
    }
    let full = lowercase(udid.utf8)
    let forms = [full, full.filter { $0 != UInt8(ascii: "-") }].filter { !$0.isEmpty }
    guard !forms.isEmpty else { return self }
    let bytes = Array(utf8)
    let text = lowercase(bytes)
    var result: [UInt8] = []
    var index = 0
    while index < bytes.count {
      if let form = forms.first(where: { text[index...].starts(with: $0) }) {
        result += Array("<iPhone>".utf8)
        index += form.count
      } else {
        result.append(bytes[index])
        index += 1
      }
    }
    return String(decoding: result, as: UTF8.self)
  }
}
