// For tests only, and compiled only into builds made with `-Xswiftc -DMAIL_APP_TEST_CREDENTIALS`
// (the integration tests and the speed measurement script, each into its own build path).
// Normal builds, debug (`swift build`, `swift test`) and release alike, do not contain it or
// the name of the environment variable that selects it.
#if MAIL_APP_TEST_CREDENTIALS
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

  private func writeBytes(_ descriptor: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int {
    #if canImport(Darwin)
      Darwin.write(descriptor, bytes, count)
    #elseif canImport(Glibc)
      Glibc.write(descriptor, bytes, count)
    #else
      Musl.write(descriptor, bytes, count)
    #endif
  }

  extension CredentialStores {
    /// The environment variable that selects the insecure test store.
    static let testStoreVariable = "MAIL_APP_INSECURE_TEST_CREDENTIALS_FILE"
  }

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
      try secret(at: account.description)
    }

    func setSecret(_ secret: AccountSecret, for account: AccountID) async throws {
      try setSecret(secret, at: account.description)
    }

    func deleteSecret(for account: AccountID) async throws {
      try deleteSecrets(at: [Self.outgoingKey(account), account.description])
    }

    func separateOutgoingSecret(for account: AccountID) async throws -> AccountSecret? {
      try secret(at: Self.outgoingKey(account))
    }

    func setSeparateOutgoingSecret(_ secret: AccountSecret, for account: AccountID)
      async throws
    {
      try setSecret(secret, at: Self.outgoingKey(account))
    }

    func deleteSeparateOutgoingSecret(for account: AccountID) async throws {
      try deleteSecrets(at: [Self.outgoingKey(account)])
    }

    /// Whether the file has the item, without decoding it (as the Keychain store tells).
    func hasSeparateOutgoingSecret(for account: AccountID) async throws -> Bool {
      try lock.withLock { _ in try read()[Self.outgoingKey(account)] != nil }
    }

    /// The file's key for the account's separate outgoing secret, beside its secret under its
    /// identifier (as the Keychain store keeps them).
    private static func outgoingKey(_ account: AccountID) -> String {
      account.description + "/outgoing"
    }

    private func secret(at key: String) throws -> AccountSecret? {
      try lock.withLock { _ in
        guard let encoded = try read()[key] else { return nil }
        guard let data = Data(base64Encoded: encoded),
          let secret = AccountSecret(keychainData: data)
        else { throw CredentialStoreError.unreadableItem("not a stored secret") }
        return secret
      }
    }

    private func setSecret(_ secret: AccountSecret, at key: String) throws {
      try lock.withLock { _ in
        var items = try read()
        items[key] = secret.keychainData().base64EncodedString()
        try write(items)
      }
    }

    private func deleteSecrets(at keys: [String]) throws {
      try lock.withLock { _ in
        var items = try read()
        let removed = keys.filter { items.removeValue(forKey: $0) != nil }
        guard !removed.isEmpty else { return }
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

    /// Writes a new file next to the old one and renames it over it. The new file is created
    /// owner-only (0600) by `open` itself, so its content is never readable by others, not even
    /// for a moment; an existing leftover is removed first, as its mode may be wider.
    private func write(_ items: [String: String]) throws {
      let failure = CredentialStoreError.failed("cannot write the test credential file")
      guard let data = try? JSONEncoder().encode(items) else { throw failure }
      let temporary = url.path + ".tmp"
      unlink(temporary)
      let descriptor = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
      guard descriptor >= 0 else { throw failure }
      let written = data.withUnsafeBytes { buffer -> Bool in
        var offset = 0
        while offset < buffer.count {
          let count = writeBytes(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
          if count < 0 {
            if errno == EINTR { continue }
            return false
          }
          offset += count
        }
        return true
      }
      guard close(descriptor) == 0, written, rename(temporary, url.path) == 0 else {
        unlink(temporary)
        throw failure
      }
    }
  }
#endif
