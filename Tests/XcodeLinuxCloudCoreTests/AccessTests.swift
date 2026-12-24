import Foundation
import Testing

@testable import XcodeLinuxCloudCore

@Suite("Secrets and pairing codes")
struct AccessTests {
  @Test("A secret survives being written and read, and two secrets differ")
  func secretText() throws {
    let secret = Secret()
    #expect(secret.text.utf8.count == 64)
    let copy = try #require(Secret(text: secret.text))
    #expect(copy.text == secret.text)
    #expect(copy.matches(secret.digest))
    #expect(!Secret().matches(secret.digest))
  }

  @Test("The digest of a secret is SHA-256 of its bytes, not of its text")
  func secretDigest() throws {
    let secret = try #require(Secret(text: String(repeating: "00", count: 32)))
    #expect(secret.digest == ContentDigest(of: Data(count: 32)))
  }

  @Test("Printing a secret does not reveal it")
  func hiddenSecret() {
    struct Holder { let secret: Secret }
    let secret = Secret()
    var dumped = ""
    dump(Holder(secret: secret), to: &dumped)
    let texts = ["\(secret)", String(reflecting: secret), "\(Holder(secret: secret))", dumped]
    for text in texts {
      #expect(!text.contains(secret.text))
      #expect(text.contains("secret"))
    }
  }

  @Test(
    "A malformed secret is refused",
    arguments: [
      "", "00", String(repeating: "0", count: 63), String(repeating: "0", count: 65),
      String(repeating: "00", count: 33), String(repeating: "AA", count: 32),
      String(repeating: "g0", count: 32), " " + String(repeating: "0", count: 63),
      String(repeating: "０", count: 64),
    ])
  func malformedSecret(text: String) {
    #expect(Secret(text: text) == nil)
    #expect(PairingNonce(text: text) == nil)
  }

  /// Both machines may run different versions, so the code must never change.
  @Test("The code for known values stays the same")
  func knownCode() throws {
    let secret = try #require(Secret(text: String(repeating: "01", count: 32)))
    let nonce = try #require(PairingNonce(text: String(repeating: "02", count: 32)))
    #expect(PairingCode(secret: secret, nonce: nonce).description == "2096 1916")
  }

  @Test("The code depends on the secret and on the nonce, and always has eight digits")
  func codeInputs() {
    let secret = Secret()
    let nonce = PairingNonce()
    let code = PairingCode(secret: secret, nonce: nonce)
    #expect(PairingCode(secret: secret, nonce: nonce) == code)
    #expect(PairingCode(secret: secret, nonce: PairingNonce()) != code)
    #expect(PairingCode(secret: Secret(), nonce: nonce) != code)
    for _ in 0..<1000 {
      let text = PairingCode(secret: secret, nonce: PairingNonce()).description
      #expect(text.wholeMatch(of: /[0-9]{4} [0-9]{4}/) != nil)
    }
  }

  @Test("Ordinary names are accepted", arguments: ["Mac", "Taro’s MacBook Pro (2)", "開発用のMac"])
  func validName(text: String) throws {
    let name = try #require(MachineName(text))
    #expect(name.description == text)
    let data = try JSONEncoder().encode([name])
    #expect(try JSONDecoder().decode([MachineName].self, from: data) == [name])
  }

  @Test(
    "A name that could change what a terminal shows is refused",
    arguments: [
      "", " ", " Mac", "Mac ", "a\nb", "a\r\nb", "\u{1B}[2J", "a\u{7}", "a\u{9B}1m", "a\tb",
      "a\u{202E}b", "a\u{2066}b", "a\u{200B}b", "a\u{A0}b", "a\u{2028}b", "\u{3164}", "a\u{FE0F}",
      "a\u{E000}", String(repeating: "a", count: 65),
      "e" + String(repeating: "\u{301}", count: 64),
    ])
  func invalidName(text: String) {
    #expect(MachineName(text) == nil)
    #expect(throws: DecodingError.self) {
      try JSONDecoder().decode([MachineName].self, from: JSONEncoder().encode([text]))
    }
  }
}
