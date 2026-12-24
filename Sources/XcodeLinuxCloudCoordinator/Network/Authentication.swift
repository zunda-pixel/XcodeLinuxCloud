import Hummingbird
import XcodeLinuxCloudCore

/// Lets only requests with a valid token pass, whatever they ask for.
///
/// An unknown path needs a token too, so that a stranger cannot find out what exists.
struct Authentication: RouterMiddleware {
  let credentials: CredentialStore

  func handle(
    _ request: Request, context: CoordinatorRequestContext,
    next: (Request, CoordinatorRequestContext) async throws -> Response
  ) async throws -> Response {
    let values = request.headers[values: .authorization]
    guard values.count == 1, let value = values.first, value.hasPrefix("Bearer "),
      let token = Secret(text: String(value.dropFirst("Bearer ".count))),
      let credential = await credentials.authenticate(token)
    else { throw APIError(.unauthorized) }
    var context = context
    context.credential = credential
    return try await next(request, context)
  }
}
