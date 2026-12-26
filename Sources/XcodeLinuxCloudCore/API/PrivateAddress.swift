#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

/// An address of a coordinator: a private one or a loopback one (ADR-0004).
///
/// Everything else is refused, also what is merely unknown. A wildcard would include networks that
/// the owner did not think of.
public struct PrivateAddress: Hashable, Sendable, CustomStringConvertible {
  public let description: String

  /// - Parameter text: A numeric address. A name could change its meaning later.
  public init?(_ text: String) {
    // C would ignore everything after a zero byte.
    guard !text.utf8.contains(0), Self.isPrivateIPv4(text) || Self.isPrivateIPv6(text)
    else { return nil }
    description = text
  }

  private static func isPrivateIPv4(_ text: String) -> Bool {
    // Not `inet_pton`. On macOS it reads 010.0.0.1 as 10.0.0.1, but whoever connects could read the
    // zero as octal and reach 8.0.0.1, which is public.
    let bytes = text.split(separator: ".").compactMap { UInt8($0) }
    guard bytes.count == 4, bytes.map(String.init).joined(separator: ".") == text else {
      return false
    }
    return switch (bytes[0], bytes[1]) {
    case (127, _), (10, _), (172, 16...31), (192, 168): true
    // Shared address space (RFC 6598). VPNs such as Tailscale use it.
    case (100, 64...127): true
    default: false
    }
  }

  private static func isPrivateIPv6(_ text: String) -> Bool {
    var address = in6_addr()
    guard inet_pton(AF_INET6, text, &address) == 1 else { return false }
    let bytes = withUnsafeBytes(of: address) { Array($0) }
    let isLoopback = bytes.dropLast().allSatisfy { $0 == 0 } && bytes.last == 1
    // Unique local addresses (RFC 4193). This leaves out IPv4 addresses mapped to IPv6.
    return isLoopback || bytes[0] & 0xFE == 0xFC
  }
}
