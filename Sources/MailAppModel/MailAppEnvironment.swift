import Foundation
import MailCredentials
import MailEngine
import MailModel
import MailProvider
import MailStore

/// What the app's models run on: where the store is, where secrets go, and how servers are
/// reached. The app passes the live one (the Keychain, its container, IMAP); tests pass an
/// in-memory store, an in-memory credential store and fake providers.
public struct MailAppEnvironment: Sendable {
  /// Where the local store lives.
  public enum StoreLocation: Sendable, Equatable {
    /// A data directory: the database file and the message bodies inside it. A missing
    /// directory is created owner-only (0700), a new database file owner-only (0600).
    case directory(URL)
    /// A store in memory only, empty on every open (tests and previews).
    case inMemory
    /// No store may be opened here, for the reason given (for example, an app that should run
    /// sandboxed does not): opening fails with that reason.
    case unavailable(reason: String)
  }

  /// Why the store cannot be opened (``StoreLocation/unavailable(reason:)``).
  public struct StoreUnavailable: Error, CustomStringConvertible {
    public var description: String
  }

  /// Makes the provider for an account, signing in with the secret in the given credential
  /// store. Adding an account checks its secret through a store that holds that secret only.
  public typealias ProviderMaker = @Sendable (Account, any CredentialStore) -> any MailProvider

  /// The name of the database file inside a data directory (the command-line client's too).
  public static let databaseFileName = "mail.sqlite"

  /// Where the local store lives.
  public var store: StoreLocation
  /// Where account secrets are kept (0012).
  public var credentialStore: any CredentialStore
  /// How accounts' servers are reached.
  public var makeProvider: ProviderMaker

  /// How long opening the store waits for another process's write (SQLite's busy timeout).
  /// Tests lengthen it.
  var busyTimeout: TimeInterval = MailDatabase.busyTimeout
  /// Called on the opening thread just before the database file is opened. For tests.
  var willOpen: @Sendable () -> Void = {}

  /// Creates an environment.
  ///
  /// - Parameters:
  ///   - store: Where the local store lives.
  ///   - credentialStore: Where account secrets are kept.
  ///   - makeProvider: How servers are reached; by default over IMAP.
  public init(
    store: StoreLocation, credentialStore: any CredentialStore,
    makeProvider: @escaping ProviderMaker = MailAppEnvironment.imap
  ) {
    self.store = store
    self.credentialStore = credentialStore
    self.makeProvider = makeProvider
  }

  /// Reaches every account over IMAP.
  public static let imap: ProviderMaker = { account, credentials in
    MailEngine.imapProviderFactory(credentialStore: credentials)(account)
  }

  /// The data directory of a store in `directory`, or `nil` for a store in memory.
  public var dataDirectory: URL? {
    switch store {
    case .directory(let url): url
    case .inMemory, .unavailable: nil
    }
  }

  /// Opens the store without blocking the caller: the directory is prepared and the database
  /// opened away from the caller's actor (``MailStore/MailDatabase/openInBackground(at:)``),
  /// so the main actor stays free while another process's write makes the open wait.
  @concurrent func openDatabase() async throws -> MailDatabase {
    switch store {
    case .inMemory:
      return try MailDatabase.inMemory()
    case .unavailable(let reason):
      throw StoreUnavailable(description: reason)
    case .directory(let directory):
      let file = try Self.prepare(directory)
      return try await MailDatabase.openInBackground(
        at: file, busyTimeout: busyTimeout, willOpen: willOpen)
    }
  }

  /// Creates the data directory (0700) and the database file (0600) when missing, and makes an
  /// existing database file owner-only; an existing directory is left as it is. Returns the
  /// database file.
  private static func prepare(_ directory: URL) throws -> URL {
    let manager = FileManager.default
    if !manager.fileExists(atPath: directory.path) {
      try manager.createDirectory(
        at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      // The requested mode is reduced by the umask; set it exactly.
      try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }
    let file = directory.appendingPathComponent(databaseFileName, isDirectory: false)
    if !manager.fileExists(atPath: file.path) {
      guard
        manager.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
      else {
        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: file.path])
      }
    }
    try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    return file
  }
}
