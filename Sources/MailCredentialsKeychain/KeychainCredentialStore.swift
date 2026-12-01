// Apple-only (0017): without the Security framework (Linux) this module is empty.
#if canImport(Security)
  import Foundation
  import MailCredentials
  import MailModel
  import Security

  /// Where and how ``KeychainCredentialStore`` keeps its items.
  ///
  /// The defaults follow 0012: items are synchronizable through iCloud Keychain and live in the
  /// data protection keychain. Both need a signed app with a keychain access group entitlement
  /// (`keychain-access-groups`, or the application identifier); an unsigned command-line binary
  /// gets ``MailCredentials/CredentialStoreError/failed(_:)`` with `errSecMissingEntitlement`.
  /// Such a binary (a `swift test` run, for example) must use
  /// `useDataProtectionKeychain: false` and `synchronizable: false`, which on macOS selects the
  /// login keychain.
  public struct KeychainConfiguration: Hashable, Sendable {
    /// The item's service attribute (`kSecAttrService`); one service holds one item per
    /// account. The account attribute is the account's identifier.
    public var service: String
    /// The keychain access group (`kSecAttrAccessGroup`) to keep items in, for sharing between
    /// the apps of one team; `nil` uses the app's default group. Must be one of the app's
    /// entitled groups.
    public var accessGroup: String?
    /// Whether items are synchronizable through iCloud Keychain (`kSecAttrSynchronizable`).
    /// They then reach the user's other devices when iCloud Keychain is on, and stay on this
    /// device otherwise.
    public var synchronizable: Bool
    /// Whether to use the data protection keychain (`kSecUseDataProtectionKeychain`). Keep it
    /// `true` on iOS and watchOS, which have no other keychain. On macOS `false` selects the
    /// file-based login keychain, which has no synchronizable items: ``synchronizable`` is then
    /// ignored and items stay on this Mac.
    public var useDataProtectionKeychain: Bool

    /// Creates a configuration.
    public init(
      service: String, accessGroup: String? = nil, synchronizable: Bool = true,
      useDataProtectionKeychain: Bool = true
    ) {
      self.service = service
      self.accessGroup = accessGroup
      self.synchronizable = synchronizable
      self.useDataProtectionKeychain = useDataProtectionKeychain
    }
  }

  /// A ``MailCredentials/CredentialStore`` backed by the system Keychain (0012): one generic
  /// password item per account, under the configured service.
  ///
  /// Items are readable after the device's first unlock (`kSecAttrAccessibleAfterFirstUnlock`),
  /// so background sync works while the device is locked. Secrets are never logged; errors carry
  /// the OSStatus and the system's message for it only.
  ///
  /// ## One kind of item
  /// ``KeychainConfiguration/synchronizable`` is app-wide configuration, not a per-call choice.
  /// A store reads, replaces and deletes only items of its configured kind (synchronizable or
  /// local); items of the other kind are never touched. Deleting a synchronizable item deletes
  /// it on every device of the user's iCloud Keychain, so it must never happen as a side effect
  /// of writing a local one. An app that changes the setting therefore sees no stored secrets
  /// (its users sign in again) unless it migrates them explicitly with two stores. In the
  /// file-based login keychain (``KeychainConfiguration/useDataProtectionKeychain`` `false`)
  /// there is only one kind.
  public struct KeychainCredentialStore: CredentialStore {
    /// Where items are kept.
    public let configuration: KeychainConfiguration

    /// Creates a store.
    public init(configuration: KeychainConfiguration) {
      self.configuration = configuration
    }

    public func secret(for account: AccountID) async throws -> AccountSecret? {
      var query = baseQuery(account)
      query[kSecReturnData] = true
      query[kSecMatchLimit] = kSecMatchLimitOne
      var result: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &result)
      if status == errSecItemNotFound { return nil }
      try Self.check(status, "reading")
      guard let data = result as? Data else {
        throw CredentialStoreError.unreadableItem("the keychain item holds no data")
      }
      guard let secret = AccountSecret(keychainData: data) else {
        throw CredentialStoreError.unreadableItem("the keychain item is not in a known format")
      }
      return secret
    }

    public func setSecret(_ secret: AccountSecret, for account: AccountID) async throws {
      let data = secret.keychainData()
      let query = baseQuery(account)
      var attributes: [CFString: Any] = [kSecValueData: data]
      if configuration.useDataProtectionKeychain {
        attributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
      }
      // Update in place, so a failure never leaves the account without its old secret.
      let updated = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
      if updated == errSecItemNotFound {
        var item = query
        item.merge(attributes) { _, new in new }
        item[kSecAttrLabel] = "Mail account \(account)"
        try Self.check(SecItemAdd(item as CFDictionary, nil), "adding")
      } else {
        try Self.check(updated, "updating")
      }
    }

    /// Removes the account's item of the configured kind; an item of the other kind stays.
    public func deleteSecret(for account: AccountID) async throws {
      let status = SecItemDelete(baseQuery(account) as CFDictionary)
      if status == errSecItemNotFound { return }
      try Self.check(status, "removing")
    }

    /// The query for the account's item of the configured kind.
    private func baseQuery(_ account: AccountID) -> [CFString: Any] {
      var query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: configuration.service,
        kSecAttrAccount: account.description,
        kSecUseDataProtectionKeychain: configuration.useDataProtectionKeychain,
      ]
      // The file-based keychain has no synchronizable items and ignores the attribute in
      // queries (with it, a query for one kind would match the other).
      if configuration.useDataProtectionKeychain {
        query[kSecAttrSynchronizable] = configuration.synchronizable
      }
      if let group = configuration.accessGroup { query[kSecAttrAccessGroup] = group }
      return query
    }

    private static func check(_ status: OSStatus, _ action: String) throws {
      guard status != errSecSuccess else { return }
      let message = SecCopyErrorMessageString(status, nil) as String? ?? "no description"
      let detail = "\(action) the keychain item failed with OSStatus \(status) (\(message))"
      switch status {
      case errSecInteractionNotAllowed, errSecNotAvailable:
        throw CredentialStoreError.temporarilyUnavailable(detail)
      case errSecDecode:
        throw CredentialStoreError.unreadableItem(detail)
      default:
        throw CredentialStoreError.failed(detail)
      }
    }
  }
#endif
