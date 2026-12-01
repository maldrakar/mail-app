#if canImport(Security)
  import Foundation
  import MailCredentials
  import MailCredentialsKeychain
  import MailModel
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
