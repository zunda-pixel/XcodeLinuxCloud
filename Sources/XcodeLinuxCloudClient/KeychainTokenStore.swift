#if canImport(Security)
  import Foundation
  import Security
  import XcodeLinuxCloudCore
  import XcodeLinuxCloudFiles

  /// Keeps the token in the Keychain of the user (ADR-0007).
  struct KeychainTokenStore: TokenStore {
    /// Every item with this name belongs to `xlc`, and `removeAll` deletes them all. This includes a
    /// pairing in another configuration directory, because an item does not tell its directory.
    private static let service = "XcodeLinuxCloud xlc client token"

    /// One item for each certificate, so that a token can never reach another coordinator.
    private func query(for coordinator: PairedCoordinator) -> [String: Any] {
      [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: Self.service,
        kSecAttrAccount as String:
          ContentDigest(of: Data(coordinator.certificate.utf8)).hexadecimal,
        kSecAttrSynchronizable as String: false,
      ]
    }

    func load(
      for coordinator: PairedCoordinator, in directory: StorageDirectory
    ) throws -> Secret? {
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

    func save(
      _ token: Secret, for coordinator: PairedCoordinator, in directory: StorageDirectory
    ) throws {
      var query = query(for: coordinator)
      query[kSecAttrLabel as String] = "Token for the coordinator of XcodeLinuxCloud"
      query[kSecValueData as String] = Data(token.text.utf8)
      let status = SecItemAdd(query as CFDictionary, nil)
      guard status == errSecSuccess else { throw PairingStoreError.keychain(status) }
    }

    /// Does not read the tokens, so it works even if the user refuses that.
    func removeAll(in directory: StorageDirectory) throws -> Bool {
      let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: Self.service,
        kSecAttrSynchronizable as String: false,
      ]
      // Depending on the Keychain, one call deletes one item or all of them.
      for count in 0..<100 {
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecItemNotFound { return count > 0 }
        guard status == errSecSuccess else { throw PairingStoreError.keychain(status) }
      }
      return true
    }
  }
#endif
