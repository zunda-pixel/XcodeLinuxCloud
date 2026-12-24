import HTTPTypes
import NIOCore
import NIOHTTPTypes

/// Closes connections that would otherwise let a stranger without a token use up memory or keep a
/// connection forever.
///
/// - Hummingbird reads the rest of a request after its answer, and ignores `Connection: close` in an
///   answer. So a connection ends if the answer is complete and the request is not.
/// - After a request to change the protocol, SwiftNIO stops parsing and keeps everything that
///   arrives in memory, without a limit. The service has no use for such a request.
/// - The idle time of Hummingbird does not apply while an answer is being sent. So a connection ends
///   if the other side does not read its answers for some time.
final class ConnectionGuard: ChannelDuplexHandler, RemovableChannelHandler {
  typealias InboundIn = HTTPRequestPart
  typealias InboundOut = HTTPRequestPart
  typealias OutboundIn = HTTPResponsePart
  typealias OutboundOut = HTTPResponsePart

  private let stallTime: TimeAmount
  private var isReceiving = false
  private var isClosing = false
  private var stall: Scheduled<Void>?

  init(stallTime: TimeAmount) {
    self.stallTime = stallTime
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    // Hummingbird must not start on another request while the connection closes.
    if isClosing { return }
    switch unwrapInboundIn(data) {
    case .head(let head):
      if head.method == .connect || head.headerFields[.upgrade] != nil {
        isClosing = true
        // Closing alone is not enough. TLS waits for the other side, and the data goes on arriving.
        try? context.channel.syncOptions?.setOption(.autoRead, value: false)
        context.close(promise: nil)
        return
      }
      isReceiving = true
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

  func channelWritabilityChanged(context: ChannelHandlerContext) {
    stall?.cancel()
    stall = nil
    let channel = context.channel
    if !channel.isWritable {
      stall = context.eventLoop.scheduleTask(in: stallTime) { channel.close(promise: nil) }
    }
    context.fireChannelWritabilityChanged()
  }

  func handlerRemoved(context: ChannelHandlerContext) {
    stall?.cancel()
    stall = nil
  }
}
