import MailModel
import Synchronization

/// Where account secrets live (0012): per account, the account's secret and, for servers that
/// need a different one to send (0026), a separate outgoing secret.
///
/// The account's secret signs in to read mail, and to send unless a separate outgoing secret is
/// stored; ``outgoingSecret(for:)`` is the secret to send with. Each account's secrets are its
/// own: nothing stored or removed for one account touches another's.
///
/// On Apple platforms the implementation is the Keychain (`KeychainCredentialStore` in the
/// `MailCredentialsKeychain` module); ``InMemoryCredentialStore`` serves tests and, for now,
/// Linux. Implementations never log secrets.
public protocol CredentialStore: Sendable {
  /// The account's secret, or `nil` when none is stored. A separate outgoing secret is never
  /// returned here.
  ///
  /// - Throws: ``CredentialStoreError``.
  func secret(for account: AccountID) async throws -> AccountSecret?

  /// Stores the account's secret, replacing any stored one. A separate outgoing secret stays.
  ///
  /// - Throws: ``CredentialStoreError``.
  func setSecret(_ secret: AccountSecret, for account: AccountID) async throws

  /// Removes all of the account's secrets: its secret and its separate outgoing secret.
  /// Removing secrets that are not stored is not an error.
  ///
  /// - Throws: ``CredentialStoreError``.
  func deleteSecret(for account: AccountID) async throws

  /// The account's separate outgoing secret, or `nil` when none is stored (the account then
  /// sends with its secret). Callers that want the secret to send with use
  /// ``outgoingSecret(for:)``.
  ///
  /// - Throws: ``CredentialStoreError``.
  func separateOutgoingSecret(for account: AccountID) async throws -> AccountSecret?

  /// Stores the account's separate outgoing secret, replacing any stored one. The account's
  /// secret stays.
  ///
  /// - Throws: ``CredentialStoreError``.
  func setSeparateOutgoingSecret(_ secret: AccountSecret, for account: AccountID) async throws

  /// Removes only the account's separate outgoing secret, so that it sends with its secret
  /// again. Removing one that is not stored is not an error.
  ///
  /// - Throws: ``CredentialStoreError``.
  func deleteSeparateOutgoingSecret(for account: AccountID) async throws

  /// Whether the account has a separate outgoing secret stored. A store that can tell without
  /// reading the secret does so (the Keychain, without asking for the item's data), so a
  /// stored one that cannot be read counts as stored; otherwise the default reads it
  /// (``separateOutgoingSecret(for:)``).
  ///
  /// - Throws: ``CredentialStoreError``.
  func hasSeparateOutgoingSecret(for account: AccountID) async throws -> Bool
}

extension CredentialStore {
  /// The secret to send with: the account's separate outgoing secret when one is stored,
  /// otherwise the account's secret; `nil` when neither is.
  ///
  /// A separate outgoing secret is returned even when the account's secret is missing. A
  /// failure reading the separate one is thrown, never answered with the account's secret.
  ///
  /// - Throws: ``CredentialStoreError``.
  public func outgoingSecret(for account: AccountID) async throws -> AccountSecret? {
    if let separate = try await separateOutgoingSecret(for: account) { return separate }
    return try await secret(for: account)
  }

  /// Whether the account has a separate outgoing secret, by reading it.
  ///
  /// - Throws: ``CredentialStoreError``, also when a stored one cannot be read.
  public func hasSeparateOutgoingSecret(for account: AccountID) async throws -> Bool {
    try await separateOutgoingSecret(for: account) != nil
  }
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
  private struct Secrets {
    var account: [AccountID: AccountSecret]
    var outgoing: [AccountID: AccountSecret]
  }

  private let secrets: Mutex<Secrets>

  /// Creates a store holding the accounts' `secrets` and their separate `outgoing` secrets.
  public init(
    _ secrets: [AccountID: AccountSecret] = [:], outgoing: [AccountID: AccountSecret] = [:]
  ) {
    self.secrets = Mutex(Secrets(account: secrets, outgoing: outgoing))
  }

  public func secret(for account: AccountID) async throws -> AccountSecret? {
    secrets.withLock { $0.account[account] }
  }

  public func setSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    secrets.withLock { $0.account[account] = secret }
  }

  public func deleteSecret(for account: AccountID) async throws {
    secrets.withLock {
      $0.account[account] = nil
      $0.outgoing[account] = nil
    }
  }

  public func separateOutgoingSecret(for account: AccountID) async throws -> AccountSecret? {
    secrets.withLock { $0.outgoing[account] }
  }

  public func setSeparateOutgoingSecret(_ secret: AccountSecret, for account: AccountID)
    async throws
  {
    secrets.withLock { $0.outgoing[account] = secret }
  }

  public func deleteSeparateOutgoingSecret(for account: AccountID) async throws {
    secrets.withLock { $0.outgoing[account] = nil }
  }

  public func hasSeparateOutgoingSecret(for account: AccountID) async throws -> Bool {
    secrets.withLock { $0.outgoing[account] != nil }
  }
}

extension InMemoryCredentialStore: CustomStringConvertible, CustomDebugStringConvertible,
  CustomReflectable
{
  /// The number of stored secrets only.
  public var description: String {
    let (count, outgoing) = secrets.withLock { ($0.account.count, $0.outgoing.count) }
    return "InMemoryCredentialStore(\(count) secrets, \(outgoing) outgoing)"
  }

  public var debugDescription: String { description }

  public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .class) }
}
