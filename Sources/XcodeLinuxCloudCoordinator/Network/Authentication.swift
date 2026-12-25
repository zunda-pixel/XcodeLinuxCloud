import Hummingbird
import XcodeLinuxCloudCore

/// Lets only requests with a valid token pass, whatever they ask for.
///
/// An unknown path needs a token too, so that a stranger cannot find out what exists.
struct Authentication: RouterMiddleware {
  let credentials: CredentialStore
  let connections: ConnectionLimits
  let failures: FailedAttempts

  func handle(
    _ request: Request, context: CoordinatorRequestContext,
    next: (Request, CoordinatorRequestContext) async throws -> Response
  ) async throws -> Response {
    let values = request.headers[values: .authorization]
    guard values.count == 1, let value = values.first, value.hasPrefix("Bearer "),
      let token = Secret(text: String(value.dropFirst("Bearer ".count))),
      let credential = await credentials.authenticate(
        token, onSuccess: { [connections] in connections.trust(context.channel, credential: $0.id) }
      )
    else { throw await failures.failure(.unauthorized, from: context.remoteAddress) }
    var context = context
    context.credential = credential
    return try await next(request, context)
  }
}
