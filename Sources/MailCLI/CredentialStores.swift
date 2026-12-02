import Foundation
import MailCredentials

#if canImport(Security)
  import MailCredentialsKeychain
#endif

/// Which credential store the client uses (0012: secrets live in the Keychain only).
enum CredentialStores {
  /// How the credential store is named to people.
  static let displayName = "the Keychain"

  /// What to do when the Keychain refuses access.
  static let accessHint: HumanText =
    "If macOS asked for access to the Keychain, choose Always Allow (a newly built "
    + "\(AppIdentity.name) asks again). Over SSH or without a logged-in desktop session the "
    + "Keychain cannot ask, so run the command in a Terminal on this Mac."

  /// The store for a real run.
  ///
  /// - On Apple platforms: the login keychain. A command-line binary built with `swift build`
  ///   is unsigned and has no keychain entitlement, so it cannot use the data protection
  ///   keychain or iCloud Keychain; its items stay on this Mac.
  /// - Elsewhere: none yet (the Linux client is a later stage, 0017). Secrets are never put in
  ///   a file instead.
  static func live(
    dataDirectory: URL, variables: [String: String], warn: @Sendable (String) -> Void
  ) throws -> any CredentialStore {
    #if MAIL_APP_TEST_CREDENTIALS
      if let path = variables[testStoreVariable] {
        let store = try InsecureTestCredentialStore(path: path)
        warn(
          "\(AppIdentity.name): WARNING: \(testStoreVariable) is set: secrets are kept "
            + "unencrypted in \(TextWidth.sanitize(store.url.path)) (for tests only)\n")
        return store
      }
    #endif
    #if canImport(Security)
      return KeychainCredentialStore(
        configuration: KeychainConfiguration(
          service: AppIdentity.keychainService, synchronizable: false,
          useDataProtectionKeychain: false))
    #else
      throw CLIError(
        .platformUnsupported,
        "Storing passwords is not supported on this platform yet: \(AppIdentity.name) keeps "
          + "secrets only in the system Keychain, which exists on Apple platforms. Accounts "
          + "cannot be added or synced here.")
    #endif
  }
}
