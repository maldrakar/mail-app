import MailEngine

/// The command-line client's name and version.
///
/// The name is the owner's open decision (ROADMAP, 0014). It is used everywhere from here: the
/// command name in help and messages, the default data directory, and the Keychain service of
/// stored secrets. The executable's file name is the product name in `Package.swift`; change
/// both together. Changing it later orphans the data directory and Keychain items of earlier
/// builds.
public enum AppIdentity {
  /// The application's name.
  public static let name = "mail-app"

  /// The client's version, in semantic versioning form.
  public static let version = "0.1.0"

  /// What `--version` prints.
  static var versionLine: String { "\(name) \(version) (engine \(MailEngine.version))" }

  /// The Keychain service that holds one item per account (the item's account attribute is the
  /// account's identifier).
  static var keychainService: String { "\(name).accounts" }

  /// The database file's name inside the data directory.
  static let databaseFileName = "mail.sqlite"
}
