import Foundation
import Testing

@testable import XcodeLinuxCloudCore

@Suite("Pairing text")
struct PairingTextTests {
  let original = PairingText(
    address: PrivateAddress("192.168.1.5")!, port: 7443,
    certificate: "-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----\n",
    secret: Secret())

  @Test("The text can be read again, also with other text and changed line breaks")
  func reading() throws {
    let text = try original.text
    #expect(!text.contains(original.secret.text))
    let variants = [
      text, "Give this to the Mac:\n\n\(text)\n\nWaiting ...",
      text.replacing("\n", with: "\r\n"), text.split(separator: "\n").joined(separator: "\n  "),
    ]
    for variant in variants {
      let copy = try #require(PairingText(text: variant))
      #expect(copy.address == original.address)
      #expect(copy.port == original.port)
      #expect(copy.certificate == original.certificate)
      #expect(copy.secret.text == original.secret.text)
    }
  }

  @Test("A damaged text is refused")
  func damaged() throws {
    let text = try original.text
    let lines = text.split(separator: "\n")
    #expect(PairingText(text: "") == nil)
    #expect(PairingText(text: String(text.dropLast(5))) == nil)
    #expect(PairingText(text: String(text.dropFirst(5))) == nil)
    #expect(PairingText(text: (lines.prefix(2) + lines.suffix(1)).joined(separator: "\n")) == nil)
    #expect(PairingText(text: lines.reversed().joined(separator: "\n")) == nil)
    #expect(PairingText(text: text + String(repeating: " ", count: 20_000)) == nil)
    let valid = original.certificate
    for (port, certificate) in [
      (0, valid), (65536, valid), (1, ""), (1, "text"), (1, valid + valid), (1, valid + "x"),
    ] {
      let other = PairingText(
        address: original.address, port: port, certificate: certificate, secret: Secret())
      #expect(PairingText(text: try other.text) == nil)
    }
  }

  @Test("Of two texts, the last one counts")
  func two() throws {
    let newer = PairingText(
      address: original.address, port: 1, certificate: original.certificate, secret: Secret())
    let copy = try #require(PairingText(text: try original.text + "\n\n" + newer.text))
    #expect(copy.secret.text == newer.secret.text)
  }

  @Test("A certificate that lost a part is noticed")
  func lostPart() throws {
    let text = try original.text
    let lines = text.split(separator: "\n")
    let data = try #require(Data(base64Encoded: lines.dropFirst().dropLast().joined()))
    let changed = String(decoding: data, as: UTF8.self).replacing("MIIB", with: "MIIC")
    let result = [String(lines[0]), Data(changed.utf8).base64EncodedString(), String(lines.last!)]
    #expect(PairingText(text: result.joined(separator: "\n")) == nil)
  }

  @Test(
    "Only a private numeric address is accepted",
    arguments: [
      "evil.example/?", "a@evil.example", "", "192.168.1.5\0", "\u{1B}[2J", "8.8.8.8", "0.0.0.0",
    ])
  func address(address: String) throws {
    let text = try original.text
    let lines = text.split(separator: "\n")
    let data = try #require(Data(base64Encoded: lines.dropFirst().dropLast().joined()))
    var content = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    content["address"] = address
    let changed = try JSONSerialization.data(withJSONObject: content).base64EncodedString()
    let result = [String(lines[0]), changed, String(lines.last!)].joined(separator: "\n")
    #expect(PairingText(text: result) == nil)
  }
}
