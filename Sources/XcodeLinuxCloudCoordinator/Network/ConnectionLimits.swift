import NIOConcurrencyHelpers
import NIOCore

/// Limits connections, so that strangers cannot take the place of paired clients (ADR-0007).
///
/// Every connection begins as one of a stranger. It stops being one with its first valid token.
final class ConnectionLimits: Sendable {
  private struct Connection {
    let group: AddressGroup
    let channel: any Channel
    var credential: CredentialID?
  }

  private let limits: CoordinatorServer.Configuration.Connections
  private let open = NIOLockedValueBox<[ObjectIdentifier: Connection]>([:])

  init(_ limits: CoordinatorServer.Configuration.Connections) {
    self.limits = limits
  }

  /// Returns `false` if there are too many connections already. The caller then closes this one.
  func admit(_ channel: any Channel) -> Bool {
    let id = ObjectIdentifier(channel)
    let group = AddressGroup(channel.remoteAddress)
    let isAdmitted = open.withLockedValue { open in
      let ofGroup = open.values.filter { $0.group == group }
      guard ofGroup.count < limits.perAddress,
        ofGroup.count(where: { $0.credential == nil }) < limits.strangersPerAddress,
        open.values.count(where: { $0.credential == nil }) < limits.strangers
      else { return false }
      open[id] = Connection(group: group, channel: channel)
      return true
    }
    if isAdmitted {
      channel.closeFuture.whenComplete { [open] _ in
        open.withLockedValue { $0[id] = nil }
      }
    }
    return isAdmitted
  }

  /// Records that a valid token arrived on this connection.
  func trust(_ channel: any Channel, credential: CredentialID) {
    open.withLockedValue { $0[ObjectIdentifier(channel)]?.credential = credential }
  }

  /// Closes the connections of a token that is no longer valid, whatever they are doing.
  func close(credential: CredentialID) {
    let channels = open.withLockedValue { open in
      open.values.filter { $0.credential == credential }.map(\.channel)
    }
    for channel in channels { channel.close(promise: nil) }
  }
}

/// The addresses that count as one machine.
struct AddressGroup: Hashable, Sendable {
  private let bytes: [UInt8]

  init(_ address: SocketAddress?) {
    switch address {
    case .v4(let address):
      bytes = withUnsafeBytes(of: address.address.sin_addr) { Array($0) }
    case .v6(let address):
      // A machine can choose any address in its network of 64 bits.
      bytes = withUnsafeBytes(of: address.address.sin6_addr) { Array($0.prefix(8)) }
    case .unixDomainSocket, nil: bytes = []
    }
  }
}
