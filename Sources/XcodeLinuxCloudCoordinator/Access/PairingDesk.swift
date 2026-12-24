import Foundation
import XcodeLinuxCloudCore

/// Why a pairing did not succeed.
public enum PairingError: Error, Hashable, Sendable {
  /// Another command is pairing a client at the moment.
  case alreadyOpen
  /// The secret is wrong, or its pairing is over.
  case refused
  /// Somebody else used the secret first.
  case alreadyUsed
  /// The secret arrived twice, so somebody else knows it.
  case usedTwice
  case expired
  case declined
  /// The client gave up before the owner decided.
  case clientLeft
  /// No client has used the secret yet.
  case noRequest
  /// The command of the owner ended, or the coordinator failed.
  case closed
}

/// Turns a client into a paired one, with the consent of the owner (ADR-0007).
///
/// The owner opens a pairing and carries its secret to the client. The client presents the secret
/// and waits. The owner compares the codes and accepts or declines. There is one pairing at a time,
/// and none survives a restart.
public actor PairingDesk {
  /// An open pairing. Only the command that opened it can decide about it.
  public struct Offer: Sendable {
    public let secret: Secret
    fileprivate let id = UUID()
  }

  public struct Request: Hashable, Sendable {
    public let name: MachineName
    public let address: String
    public let code: PairingCode
  }

  public struct Grant: Sendable {
    public let credential: Credential
    public let token: Secret
  }

  private struct Session {
    let id: UUID
    let secretDigest: ContentDigest
    let expiry: Task<Void, Never>
    var request: Request?
    var owner: CheckedContinuation<Request, any Error>?
    var client: CheckedContinuation<Grant, any Error>?
    var isIssuing = false
    /// Why the session has to end although a token is being created.
    var failure: PairingError?
  }

  private let credentials: CredentialStore
  private let validity: Duration
  private var session: Session?
  private var lastFailure: (id: UUID, error: PairingError)?
  /// The last secret that a client used, to tell the next one why it is refused.
  private var spentDigest: ContentDigest?

  public init(credentials: CredentialStore, validity: Duration = .seconds(600)) {
    self.credentials = credentials
    self.validity = validity
  }

  // MARK: Owner

  public func open() throws(PairingError) -> Offer {
    guard session == nil else { throw .alreadyOpen }
    let offer = Offer(secret: Secret())
    let expiry = Task { [weak self, validity] in
      guard (try? await Task.sleep(for: validity)) != nil else { return }
      await self?.end(offer.id, .expired)
    }
    session = Session(id: offer.id, secretDigest: offer.secret.digest, expiry: expiry)
    return offer
  }

  /// Waits until a client has used the secret. Cancelling this ends the pairing.
  public func request(for offer: Offer) async throws -> Request {
    try check(offer)
    if let request = session?.request { return request }
    guard session?.owner == nil else { throw PairingError.alreadyOpen }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { session?.owner = $0 }
    } onCancel: {
      Task { await end(offer.id, .closed) }
    }
  }

  /// Gives the waiting client a token. Call this only after the owner has compared the codes.
  public func accept(_ offer: Offer) async throws -> Credential {
    try check(offer)
    guard let request = session?.request, session?.isIssuing == false else {
      throw PairingError.noRequest
    }
    session?.expiry.cancel()
    session?.isIssuing = true
    let credential: Credential
    let token: Secret
    do {
      (credential, token) = try await credentials.issue(.client(ClientID()), name: request.name)
    } catch {
      finish(.closed)
      throw error
    }
    if let failure = session?.failure {
      finish(failure)
      try await credentials.revoke(credential.id)
      throw failure
    }
    session?.client?.resume(returning: Grant(credential: credential, token: token))
    session = nil
    return credential
  }

  public func decline(_ offer: Offer) {
    end(offer.id, .declined)
  }

  /// Ends the pairing without a decision, because the command of the owner ended.
  public func close(_ offer: Offer) {
    end(offer.id, .closed)
  }

  private func check(_ offer: Offer) throws(PairingError) {
    guard session?.id == offer.id else {
      if let lastFailure, lastFailure.id == offer.id { throw lastFailure.error }
      throw .closed
    }
  }

  // MARK: Client

  /// Presents the secret and waits for the owner. Cancelling this ends the pairing.
  public func claim(
    _ secret: Secret, nonce: PairingNonce, name: MachineName, address: String
  ) async throws -> Grant {
    guard let current = session, secret.matches(current.secretDigest) else {
      let wasUsed = spentDigest.map(secret.matches) ?? false
      throw wasUsed ? PairingError.alreadyUsed : .refused
    }
    guard current.request == nil else {
      // Two machines know the secret, and nobody can tell which one is the right one.
      end(current.id, .usedTwice)
      throw PairingError.alreadyUsed
    }
    spentDigest = current.secretDigest
    let request = Request(
      name: name, address: address, code: PairingCode(secret: secret, nonce: nonce))
    session?.request = request
    session?.owner?.resume(returning: request)
    session?.owner = nil
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { session?.client = $0 }
    } onCancel: {
      Task { await end(current.id, .clientLeft) }
    }
  }

  // MARK: End

  private func end(_ id: UUID, _ error: PairingError) {
    guard session?.id == id else { return }
    if session?.isIssuing == true {
      if session?.failure == nil { session?.failure = error }
    } else {
      finish(error)
    }
  }

  private func finish(_ error: PairingError) {
    guard let ended = session else { return }
    session = nil
    lastFailure = (ended.id, error)
    ended.expiry.cancel()
    ended.owner?.resume(throwing: error)
    ended.client?.resume(throwing: error == .usedTwice ? PairingError.alreadyUsed : error)
  }
}
