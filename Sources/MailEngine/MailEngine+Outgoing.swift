import MailCredentials
import MailModel
import MailProvider
import MailStore

// MARK: - The outgoing server

/// The password an account sends with after a change of its outgoing server (0026: the
/// account's secret serves both servers unless a separate outgoing secret is stored).
public enum OutgoingPassword: Sendable {
  /// As stored now: the separate outgoing secret when one is stored, otherwise the account's
  /// secret.
  case unchanged
  /// The account's secret, the one it reads mail with; a separate outgoing secret is removed.
  case sameAsIncoming
  /// A separate outgoing secret, stored beside the account's secret (replacing one stored
  /// before).
  case separate(AccountSecret)
}

extension MailEngine {
  /// Makes the provider that checks new outgoing settings: for `account` (holding the new
  /// settings), signing in with the secrets of `credentialStore`. The command-line client and
  /// the apps pass the factory of their providers, for IMAP accounts
  /// `{ IMAPProvider(account: $0, credentialStore: $1, options: options) }`.
  public typealias CheckingProviderFactory =
    @Sendable (_ account: Account, _ credentialStore: any CredentialStore) -> any MailProvider

  /// Sets an account's outgoing server, after checking it (0005): the provider signs in to
  /// `server` with the password the account would send with afterwards, and sends nothing.
  /// Nothing is saved unless the check passes. Then the settings and the password are saved, the
  /// size limit the server announced is recorded (none announced: none recorded), a hold that a
  /// rejected password put on the account's sending is released, and the account's sync uses
  /// the new settings from its next session on (a failure of the incoming server that waits for
  /// the user keeps waiting: its password did not change).
  ///
  /// The account's secret (the one it reads mail with) is never changed here.
  ///
  /// ## Order of the writes
  /// A failed check writes nothing: the settings and both secrets stay as they were. After a
  /// passed check:
  ///
  /// 1. When the password changes (``OutgoingPassword/separate(_:)``,
  ///    ``OutgoingPassword/sameAsIncoming``) and the stored outgoing server is set and differs
  ///    from `server`, the stored outgoing server is first unset (no host, the user name kept).
  /// 2. The separate outgoing secret is stored, or removed.
  /// 3. The new settings are stored.
  /// 4. The size limit is recorded, then the sending hold released (two writes).
  ///
  /// So at no point does the store hold a server together with a password that was not
  /// checked against it, unless it is the same server: an interruption (a crash, the device
  /// turned off) between the writes leaves, at worst, the account without an outgoing server
  /// ("not set", nothing can be sent until it is set again), with the old or the new outgoing
  /// password stored; never the new server with the old password, or the old server with the
  /// new one. When a step fails, the error is thrown, and what the store then holds is:
  ///
  /// - step 1: everything as it was.
  /// - step 2: the settings restored and the old password (if even the restore fails, the
  ///   outgoing server stays unset).
  /// - step 3: the new password, with the outgoing server unset (or as it was where step 1 was
  ///   not needed: the password did not change, or the server is the same).
  /// - step 4: the new settings and the new password, and a sending hold stays; the size limit
  ///   recorded for the old server stays when recording the new one failed, while the new
  ///   server's is recorded when only releasing the hold failed.
  ///
  /// The account's sync is then told the settings the store holds (when they changed), so it
  /// never sends with settings the store no longer has.
  ///
  /// Like the other operations on accounts, it takes effect as if it ran alone: ``start()``,
  /// ``stop()`` and the other account operations wait while the server is checked.
  ///
  /// - Parameters:
  ///   - server: The outgoing server's settings: host, port, security and user name.
  ///   - password: The password to send with.
  ///   - account: A stored account.
  ///   - makeProvider: Makes the provider that checks the server; see
  ///     ``CheckingProviderFactory``.
  /// - Returns: What the server offers.
  /// - Throws: ``MailProvider/OutgoingFailure`` when the check fails (its reason as the
  ///   provider reported it, a rejected password as
  ///   ``MailProvider/OutgoingFailure/Reason/authenticationRejected``); nothing was saved.
  ///   ``MailStore/MailStoreError/accountNotFound(_:)`` for an account that is not stored. A
  ///   failure of the local store or of the credential store while saving, as described above.
  @discardableResult
  public func setOutgoingServer(
    _ server: ServerSettings, password: OutgoingPassword = .unchanged, for account: AccountID,
    checkingWith makeProvider: CheckingProviderFactory
  ) async throws -> OutgoingServerInfo {
    try await lifecycle.run {
      guard let current = try await database.accounts().first(where: { $0.id == account }) else {
        throw MailStoreError.accountNotFound(account)
      }
      var updated = current
      updated.outgoing = server

      let probe = OutgoingCheckStore(base: credentials, account: account, password: password)
      // Throws the provider's OutgoingFailure; nothing is written before this.
      let info = try await makeProvider(updated, probe).checkOutgoingServer()

      let changesPassword: Bool
      switch password {
      case .unchanged: changesPassword = false
      case .sameAsIncoming, .separate: changesPassword = true
      }
      let unsetFirst =
        changesPassword && !current.outgoing.host.isEmpty && current.outgoing != server
      // The account as the store holds it after each write.
      var stored = current
      do {
        if unsetFirst {
          var unset = current
          unset.outgoing = ProviderPreset.notSet(username: current.outgoing.username)
          try await database.updateAccount(unset)
          stored = unset
        }
        do {
          switch password {
          case .unchanged: break
          case .sameAsIncoming: try await credentials.deleteSeparateOutgoingSecret(for: account)
          case .separate(let secret):
            try await credentials.setSeparateOutgoingSecret(secret, for: account)
          }
        } catch {
          if unsetFirst, (try? await database.updateAccount(current)) != nil { stored = current }
          throw error
        }
        try await database.updateAccount(updated)
        stored = updated
        try await database.setOutgoingSizeLimit(
          info.sizeLimit.flatMap { $0 > 0 ? Int64($0) : nil }, for: account)
        try await database.releaseSendingHold(of: account)
      } catch {
        // The sync goes on with what the store holds, never with settings it no longer has.
        if stored != current { await sync.update(stored, retrying: false) }
        throw error
      }
      await sync.update(updated, retrying: false)
      return info
    }
  }
}

/// The credential store a check of new outgoing settings signs in with: the engine's, except
/// that the separate outgoing secret is the one the change would leave. It stores nothing.
private struct OutgoingCheckStore: CredentialStore {
  let base: any CredentialStore
  let account: AccountID
  let password: OutgoingPassword

  func secret(for account: AccountID) async throws -> AccountSecret? {
    try await base.secret(for: account)
  }

  func separateOutgoingSecret(for account: AccountID) async throws -> AccountSecret? {
    guard account == self.account else {
      return try await base.separateOutgoingSecret(for: account)
    }
    switch password {
    case .unchanged: return try await base.separateOutgoingSecret(for: account)
    case .sameAsIncoming: return nil
    case .separate(let secret): return secret
    }
  }

  func setSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    throw CredentialStoreError.failed("a check of the outgoing server stores no secret")
  }

  func deleteSecret(for account: AccountID) async throws {
    throw CredentialStoreError.failed("a check of the outgoing server deletes no secret")
  }

  func setSeparateOutgoingSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    throw CredentialStoreError.failed("a check of the outgoing server stores no secret")
  }

  func deleteSeparateOutgoingSecret(for account: AccountID) async throws {
    throw CredentialStoreError.failed("a check of the outgoing server deletes no secret")
  }
}
