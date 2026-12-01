import MailModel
import Synchronization

/// Where account secrets live (0012): one secret per account.
///
/// On Apple platforms the implementation is the Keychain (`KeychainCredentialStore` in the
/// `MailCredentialsKeychain` module); ``InMemoryCredentialStore`` serves tests and, for now,
/// Linux. Implementations never log secrets.
public protocol CredentialStore: Sendable {
  /// The account's secret, or `nil` when none is stored.
  ///
  /// - Throws: ``CredentialStoreError``.
  func secret(for account: AccountID) async throws -> AccountSecret?

  /// Stores the account's secret, replacing any stored one.
  ///
  /// - Throws: ``CredentialStoreError``.
  func setSecret(_ secret: AccountSecret, for account: AccountID) async throws

  /// Removes the account's secret. Removing a secret that is not stored is not an error.
  ///
  /// - Throws: ``CredentialStoreError``.
  func deleteSecret(for account: AccountID) async throws
}

/// A credential store failure. Its descriptions never contain a secret.
public enum CredentialStoreError: Error, Hashable, Sendable, CustomStringConvertible {
  /// The store cannot be used right now but may be later, for example a keychain that is
  /// locked until the device is unlocked.
  case temporarilyUnavailable(String)
  /// The stored item exists but cannot be read as a secret (written by an incompatible
  /// version, or damaged). Storing a new secret replaces it.
  case unreadableItem(String)
  /// Any other failure, for example a missing entitlement; retrying will not help.
  case failed(String)

  public var description: String {
    switch self {
    case .temporarilyUnavailable(let detail): "the credential store is unavailable: \(detail)"
    case .unreadableItem(let detail): "the stored credential cannot be read: \(detail)"
    case .failed(let detail): "the credential store failed: \(detail)"
    }
  }
}

/// A credential store that keeps secrets in memory only, for tests and for platforms without a
/// system credential store yet. Each instance is independent; nothing is shared globally.
public final class InMemoryCredentialStore: CredentialStore {
  private let secrets: Mutex<[AccountID: AccountSecret]>

  /// Creates a store holding `secrets`.
  public init(_ secrets: [AccountID: AccountSecret] = [:]) {
    self.secrets = Mutex(secrets)
  }

  public func secret(for account: AccountID) async throws -> AccountSecret? {
    secrets.withLock { $0[account] }
  }

  public func setSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    secrets.withLock { $0[account] = secret }
  }

  public func deleteSecret(for account: AccountID) async throws {
    _ = secrets.withLock { $0.removeValue(forKey: account) }
  }
}

extension InMemoryCredentialStore: CustomStringConvertible, CustomDebugStringConvertible,
  CustomReflectable
{
  /// The number of stored secrets only.
  public var description: String {
    "InMemoryCredentialStore(\(secrets.withLock { $0.count }) secrets)"
  }

  public var debugDescription: String { description }

  public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .class) }
}
