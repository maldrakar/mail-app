#if canImport(Security)
  import Foundation
  import MailCredentials
  import MailCredentialsKeychain
  import MailModel
  import Security
  import Testing

  /// Exercises the real Keychain. Opt-in (`MAIL_KEYCHAIN_TESTS=1`), and not part of
  /// scripts/check.sh: it writes to the login keychain of the machine that runs it, and a locked
  /// keychain could show a password prompt.
  ///
  /// A `swift test` binary is unsigned and has no keychain entitlements, so it can use only the
  /// file-based login keychain without synchronizable items; the data protection keychain and
  /// iCloud Keychain items are checked only to fail with a clear error.
  @Suite(
    .serialized, .timeLimit(.minutes(1)),
    .enabled(
      if: ProcessInfo.processInfo.environment["MAIL_KEYCHAIN_TESTS"] == "1",
      "opt-in: set MAIL_KEYCHAIN_TESTS=1"))
  struct KeychainCredentialStoreTests {
    /// A service name unique to this run, so runs never see each other's items.
    static let service = "mail-app.tests.\(UUID().uuidString)"

    static let local = KeychainCredentialStore(
      configuration: KeychainConfiguration(
        service: service, synchronizable: false, useDataProtectionKeychain: false))

    @Test func storesReplacesReadsAndDeletesSecrets() async throws {
      let account = AccountID()
      let other = AccountID()
      do {
        try await exercise(account, other)
      } catch {
        try? await Self.local.deleteSecret(for: account)
        try? await Self.local.deleteSecret(for: other)
        throw error
      }
      // The items are gone, whatever the expectations said.
      try await Self.local.deleteSecret(for: account)
      try await Self.local.deleteSecret(for: other)
    }

    private func exercise(_ account: AccountID, _ other: AccountID) async throws {
      #expect(try await Self.local.secret(for: account) == nil)
      try await Self.local.setSecret(.password("first"), for: account)
      try await Self.local.setSecret(
        .oauth(OAuthTokens(accessToken: "at", refreshToken: "rt", expiresAt: nil)), for: other)
      #expect(try await Self.local.secret(for: account) == .password("first"))
      try await Self.local.setSecret(.appPassword("second"), for: account)
      #expect(try await Self.local.secret(for: account) == .appPassword("second"))
      #expect(
        try await Self.local.secret(for: other)
          == .oauth(OAuthTokens(accessToken: "at", refreshToken: "rt", expiresAt: nil)))
      try await Self.local.deleteSecret(for: account)
      try await Self.local.deleteSecret(for: account)
      #expect(try await Self.local.secret(for: account) == nil)
      #expect(try await Self.local.secret(for: other) != nil)
    }

    /// Removes every item of this run's service, whatever a test left (also after a failure).
    static func removeAllItems() {
      let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword, kSecAttrService: service,
        kSecUseDataProtectionKeychain: false,
      ]
      // Deletes every matching item; the file-based keychain matches all by default.
      var status = SecItemDelete(query as CFDictionary)
      while status == errSecSuccess { status = SecItemDelete(query as CFDictionary) }
      #expect(status == errSecItemNotFound, "cleaning up failed with OSStatus \(status)")
    }

    /// The account and label attributes of every item of this run's service.
    static func items() -> [(account: String, label: String)] {
      let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword, kSecAttrService: service,
        kSecUseDataProtectionKeychain: false, kSecReturnAttributes: true,
        kSecMatchLimit: kSecMatchLimitAll,
      ]
      var result: CFTypeRef?
      let status = SecItemCopyMatching(query as CFDictionary, &result)
      guard status == errSecSuccess, let found = result as? [[CFString: Any]] else { return [] }
      return found.map {
        ($0[kSecAttrAccount] as? String ?? "", $0[kSecAttrLabel] as? String ?? "")
      }
    }

    @Test func keepsASeparateOutgoingSecretPerAccount() async throws {
      print("KEYCHAIN test service \(Self.service)")
      defer { Self.removeAllItems() }
      try await KeychainConformance.conformance(
        Self.local, accounts: (0..<4).map { _ in AccountID() })
      #expect(Self.items().isEmpty, "left: \(Self.items().map(\.account))")
    }

    @Test func theOutgoingSecretIsASecondItemBesideTheOneStoredAsBefore() async throws {
      defer { Self.removeAllItems() }
      let account = AccountID()
      // The account's item as stores before the outgoing secret wrote it: still read.
      let old: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword, kSecAttrService: Self.service,
        kSecAttrAccount: account.description, kSecUseDataProtectionKeychain: false,
        kSecValueData: AccountSecret.password("old").keychainData(),
        kSecAttrLabel: "Mail account \(account)",
      ]
      #expect(SecItemAdd(old as CFDictionary, nil) == errSecSuccess)
      try await KeychainConformance.expect(
        Self.local, account, holds: .init(secret: .password("old")))

      try await Self.local.setSeparateOutgoingSecret(.password("out"), for: account)
      let items = Self.items().sorted { $0.account < $1.account }
      #expect(items.map(\.account) == [account.description, "\(account)/outgoing"])
      #expect(
        items.map(\.label) == [
          "Mail account \(account)", "Mail account \(account) (outgoing server)",
        ])
      try await KeychainConformance.expect(
        Self.local, account, holds: .init(secret: .password("old"), outgoing: .password("out")))

      try await Self.local.deleteSecret(for: account)
      #expect(Self.items().isEmpty, "left: \(Self.items().map(\.account))")
    }

    @Test func theDataProtectionKeychainNeedsEntitlements() async throws {
      // Synchronizable items in the data protection keychain: what a signed app uses (0012).
      // An unsigned test binary lacks the entitlement, which must surface as an error, not as a
      // silently missing secret or a prompt.
      let synced = KeychainCredentialStore(
        configuration: KeychainConfiguration(service: Self.service))
      let account = AccountID()
      do {
        try await synced.setSecret(.password("x"), for: account)
        // A signed binary with the entitlement gets here: clean up and accept.
        print("KEYCHAIN the data protection keychain accepted a synchronizable item")
        #expect(try await synced.secret(for: account) == .password("x"))
        try await synced.deleteSecret(for: account)
      } catch let error as CredentialStoreError {
        guard case .failed(let detail) = error else {
          Issue.record("unexpected \(error)")
          return
        }
        print("KEYCHAIN the data protection keychain refused: \(detail)")
        #expect(detail.contains("-34018"), "expected errSecMissingEntitlement: \(detail)")
      }
    }
  }
#endif
