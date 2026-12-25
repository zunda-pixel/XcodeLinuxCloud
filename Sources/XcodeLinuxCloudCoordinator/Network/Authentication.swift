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
      let credential = await credentials.authenticate(token)
    else { throw await failures.failure(.unauthorized, from: context.remoteAddress) }
    connections.trust(context.channel, credential: credential.id)
    // A revocation closes the connections that it finds. One that came just before the line above
    // has not found this one, so it has to end here.
    guard await credentials.authenticate(token) != nil else {
      throw FinalAnswer(error: APIError(.unauthorized))
    }
    var context = context
    context.credential = credential
    return try await next(request, context)
  }
}
