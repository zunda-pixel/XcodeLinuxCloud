#if canImport(Security)
  import Foundation
  import Security
  import XcodeLinuxCloudCore

  /// Keeps the token in the Keychain of the user (ADR-0007).
  struct KeychainTokenStore: TokenStore {
    /// One item for each certificate, because a new certificate comes with a new token.
    private func query(for coordinator: PairedCoordinator) -> [String: Any] {
      [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "XcodeLinuxCloud",
        kSecAttrAccount as String:
          ContentDigest(of: Data(coordinator.certificate.utf8)).hexadecimal,
      ]
    }

    func load(for coordinator: PairedCoordinator) throws -> Secret? {
      var query = query(for: coordinator)
      query[kSecReturnData as String] = true
      query[kSecMatchLimit as String] = kSecMatchLimitOne
      var result: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &result)
      if status == errSecItemNotFound { return nil }
      guard status == errSecSuccess, let data = result as? Data else {
        throw PairingStoreError.keychain(status)
      }
      return Secret(text: String(decoding: data, as: UTF8.self))
    }

    func save(_ token: Secret, for coordinator: PairedCoordinator) throws {
      try remove(for: coordinator)
      var query = query(for: coordinator)
      query[kSecAttrLabel as String] = "Token for the coordinator of XcodeLinuxCloud"
      query[kSecValueData as String] = Data(token.text.utf8)
      let status = SecItemAdd(query as CFDictionary, nil)
      guard status == errSecSuccess else { throw PairingStoreError.keychain(status) }
    }

    func remove(for coordinator: PairedCoordinator) throws {
      let status = SecItemDelete(query(for: coordinator) as CFDictionary)
      guard status == errSecSuccess || status == errSecItemNotFound else {
        throw PairingStoreError.keychain(status)
      }
    }
  }
#endif
