import HTTPTypes
import NIOCore
import NIOHTTPTypes
import NIOSSL

/// Closes connections that would otherwise let a stranger without a token use up memory or keep a
/// connection forever.
///
/// - Hummingbird reads the rest of a request after its answer, and ignores `Connection: close` in an
///   answer. So a connection ends if the answer is complete and the request is not, or if the answer
///   says so.
/// - After a request to change the protocol, SwiftNIO stops parsing and keeps everything that
///   arrives in memory, without a limit. The service has no use for such a request.
/// - The idle time of Hummingbird does not apply while an answer is being sent. So a connection ends
///   if the other side does not read its answers for some time.
/// - It also ends when the other side has finished sending, because then nobody waits for an answer.
final class ConnectionGuard: ChannelDuplexHandler, RemovableChannelHandler {
  typealias InboundIn = HTTPRequestPart
  typealias InboundOut = HTTPRequestPart
  typealias OutboundIn = HTTPResponsePart
  typealias OutboundOut = HTTPResponsePart

  private let stallTime: TimeAmount
  private var isReceiving = false
  private var isClosing = false
  /// Whether nothing more may arrive. Closing alone is not enough, because TLS waits for the other
  /// side for some seconds.
  private var isDeaf = false
  private var stall: Scheduled<Void>?

  init(stallTime: TimeAmount) {
    self.stallTime = stallTime
  }

  func channelRead(context: ChannelHandlerContext, data: NIOAny) {
    let part = unwrapInboundIn(data)
    // Also while the connection closes. SwiftNIO parses until TLS is done with the other side.
    if case .head(let head) = part,
      head.method == .connect || head.headerFields[.upgrade] != nil
    {
      isClosing = true
      isDeaf = true
      context.close(promise: nil)
      return
    }
    // Hummingbird must not start on another request while the connection closes.
    if isClosing { return }
    switch part {
    case .head: isReceiving = true
    case .body: break
    case .end: isReceiving = false
    }
    context.fireChannelRead(data)
  }

  /// Every read from the network passes here first.
  func read(context: ChannelHandlerContext) {
    if !isDeaf { context.read() }
  }

  func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
    switch unwrapOutboundIn(data) {
    case .head(var head)
    where (isReceiving || head.headerFields[.connection] == "close")
      && head.status.kind != .informational:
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

  /// Somebody else closes the connection, for example because its token was revoked. TLS then waits
  /// some seconds for the other side. What arrives in the meantime must not complete a request.
  func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
    if mode == .all { isClosing = true }
    context.close(mode: mode, promise: promise)
  }

  /// Hummingbird keeps the connection when the other side has finished sending, in case it still reads
  /// an answer. Our clients do not do that. They are gone, and a pairing or an upload must end.
  func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
    if case ChannelEvent.inputClosed = event {
      isClosing = true
      // Behind TLS, which would wait for an answer that can no longer come.
      let network = try? context.pipeline.syncOperations.context(
        handlerType: NIOSSLServerHandler.self)
      (network ?? context).close(promise: nil)
    }
    context.fireUserInboundEventTriggered(event)
  }

  func handlerRemoved(context: ChannelHandlerContext) {
    stall?.cancel()
    stall = nil
  }
}
