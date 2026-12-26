#if canImport(Darwin)
  import Darwin
#else
  import Glibc
#endif

/// Whether this process can reach only programs that share its network namespace (ADR-0007).
public enum NetworkIsolation {
  public static var isIsolated: Bool {
    guard let interfaces = if_nameindex() else { return false }
    defer { if_freenameindex(interfaces) }
    var names: [String] = []
    var next = interfaces
    while next.pointee.if_index != 0, let name = next.pointee.if_name {
      names.append(String(cString: name))
      next += 1
    }
    return names == ["lo"]
  }
}
