import Hummingbird
import NIOCore
import XcodeLinuxCloudCore

/// A request before its role is known. `credential` is set once ``Authentication`` has run.
struct CoordinatorRequestContext: RequestContext {
  var coreContext: CoreRequestContextStorage
  var credential: Credential?
  let channel: any Channel

  init(source: ApplicationRequestContextSource) {
    coreContext = .init(source: source)
    channel = source.channel
  }

  /// From the connection, never from a header, which the other side could choose.
  var address: String { channel.remoteAddress?.ipAddress ?? "unknown" }

  var remoteAddress: RemoteAddress { RemoteAddress(channel.remoteAddress) }
}

/// A request from a paired client. A route with this context cannot forget to check the role.
struct ClientRequestContext: ChildRequestContext {
  var coreContext: CoreRequestContextStorage
  let client: ClientID

  init(context: CoordinatorRequestContext) throws {
    guard case .client(let client) = context.credential?.role else { throw APIError(.forbidden) }
    coreContext = context.coreContext
    self.client = client
  }
}
