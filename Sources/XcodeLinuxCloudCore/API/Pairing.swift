/// What `xlc pair` sends. It contains a secret, so it must not appear in a log or a URL.
public struct PairingRequest: Sendable, Codable {
  public let secret: Secret
  public let nonce: PairingNonce
  public let name: MachineName

  private enum Key: CodingKey {
    case secret, nonce, name
  }

  public init(secret: Secret, nonce: PairingNonce, name: MachineName) {
    self.secret = secret
    self.nonce = nonce
    self.name = name
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: Key.self)
    // The errors do not quote the values.
    guard let secret = Secret(text: try container.decode(String.self, forKey: .secret)) else {
      throw DecodingError.dataCorruptedError(
        forKey: .secret, in: container, debugDescription: "Not a secret")
    }
    guard let nonce = PairingNonce(text: try container.decode(String.self, forKey: .nonce)) else {
      throw DecodingError.dataCorruptedError(
        forKey: .nonce, in: container, debugDescription: "Not a nonce")
    }
    self.init(
      secret: secret, nonce: nonce, name: try container.decode(MachineName.self, forKey: .name))
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: Key.self)
    try container.encode(secret.text, forKey: .secret)
    try container.encode(nonce.text, forKey: .nonce)
    try container.encode(name, forKey: .name)
  }
}

/// One line of the answer to a ``PairingRequest``.
///
/// The nonce comes first. The client then shows its code and waits on the same connection for the
/// decision of the owner. The connection is what ties the token to the client that used the secret.
/// The client must send a request with the token at once, before it asks the user anything. The
/// coordinator revokes a new token that is not used within a minute.
public enum PairingAnswer: Sendable, Codable {
  case nonce(PairingNonce)
  case token(Secret)
  case failed(APIError.Code)

  private enum Key: CodingKey {
    case nonce, token, failed
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: Key.self)
    if let text = try container.decodeIfPresent(String.self, forKey: .nonce),
      let nonce = PairingNonce(text: text)
    {
      self = .nonce(nonce)
    } else if let text = try container.decodeIfPresent(String.self, forKey: .token),
      let token = Secret(text: text)
    {
      self = .token(token)
    } else {
      self = .failed(try container.decode(APIError.Code.self, forKey: .failed))
    }
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: Key.self)
    switch self {
    case .nonce(let nonce): try container.encode(nonce.text, forKey: .nonce)
    case .token(let token): try container.encode(token.text, forKey: .token)
    case .failed(let code): try container.encode(code, forKey: .failed)
    }
  }
}
