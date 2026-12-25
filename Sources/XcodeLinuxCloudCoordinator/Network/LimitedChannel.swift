import HummingbirdCore
import Logging
import NIOCore

/// Closes a connection before TLS begins if there are too many.
struct LimitedChannel<Base: ServerChildChannel>: ServerChildChannel {
  let base: Base
  let limits: ConnectionLimits

  struct TooManyConnections: Error {}

  func setup(channel: any Channel, logger: Logger) -> EventLoopFuture<Base.Value> {
    guard limits.admit(channel) else {
      // A failed setup alone would leave the connection open.
      channel.close(promise: nil)
      return channel.eventLoop.makeFailedFuture(TooManyConnections())
    }
    return base.setup(channel: channel, logger: logger)
  }

  func handle(value: Base.Value, logger: Logger) async {
    await base.handle(value: value, logger: logger)
  }
}
