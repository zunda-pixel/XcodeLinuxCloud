import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOCore
import NIOFoundationCompat
import ServiceLifecycle
import XcodeLinuxCloudCore

/// The only thing that a stranger can do: present the secret that the owner carried to the machine.
struct PairingAPI: Sendable {
  let desk: PairingDesk
  let credentials: CredentialStore
  let failures: FailedAttempts
  /// How long a new client may take to use its token for the first time.
  let timeToUse: Duration

  private static let maximumSize = 4096
  private static let timeToSend = Duration.seconds(10)

  @Sendable
  func pair(
    _ request: Request, _ context: CoordinatorRequestContext
  ) async throws -> Response {
    let claim: PairingDesk.Claim
    do {
      let body = try await withTimeout(Self.timeToSend) {
        try await request.body.collect(upTo: Self.maximumSize)
      }
      guard let body else { throw APIError(.tooSlow) }
      let pairing = try APICoding.decode(
        PairingRequest.self, from: Data(body.readableBytesView))
      claim = try await desk.claim(
        pairing.secret, nonce: pairing.nonce, name: pairing.name, address: context.address)
    } catch PairingError.alreadyUsed {
      // Only somebody who knows the secret can get this answer, which means that two machines do.
      if await desk.shouldReportReuse() {
        context.logger.warning(
          """
          A pairing secret arrived again. If you did not repeat it, somebody else knows it. Revoke \
          the token of that pairing, if there is one
          """,
          metadata: ["address": "\(context.address)"])
      }
      throw await failures.failure(.pairingAlreadyUsed, from: context.remoteAddress)
    } catch {
      // The same answer as for a missing token. A stranger does not even learn whether the owner is
      // pairing a client right now.
      throw await failures.failure(.unauthorized, from: context.remoteAddress)
    }
    // Hummingbird does not tell a handler that its client is gone. `ConnectionGuard` closes the
    // connection in that case.
    context.channel.closeFuture.whenComplete { [desk] _ in
      Task { await desk.leave(claim) }
    }
    let answer = Answer(
      desk: desk, credentials: credentials, logger: context.logger,
      claim: claim, timeToUse: timeToUse)
    return Response(
      status: .ok,
      headers: [.contentType: "application/x-ndjson", .cacheControl: "no-store"],
      body: .init { try await answer.write(to: $0) })
  }

  /// The part of the answer that waits for the owner. Hummingbird does not report its errors, so
  /// they go to the log here.
  private struct Answer {
    let desk: PairingDesk
    let credentials: CredentialStore
    let logger: Logger
    let claim: PairingDesk.Claim
    let timeToUse: Duration

    func write(to writer: any ResponseBodyWriter) async throws {
      var writer = writer
      try await writer.write(line(.nonce(claim.nonce)))
      let grant: PairingDesk.Grant
      do {
        grant = try await withGracefulShutdownHandler {
          try await desk.grant(for: claim)
        } onGracefulShutdown: {
          // Otherwise the coordinator would not end before the owner has decided.
          Task { [desk] in await desk.closeAll() }
        }
      } catch {
        try await writer.write(line(.failed(APIError(pairing: error).code)))
        return try await writer.finish(nil)
      }
      // A write also succeeds if the client is gone, and its end can be noticed at any moment. Only
      // a request with the token shows that somebody has it.
      Task { [timeToUse, weak credentials, logger] in
        guard (try? await Task.sleep(for: timeToUse)) != nil else { return }
        await credentials?.revokeIfUnused(grant.credential.id, logger: logger)
      }
      try await writer.write(line(.token(grant.token)))
      try await writer.finish(nil)
    }
  }
}

extension CredentialStore {
  fileprivate func revokeIfUnused(_ id: CredentialID, logger: Logger) {
    guard !wasUsed(id) else { return }
    do {
      if try revoke(id) {
        logger.warning(
          "A new client never used its token, which is revoked now",
          metadata: ["credential": "\(id)"])
      }
    } catch {
      logger.error(
        "A new client never used its token, which could not be revoked",
        metadata: ["credential": "\(id)", "error": "\(error)"])
    }
  }
}

private func line(_ answer: PairingAnswer) throws -> ByteBuffer {
  ByteBuffer(bytes: try APICoding.encode(answer) + Data("\n".utf8))
}

extension APIError {
  fileprivate init(pairing error: any Error) {
    switch error {
    case PairingError.declined: self.init(.pairingDeclined)
    case PairingError.expired: self.init(.pairingExpired)
    case PairingError.alreadyUsed: self.init(.pairingAlreadyUsed)
    case PairingError.closed: self.init(.unavailable)
    default: self.init(.internalError)
    }
  }
}
