import Foundation
import XcodeLinuxCloudCore

/// Why a pairing did not succeed.
public enum PairingError: String, Error, Hashable, Sendable, Codable {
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
  /// No client is waiting for a decision.
  case noRequest
  /// The owner typed another code. The pairing goes on.
  case wrongCode
  /// The command of the owner ended, or the coordinator failed.
  case closed
}

extension PairingError {
  fileprivate var forClient: PairingError { self == .usedTwice ? .alreadyUsed : self }
}

/// Turns a client into a paired one, with the consent of the owner (ADR-0007).
///
/// The owner opens a pairing and carries its secret to the client. The client presents the secret,
/// shows a code, and waits. The owner types that code to accept. There is one pairing at a time, and
/// none survives a restart.
public actor PairingDesk {
  /// An open pairing. Only the command that opened it can decide about it.
  public struct Offer: Sendable {
    public let secret: Secret
    fileprivate let id = UUID()
  }

  public struct Request: Hashable, Sendable {
    public let name: MachineName
    /// The address from which the client connected. The client cannot choose it.
    public let address: String
  }

  /// The place of a client in an open pairing.
  public struct Claim: Sendable {
    /// The client needs this to compute its code.
    public let nonce = PairingNonce()
    fileprivate let session: UUID
  }

  public struct Grant: Sendable {
    public let credential: Credential
    public let token: Secret
  }

  private struct Session {
    let id: UUID
    let secretDigest: ContentDigest
    let deadline: ContinuousClock.Instant
    let expiry: Task<Void, Never>
    var request: Request?
    var code: PairingCode?
    var owner: CheckedContinuation<Request, any Error>?
    var client: CheckedContinuation<Grant, any Error>?
    var isIssuing = false
    /// Why the session has to end although a token is being created.
    var failure: PairingError?
  }

  private static let noDigest = Secret().digest

  typealias Issue = @Sendable (MachineName) async throws -> (Credential, Secret)

  private let credentials: CredentialStore
  private let issue: Issue
  private let validity: Duration
  private var session: Session?
  private var lastFailure: (id: UUID, error: PairingError)?
  /// The last secret that a client used, to tell the next one why it is refused.
  private var spentDigest: ContentDigest?
  private var isReuseReported = false

  public init(credentials: CredentialStore, validity: Duration = .seconds(600)) {
    self.init(credentials: credentials, validity: validity) {
      try await credentials.issue(.client(ClientID()), name: $0)
    }
  }

  init(credentials: CredentialStore, validity: Duration, issue: @escaping Issue) {
    self.credentials = credentials
    self.issue = issue
    self.validity = validity
  }

  // MARK: Owner

  public func open() throws(PairingError) -> Offer {
    endIfExpired()
    guard session == nil else { throw .alreadyOpen }
    let offer = Offer(secret: Secret())
    let expiry = Task { [weak self, validity] in
      guard (try? await Task.sleep(for: validity)) != nil else { return }
      await self?.end(offer.id, .expired)
    }
    session = Session(
      id: offer.id, secretDigest: offer.secret.digest, deadline: .now + validity, expiry: expiry)
    return offer
  }

  /// Waits until a client has used the secret and shows its code. Cancelling this ends the pairing.
  ///
  /// The request does not contain the code. If the owner could read it here, they could type it
  /// without a look at the client.
  public func request(for offer: Offer) async throws -> Request {
    try check(offer)
    if let request = session?.request, session?.client != nil { return request }
    guard session?.owner == nil else { throw PairingError.alreadyOpen }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { session?.owner = $0 }
    } onCancel: {
      Task { await end(offer.id, .closed) }
    }
  }

  /// Gives the waiting client a token.
  ///
  /// - Parameter code: What the owner has read on the client and typed.
  public func accept(_ offer: Offer, code: String) async throws -> Credential {
    try check(offer)
    guard let request = session?.request, session?.client != nil, session?.isIssuing == false
    else { throw PairingError.noRequest }
    guard session?.code?.matches(typed: code) == true else { throw PairingError.wrongCode }
    session?.expiry.cancel()
    session?.isIssuing = true
    let credential: Credential
    let token: Secret
    do {
      (credential, token) = try await issue(request.name)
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

  /// Throws the reason if the pairing has ended already. The owner should hear of it, for example if
  /// somebody else knows the secret.
  public func decline(_ offer: Offer) throws(PairingError) {
    try check(offer)
    end(offer.id, .declined)
  }

  /// Ends the pairing without a decision, because the command of the owner ended.
  public func close(_ offer: Offer) {
    end(offer.id, .closed)
  }

  /// Ends whatever pairing is open, because the coordinator ends.
  func closeAll() {
    if let session { end(session.id, .closed) }
  }

  /// Ends the open pairing and revokes every token, for example after somebody may have copied the
  /// key of the coordinator.
  public func revokeAll() async throws {
    closeAll()
    try await credentials.revokeAll()
  }

  private func check(_ offer: Offer) throws(PairingError) {
    endIfExpired()
    guard session?.id == offer.id else {
      if let lastFailure, lastFailure.id == offer.id { throw lastFailure.error }
      throw .closed
    }
  }

  // MARK: Client

  /// Presents the secret. This works only once.
  ///
  /// The caller must continue with ``grant(for:)`` or ``leave(_:)``.
  public func claim(
    _ secret: Secret, nonce: PairingNonce, name: MachineName, address: String
  ) throws(PairingError) -> Claim {
    endIfExpired()
    // Compares in any case, so that the time does not tell whether a pairing is open.
    let isRight = secret.matches(session?.secretDigest ?? Self.noDigest)
    guard let current = session, isRight else {
      let wasUsed = spentDigest.map(secret.matches) ?? false
      throw wasUsed ? .alreadyUsed : .refused
    }
    guard current.request == nil else {
      // Two machines know the secret, and nobody can tell which one is the right one.
      end(current.id, .usedTwice)
      throw .alreadyUsed
    }
    spentDigest = current.secretDigest
    isReuseReported = false
    let claim = Claim(session: current.id)
    session?.request = Request(name: name, address: address)
    session?.code = PairingCode(
      secret: secret, clientNonce: nonce, coordinatorNonce: claim.nonce)
    return claim
  }

  /// Waits for the owner. Call this once, when the client has what it needs to show its code.
  /// Cancelling this ends the pairing.
  public func grant(for claim: Claim) async throws -> Grant {
    guard session?.id == claim.session, session?.client == nil, let request = session?.request
    else {
      if let lastFailure, lastFailure.id == claim.session { throw lastFailure.error.forClient }
      throw PairingError.closed
    }
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation {
        session?.client = $0
        session?.owner?.resume(returning: request)
        session?.owner = nil
      }
    } onCancel: {
      Task { await end(claim.session, .clientLeft) }
    }
  }

  /// Whether to tell the owner that a secret arrived again. This is `true` once for each secret, so
  /// that nobody can fill the log by repeating it.
  func shouldReportReuse() -> Bool {
    defer { isReuseReported = true }
    return !isReuseReported
  }

  /// Ends the pairing, because the connection to the client is gone.
  public func leave(_ claim: Claim) {
    end(claim.session, .clientLeft)
  }

  // MARK: End

  /// Whether the pairing will fail as soon as its token exists.
  var isEnding: Bool { session?.failure != nil }

  /// The timer may run late, for example after the PC was asleep.
  private func endIfExpired() {
    guard let session, !session.isIssuing, session.deadline <= .now else { return }
    end(session.id, .expired)
  }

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
    ended.client?.resume(throwing: error.forClient)
  }
}
