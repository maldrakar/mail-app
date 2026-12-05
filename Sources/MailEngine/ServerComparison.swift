import MailModel
import MailProvider
import MailStore

/// How the stored copy of one mailbox compares with the server at the moment of the check.
public struct MailboxComparison: Hashable, Sendable {
  /// One way in which the stored copy differs from the server.
  public enum Difference: String, Hashable, Sendable, CaseIterable {
    /// The server has the mailbox; the store does not.
    case missingLocally
    /// The store has the mailbox; the server does not (any more).
    case missingOnServer
    /// The numbers of messages differ.
    case countDiffers
    /// The stored UIDs belong to an older identity of the mailbox (its UIDVALIDITY changed):
    /// the next sync rebuilds it.
    case validityDiffers
    /// The sets of message UIDs differ (only checked by a deep comparison).
    case uidsDiffer
  }

  /// The mailbox's path.
  public var path: String
  /// The mailbox's role.
  public var role: MailboxRole
  /// The number of stored messages, or `nil` when the store does not have the mailbox.
  public var storedCount: Int?
  /// The number of messages on the server, or `nil` when the server does not have the mailbox.
  public var serverCount: Int?
  /// Deep comparison only: the number of messages on the server that are not stored.
  public var missingLocally: Int?
  /// Deep comparison only: the number of stored messages that are not on the server.
  public var extraLocally: Int?
  /// Every difference found; empty when the stored copy matches the server.
  public var differences: [Difference]

  /// Whether the stored copy matches the server.
  public var matches: Bool { differences.isEmpty }

  /// Creates a value.
  public init(
    path: String, role: MailboxRole, storedCount: Int?, serverCount: Int?,
    missingLocally: Int? = nil, extraLocally: Int? = nil, differences: [Difference]
  ) {
    self.path = path
    self.role = role
    self.storedCount = storedCount
    self.serverCount = serverCount
    self.missingLocally = missingLocally
    self.extraLocally = extraLocally
    self.differences = differences
  }
}

/// How the stored copy of one account compares with its server.
public struct AccountComparison: Hashable, Sendable {
  /// The account.
  public var account: AccountID
  /// Whether UID sets were compared as well as counts.
  public var deep: Bool
  /// Every mailbox that the server or the store has (only mailboxes that can hold messages),
  /// the inbox first, then by path.
  public var mailboxes: [MailboxComparison]

  /// Whether every mailbox matches.
  public var matches: Bool { mailboxes.allSatisfy(\.matches) }

  /// Creates a value.
  public init(account: AccountID, deep: Bool, mailboxes: [MailboxComparison]) {
    self.account = account
    self.deep = deep
    self.mailboxes = mailboxes
  }
}

// Checks against an account's server that do not go through sync: signing in before an account
// is saved, and comparing the store with the server (the acceptance check of stage 1). Both are
// read-only towards the server and use a session of their own, so they can run while another
// process syncs.
extension MailEngine {
  /// Connects and signs in once with `provider`, reads the mailbox list, and closes the session.
  ///
  /// Use it to check settings and a secret before saving an account: build the provider with a
  /// credential store that holds only the secret to check (an `InMemoryCredentialStore`), so
  /// nothing is saved when the check fails.
  ///
  /// - Returns: The mailboxes the server lists.
  /// - Throws: ``MailProvider/MailProviderError``, classified (a rejected password, the network,
  ///   an untrusted certificate, ...).
  public static func checkSignIn(_ provider: any MailProvider) async throws -> [ProviderMailbox] {
    let session = try await provider.openSession()
    do {
      let mailboxes = try await session.listMailboxes()
      await session.close()
      return mailboxes
    } catch {
      await session.close()
      throw error
    }
  }

  /// Compares the stored copy of an account with its server right now: for each mailbox that can
  /// hold messages, the message counts, the mailbox's identity (UIDVALIDITY) and, when `deep`,
  /// the sets of UIDs.
  ///
  /// The server can change while the check runs (new mail arriving between the listing and a
  /// mailbox's count), so a mismatch on a busy account may be a race; checking again after a
  /// sync tells.
  ///
  /// - Parameters:
  ///   - account: A stored account.
  ///   - provider: The account's provider (signing in with the stored secret).
  ///   - deep: Whether to compare the UID sets too (one UID listing per mailbox).
  /// - Throws: ``MailProvider/MailProviderError`` when the server cannot be reached or refuses.
  public nonisolated func compareWithServer(
    _ account: AccountID, provider: any MailProvider, deep: Bool
  ) async throws -> AccountComparison {
    let stored = try await database.mailboxes(of: account)
    let session = try await provider.openSession()
    do {
      let result = try await compare(account, stored, session, deep: deep)
      await session.close()
      return result
    } catch {
      await session.close()
      throw error
    }
  }

  private nonisolated func compare(
    _ account: AccountID, _ stored: [MailboxSummary], _ session: any MailProviderSession,
    deep: Bool
  ) async throws -> AccountComparison {
    var seen = Set<String>()
    let listed = try await session.listMailboxes().filter {
      $0.isSelectable && seen.insert($0.path).inserted
    }
    let storedByPath = Dictionary(
      stored.map { ($0.mailbox.path, $0) }, uniquingKeysWith: { first, _ in first })
    var results: [MailboxComparison] = []
    for mailbox in listed {
      let local = storedByPath[mailbox.path]
      let status: MailboxStatus
      do {
        status = try await session.status(of: mailbox.path)
      } catch let error as MailProviderError where error.kind == .mailboxNotFound {
        // Deleted between the listing and now.
        if let local { results.append(Self.missingOnServer(local)) }
        continue
      }
      guard let local else {
        results.append(
          MailboxComparison(
            path: mailbox.path, role: mailbox.role, storedCount: nil,
            serverCount: status.messageCount, differences: [.missingLocally]))
        continue
      }
      var comparison = MailboxComparison(
        path: mailbox.path, role: local.mailbox.role, storedCount: local.identifiedCount,
        serverCount: status.messageCount, differences: [])
      if local.identifiedCount != status.messageCount {
        comparison.differences.append(.countDiffers)
      }
      let state = try await database.syncState(of: local.id)
      if let validity = state.uidValidity, MailboxValidity(uidValidity: validity) != status.validity
      {
        comparison.differences.append(.validityDiffers)
      }
      if deep {
        let onServer: MessageUIDSet
        do {
          onServer = try await session.messageUIDs(in: mailbox.path, validity: status.validity)
        } catch let error as MailProviderError where error.kind == .mailboxReset {
          // The mailbox's identity changed since its status was read.
          if !comparison.differences.contains(.validityDiffers) {
            comparison.differences.append(.validityDiffers)
          }
          results.append(comparison)
          continue
        }
        let local = MessageUIDSet(try await database.storedUIDRanges(in: local.id))
        let missing = onServer.subtracting(local).count
        let extra = local.subtracting(onServer).count
        comparison.missingLocally = missing
        comparison.extraLocally = extra
        if missing > 0 || extra > 0 { comparison.differences.append(.uidsDiffer) }
      }
      results.append(comparison)
    }
    let listedPaths = Set(listed.map(\.path))
    for local in stored where !listedPaths.contains(local.mailbox.path) {
      results.append(Self.missingOnServer(local))
    }
    results.sort { ($0.path == "INBOX" ? 0 : 1, $0.path) < ($1.path == "INBOX" ? 0 : 1, $1.path) }
    return AccountComparison(account: account, deep: deep, mailboxes: results)
  }

  private static func missingOnServer(_ local: MailboxSummary) -> MailboxComparison {
    MailboxComparison(
      path: local.mailbox.path, role: local.mailbox.role, storedCount: local.identifiedCount,
      serverCount: nil, differences: [.missingOnServer])
  }
}
