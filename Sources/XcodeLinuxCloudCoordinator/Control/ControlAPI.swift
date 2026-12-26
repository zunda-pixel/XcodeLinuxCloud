import Foundation
import HTTPTypes
import Hummingbird
import Logging
import NIOCore
import NIOFoundationCompat
import ServiceLifecycle
import XcodeLinuxCloudCore

struct ControlRequestContext: RequestContext {
  var coreContext: CoreRequestContextStorage
  let channel: any Channel

  init(source: ApplicationRequestContextSource) {
    coreContext = .init(source: source)
    channel = source.channel
  }
}

/// What the owner can do on the PC itself.
///
/// There is no token here. Only root and the user of the coordinator can enter the directory of the
/// socket, and both can do all of this anyway.
actor ControlAPI {
  struct Endpoint: Sendable {
    let address: PrivateAddress
    let port: Int
    let certificate: String
  }

  private static let maximumSize = 4096

  private let desk: PairingDesk
  private let credentials: CredentialStore
  private let endpoint: Endpoint
  private var current: (id: UUID, offer: PairingDesk.Offer)?

  init(desk: PairingDesk, credentials: CredentialStore, endpoint: Endpoint) {
    self.desk = desk
    self.credentials = credentials
    self.endpoint = endpoint
  }

  nonisolated func router() -> Router<ControlRequestContext> {
    let router = Router(context: ControlRequestContext.self)
    router.add(middleware: ControlErrors())
    router.post("pairing", use: pair)
    router.post("pairing/decision", use: decide)
    router.post("runners", use: addRunner)
    router.get("credentials", use: list)
    router.delete("credentials", use: revokeAll)
    router.delete("credentials/{credential}", use: revoke)
    return router
  }

  // MARK: Pairing

  /// Opens a pairing for as long as the command stays connected.
  @Sendable
  private func pair(
    _ request: Request, _ context: ControlRequestContext
  ) async throws -> Response {
    let offer = try await desk.open()
    let id = UUID()
    current = (id, offer)
    let channel = context.channel
    channel.closeFuture.whenComplete { [desk] _ in
      Task { await desk.close(offer) }
    }
    let text = try PairingText(
      address: endpoint.address, port: endpoint.port, certificate: endpoint.certificate,
      secret: offer.secret
    ).text
    return Response(
      status: .ok, headers: [.contentType: "application/x-ndjson"],
      body: .init { [desk] writer in
        var writer = writer
        try await writer.write(Self.line(.opened(id: id, text: text)))
        do {
          let request = try await withGracefulShutdownHandler {
            try await desk.request(for: offer)
          } onGracefulShutdown: {
            Task { await desk.close(offer) }
          }
          try await writer.write(
            Self.line(.requested(address: request.address, name: request.name)))
        } catch let error as PairingError {
          try await writer.write(Self.line(.failed(error)))
          return try await writer.finish(nil)
        }
        // The decision arrives on another connection. This one shows that the command still runs.
        try await withGracefulShutdownHandler {
          try await channel.closeFuture.get()
        } onGracefulShutdown: {
          channel.close(promise: nil)
        }
      })
  }

  @Sendable
  private func decide(
    _ request: Request, _ context: ControlRequestContext
  ) async throws -> Response {
    let decision = try await Self.read(PairingDecision.self, from: request)
    guard let offer = current?.offer, current?.id == decision.id else {
      throw PairingError.closed
    }
    guard let code = decision.code else {
      try await desk.decline(offer)
      return Response(status: .noContent)
    }
    let credential = try await desk.accept(offer, code: code)
    return try .json(CredentialSummary(credential, isRevocationUnfinished: false))
  }

  private static func read<Value: Decodable>(
    _ type: Value.Type, from request: Request
  ) async throws -> Value {
    // A request that never ends would keep the service from ending.
    let body = try await withTimeout(.seconds(10)) {
      try await request.body.collect(upTo: Self.maximumSize)
    }
    guard let body else { throw ControlFailure(message: "The request took too long") }
    return try APICoding.decode(type, from: Data(body.readableBytesView))
  }

  private static func line(_ event: PairingEvent) throws -> ByteBuffer {
    ByteBuffer(bytes: try APICoding.encode(event) + Data("\n".utf8))
  }

  // MARK: Tokens

  /// The runner is on this PC, and the owner carries the token there. So it needs no pairing.
  @Sendable
  private func addRunner(
    _ request: Request, _ context: ControlRequestContext
  ) async throws -> Response {
    let name = try await Self.read(RunnerTokenRequest.self, from: request).name
    let (credential, token) = try await credentials.issue(.runner(RunnerID()), name: name)
    return try .json(
      RunnerToken(
        credential: CredentialSummary(credential, isRevocationUnfinished: false), token: token.text)
    )
  }

  @Sendable
  private func list(
    _ request: Request, _ context: ControlRequestContext
  ) async throws -> Response {
    try .json(await credentials.summaries())
  }

  @Sendable
  private func revoke(
    _ request: Request, _ context: ControlRequestContext
  ) async throws -> Response {
    let text = try context.parameters.require("credential")
    guard let uuid = UUID(uuidString: text), try await credentials.revoke(CredentialID(uuid))
    else { throw ControlFailure(message: "There is no token with this ID") }
    return Response(status: .noContent)
  }

  @Sendable
  private func revokeAll(
    _ request: Request, _ context: ControlRequestContext
  ) async throws -> Response {
    try await desk.revokeAll()
    return Response(status: .noContent)
  }
}

/// Tells the owner everything, unlike ``ErrorAnswers``.
private struct ControlErrors: RouterMiddleware {
  func handle(
    _ request: Request, context: ControlRequestContext,
    next: (Request, ControlRequestContext) async throws -> Response
  ) async throws -> Response {
    do {
      return try await next(request, context)
    } catch let error as PairingError {
      return try .json(
        ControlFailure(pairing: error, message: error.explanation), status: .conflict)
    } catch let error as ControlFailure {
      return try .json(error, status: .notFound)
    } catch {
      return try .json(
        ControlFailure(message: String(describing: error)), status: .internalServerError)
    }
  }
}

extension PairingError {
  /// For the owner, who can see more than a client.
  var explanation: String {
    switch self {
    case .alreadyOpen: "Another command is pairing a client at the moment."
    case .refused: "The secret is wrong."
    case .alreadyUsed, .usedTwice:
      "The secret arrived twice, so somebody else may know it. Nobody got a token."
    case .expired: "The time for this pairing is over."
    case .declined: "The pairing was declined."
    case .clientLeft: "The client gave up or lost its connection. It has no token."
    case .noRequest: "No client is waiting for a decision."
    case .wrongCode: "This is not the code that the client shows."
    case .closed: "The pairing has ended."
    }
  }
}
