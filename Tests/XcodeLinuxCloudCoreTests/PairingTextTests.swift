import Foundation
import Testing

@testable import XcodeLinuxCloudCore

@Suite("Pairing text")
struct PairingTextTests {
  let original = PairingText(
    address: "192.168.1.5", port: 7443, certificate: "-----BEGIN CERTIFICATE-----\nMIIB\n",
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
    for port in [0, 65536] {
      let other = PairingText(
        address: "192.168.1.5", port: port, certificate: "", secret: Secret())
      #expect(PairingText(text: try other.text) == nil)
    }
  }
}
