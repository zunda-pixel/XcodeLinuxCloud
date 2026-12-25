import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import NIOFoundationCompat
import XcodeLinuxCloudCore

/// The only thing that a stranger can do: present the secret that the owner carried to the machine.
struct PairingAPI: Sendable {
  let desk: PairingDesk
  let credentials: CredentialStore
  let failures: FailedAttempts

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
      // Only somebody who knows the secret can get this answer.
      throw APIError(.pairingAlreadyUsed)
    } catch {
      // The same answer as for a missing token. A stranger does not even learn whether the owner is
      // pairing a client right now.
      throw await failures.unauthorized(from: context.addressGroup)
    }
    // Hummingbird does not tell a handler that its client is gone. `ConnectionGuard` closes the
    // connection in that case.
    context.channel.closeFuture.whenComplete { [desk] _ in
      Task { await desk.leave(claim) }
    }
    return Response(
      status: .ok,
      headers: [.contentType: "application/x-ndjson", .cacheControl: "no-store"],
      body: .init { [desk, credentials] writer in
        var writer = writer
        try await writer.write(line(.nonce(claim.nonce)))
        let grant: PairingDesk.Grant
        do {
          grant = try await desk.grant(for: claim)
        } catch {
          try await writer.write(line(.failed(APIError(pairing: error).code)))
          return try await writer.finish(nil)
        }
        do {
          try await writer.write(line(.token(grant.token)))
          try await writer.finish(nil)
        } catch {
          // Nobody has this token.
          try await credentials.revoke(grant.credential.id)
          throw error
        }
      })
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
