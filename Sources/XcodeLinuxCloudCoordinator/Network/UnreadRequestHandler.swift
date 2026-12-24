import HTTPTypes
import NIOCore
import NIOHTTPTypes

/// Closes a connection when the answer is complete but the request is not.
///
/// Hummingbird reads the rest of a request after the answer, and also ignores `Connection: close`
/// in an answer. A stranger without a token could therefore send forever and keep a connection.
final class UnreadRequestHandler: ChannelDuplexHandler, RemovableChannelHandler {
  typealias InboundIn = HTTPRequestPart
  typealias InboundOut = HTTPRequestPart
  typealias OutboundIn = HTTPResponsePart
  typealias OutboundOut = HTTPResponsePart

  private var isReceiving = false
  private var isClosing = false

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    // Hummingbird must not start on another request while the connection closes.
    if isClosing { return }
    switch unwrapInboundIn(data) {
    case .head: isReceiving = true
    case .body: break
    case .end: isReceiving = false
    }
    context.fireChannelRead(data)
  }

  func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
    switch unwrapOutboundIn(data) {
    case .head(var head) where isReceiving && head.status.kind != .informational:
      head.headerFields[.connection] = "close"
      isClosing = true
      context.write(wrapOutboundOut(.head(head)), promise: promise)
    case .end where isClosing:
      context.writeAndFlush(data, promise: promise)
      context.close(promise: nil)
    default:
      context.write(data, promise: promise)
    }
  }
}
