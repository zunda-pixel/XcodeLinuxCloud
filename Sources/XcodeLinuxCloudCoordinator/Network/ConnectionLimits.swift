import NIOConcurrencyHelpers
import NIOCore

/// Limits connections, so that strangers cannot take the place of paired clients (ADR-0007).
///
/// Every connection begins as one of a stranger. It stops being one with its first valid token.
final class ConnectionLimits: Sendable {
  private struct Connection {
    let address: RemoteAddress
    let channel: any Channel
    var credential: CredentialID?
  }

  private struct State {
    var open: [ObjectIdentifier: Connection] = [:]
    /// The last addresses from which each valid token has come. Their next connections begin without
    /// a token too, but strangers must not be able to take their places.
    var known: [CredentialID: [RemoteAddress]] = [:]

    func isStranger(_ connection: Connection) -> Bool {
      connection.credential == nil
        && !known.values.contains { $0.contains(connection.address) }
    }
  }

  private static let addressesPerToken = 8

  private let limits: CoordinatorServer.Configuration.Connections
  private let state = NIOLockedValueBox(State())

  init(_ limits: CoordinatorServer.Configuration.Connections) {
    self.limits = limits
  }

  /// Returns `false` if there are too many connections already. The caller then closes this one.
  func admit(_ channel: any Channel) -> Bool {
    let id = ObjectIdentifier(channel)
    let new = Connection(address: RemoteAddress(channel.remoteAddress), channel: channel)
    let isAdmitted = state.withLockedValue { state in
      let ofAddress = state.open.values.filter { $0.address == new.address }
      guard ofAddress.count < limits.perAddress,
        ofAddress.count(where: { $0.credential == nil }) < limits.strangersPerAddress,
        !state.isStranger(new)
          || state.open.values.count(where: state.isStranger) < limits.strangers
      else { return false }
      state.open[id] = new
      return true
    }
    if isAdmitted {
      channel.closeFuture.whenComplete { [state] _ in
        state.withLockedValue { $0.open[id] = nil }
      }
    }
    return isAdmitted
  }

  /// Records that a valid token arrived on this connection.
  func trust(_ channel: any Channel, credential: CredentialID) {
    state.withLockedValue { state in
      let id = ObjectIdentifier(channel)
      guard let address = state.open[id]?.address else { return }
      state.open[id]?.credential = credential
      guard state.known[credential]?.contains(address) != true else { return }
      state.known[credential, default: []].append(address)
      // IPv6 addresses change from time to time.
      if state.known[credential]!.count > Self.addressesPerToken {
        state.known[credential]!.removeFirst()
      }
    }
  }

  /// Closes the connections of a token that is no longer valid, whatever they are doing.
  func close(credential: CredentialID) {
    let channels = state.withLockedValue { state in
      state.known[credential] = nil
      return state.open.values.filter { $0.credential == credential }.map(\.channel)
    }
    for channel in channels { channel.close(promise: nil) }
  }
}

/// The address of a machine without the port.
struct RemoteAddress: Hashable, Sendable {
  private let bytes: [UInt8]

  init(_ address: SocketAddress?) {
    switch address {
    case .v4(let address):
      bytes = withUnsafeBytes(of: address.address.sin_addr) { Array($0) }
    case .v6(let address):
      // The whole address. Machines at home share the first 64 bits, so one of them could otherwise
      // take the places of all.
      bytes = withUnsafeBytes(of: address.address.sin6_addr) { Array($0) }
    case .unixDomainSocket, nil: bytes = []
    }
  }
}
