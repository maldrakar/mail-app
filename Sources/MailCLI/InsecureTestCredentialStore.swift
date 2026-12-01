// For tests only, and compiled only into test builds: debug builds (what `swift build` and
// `swift test` make) and builds made with `-Xswiftc -DMAIL_APP_TEST_CREDENTIALS` (the speed
// measurement script). A release build (`swift build -c release`) does not contain it, so the
// environment variable that selects it has no effect there.
#if DEBUG || MAIL_APP_TEST_CREDENTIALS
  import Foundation
  import MailCredentials
  import MailModel
  import Synchronization

  #if canImport(Darwin)
    import Darwin
  #elseif canImport(Glibc)
    import Glibc
  #elseif canImport(Musl)
    import Musl
  #endif

  /// A credential store in a plain file, so that separate runs of the executable share secrets
  /// in tests that must not touch the user's Keychain (the integration tests against the local
  /// test server, the speed measurement).
  ///
  /// It is selected only when ``CredentialStores/testStoreVariable`` names the file, and every
  /// run that uses it prints a warning. Secrets are stored unencrypted (owner-only permissions),
  /// which 0012 forbids for real use.
  final class InsecureTestCredentialStore: CredentialStore {
    let url: URL
    private let lock = Mutex(())

    init(path: String) throws {
      guard path.hasPrefix("/") else {
        throw CLIError(
          .usage, "\(CredentialStores.testStoreVariable) must be an absolute path")
      }
      url = URL(fileURLWithPath: path)
    }

    func secret(for account: AccountID) async throws -> AccountSecret? {
      try lock.withLock { _ in
        guard let encoded = try read()[account.description] else { return nil }
        guard let data = Data(base64Encoded: encoded),
          let secret = AccountSecret(keychainData: data)
        else { throw CredentialStoreError.unreadableItem("not a stored secret") }
        return secret
      }
    }

    func setSecret(_ secret: AccountSecret, for account: AccountID) async throws {
      try lock.withLock { _ in
        var items = try read()
        items[account.description] = secret.keychainData().base64EncodedString()
        try write(items)
      }
    }

    func deleteSecret(for account: AccountID) async throws {
      try lock.withLock { _ in
        var items = try read()
        guard items.removeValue(forKey: account.description) != nil else { return }
        try write(items)
      }
    }

    private func read() throws -> [String: String] {
      guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
      do {
        return try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
      } catch {
        throw CredentialStoreError.failed("cannot read the test credential file")
      }
    }

    private func write(_ items: [String: String]) throws {
      do {
        let data = try JSONEncoder().encode(items)
        let temporary = url.appendingPathExtension("tmp")
        guard
          FileManager.default.createFile(
            atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600])
        else { throw CredentialStoreError.failed("cannot write the test credential file") }
        guard rename(temporary.path, url.path) == 0 else {
          throw CredentialStoreError.failed("cannot write the test credential file")
        }
      } catch let error as CredentialStoreError {
        throw error
      } catch {
        throw CredentialStoreError.failed("cannot write the test credential file")
      }
    }
  }
#endif
