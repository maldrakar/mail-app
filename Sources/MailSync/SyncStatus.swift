import Foundation
import MailModel
import MailProvider
import Synchronization

/// A problem the engine reports: its kind, and a description for the user or the logs.
///
/// The description comes from the provider's error, which never contains a password or token
/// (see ``MailProvider/MailProviderError/detail``), or from the engine itself. It holds no mail
/// content.
public struct SyncIssue: Hashable, Sendable, CustomStringConvertible {
  /// What kind of failure it is.
  public var kind: MailProviderError.Kind
  /// A description without secrets.
  public var detail: String

  /// Creates an issue.
  public init(kind: MailProviderError.Kind, detail: String) {
    self.kind = kind
    self.detail = detail
  }

  public var description: String { "\(kind.rawValue): \(detail)" }
}

/// Where synchronisation stands for every account the engine knows.
public struct SyncStatus: Hashable, Sendable {
  /// The status of each account.
  public var accounts: [AccountID: AccountSyncStatus]

  /// Creates a status value.
  public init(accounts: [AccountID: AccountSyncStatus] = [:]) {
    self.accounts = accounts
  }
}

/// Where synchronisation stands for one account.
public struct AccountSyncStatus: Hashable, Sendable {
  /// What the account's sync is doing.
  public enum Activity: Hashable, Sendable {
    /// Not running: the engine has not been started, or was stopped.
    case stopped
    /// Waiting for the next periodic sync (see ``AccountSyncStatus/nextSync``) or for "sync
    /// now".
    case idle
    /// Synchronising: `completed` of `total` mailboxes are done in this pass (`total` is 0
    /// until the mailbox list has been read).
    case syncing(completed: Int, total: Int)
    /// A failure that may pass (no network, server unavailable): the next attempt starts at
    /// `until`, or earlier on "sync now".
    ///
    /// A mailbox that fails in every pass (``MailboxSyncStatus/Activity/failed(_:)``) keeps
    /// the account here: the other mailboxes are synchronised in each pass, but passes then
    /// come at the longest retry delay (``SyncPolicy/retryMaximumDelay``) rather than the
    /// periodic interval, and ``AccountSyncStatus/lastSuccessfulSync`` does not advance (each
    /// mailbox's own ``MailboxSyncStatus/lastSuccessfulSync`` does).
    case waitingToRetry(until: Date, issue: SyncIssue)
    /// A failure the user must resolve (wrong password, missing credentials, untrusted
    /// certificate, unsupported or refused by the server). What retries it depends on the
    /// kind:
    /// - a rejected sign-in or an untrusted certificate: only an update of the account or a
    ///   sync naming it, not a start of the engine, a sync of every account or the passing of
    ///   time (providers lock accounts after repeated failed sign-ins);
    /// - missing credentials: also every start, sync and periodic interval
    ///   (``AccountSyncStatus/nextSync``), because the secret may arrive from another device
    ///   without the user acting, and a provider finds it missing without connecting;
    /// - anything else: an update, a sync (of this account or of every account), or a start.
    case needsAttention(SyncIssue)
  }

  /// What the account's sync is doing.
  public var activity: Activity
  /// When a pass over all of the account's mailboxes last completed.
  public var lastSuccessfulSync: Date?
  /// When the next periodic sync starts, while ``activity`` is ``Activity/idle``, or when
  /// missing credentials are checked again, while it needs attention for them.
  public var nextSync: Date?
  /// The number of passes that ended (completed or failed) since the engine started.
  public var finishedPasses: Int
  /// The account's mailboxes, in the order they are synchronised.
  public var mailboxes: [MailboxSyncStatus]

  /// Creates a status value.
  public init(
    activity: Activity = .stopped, lastSuccessfulSync: Date? = nil, nextSync: Date? = nil,
    finishedPasses: Int = 0, mailboxes: [MailboxSyncStatus] = []
  ) {
    self.activity = activity
    self.lastSuccessfulSync = lastSuccessfulSync
    self.nextSync = nextSync
    self.finishedPasses = finishedPasses
    self.mailboxes = mailboxes
  }

  /// The status of the mailbox at `path`, if it is listed.
  public func mailbox(_ path: String) -> MailboxSyncStatus? {
    mailboxes.first { $0.path == path }
  }
}

/// Where synchronisation stands for one mailbox.
public struct MailboxSyncStatus: Hashable, Sendable {
  /// What the mailbox's sync is doing.
  public enum Activity: Hashable, Sendable {
    /// Not being synchronised right now.
    case idle
    /// Being synchronised: `stored` messages are in the store, of `total` on the server.
    case syncing(stored: Int, total: Int)
    /// The last attempt failed; it is tried again in the next pass.
    case failed(SyncIssue)
    /// Stopped until the account is updated or synced explicitly (the server refused or does
    /// not support what the mailbox needs).
    case needsAttention(SyncIssue)
  }

  /// The mailbox's path.
  public var path: String
  /// The mailbox's role.
  public var role: MailboxRole
  /// What the mailbox's sync is doing.
  public var activity: Activity
  /// When the mailbox was last brought up to date with the server.
  public var lastSuccessfulSync: Date?

  /// Creates a status value.
  public init(
    path: String, role: MailboxRole, activity: Activity = .idle, lastSuccessfulSync: Date? = nil
  ) {
    self.path = path
    self.role = role
    self.activity = activity
    self.lastSuccessfulSync = lastSuccessfulSync
  }
}

/// Holds the current ``SyncStatus`` and hands every change to its subscribers.
final class SyncStatusHub: Sendable {
  private struct State {
    var status = SyncStatus()
    var subscribers: [UInt64: AsyncStream<SyncStatus>.Continuation] = [:]
    var nextID: UInt64 = 0
  }

  private let state = Mutex(State())

  var current: SyncStatus { state.withLock { $0.status } }

  /// Changes one account's status (creating it when absent) and publishes the result.
  func update(_ account: AccountID, _ change: (inout AccountSyncStatus) -> Void) {
    state.withLock { state in
      var status = state.status.accounts[account] ?? AccountSyncStatus()
      change(&status)
      guard state.status.accounts[account] != status else { return }
      state.status.accounts[account] = status
      // Yielded under the lock so that every subscriber sees the changes in order.
      for subscriber in state.subscribers.values { subscriber.yield(state.status) }
    }
  }

  /// Changes one mailbox's status, when the account lists it.
  func updateMailbox(
    _ account: AccountID, _ path: String, _ change: (inout MailboxSyncStatus) -> Void
  ) {
    update(account) { status in
      guard let index = status.mailboxes.firstIndex(where: { $0.path == path }) else { return }
      change(&status.mailboxes[index])
    }
  }

  /// Forgets an account.
  func remove(_ account: AccountID) {
    state.withLock { state in
      guard state.status.accounts.removeValue(forKey: account) != nil else { return }
      for subscriber in state.subscribers.values { subscriber.yield(state.status) }
    }
  }

  /// A stream that starts with the current status and then delivers every change.
  func subscribe(bufferingPolicy: AsyncStream<SyncStatus>.Continuation.BufferingPolicy)
    -> AsyncStream<SyncStatus>
  {
    let (stream, continuation) = AsyncStream<SyncStatus>.makeStream(
      bufferingPolicy: bufferingPolicy)
    let id = state.withLock { state in
      state.nextID += 1
      state.subscribers[state.nextID] = continuation
      continuation.yield(state.status)
      return state.nextID
    }
    continuation.onTermination = { [weak self] _ in
      self?.state.withLock { _ = $0.subscribers.removeValue(forKey: id) }
    }
    return stream
  }

  /// Ends every subscriber's stream.
  func finishAll() {
    let subscribers = state.withLock { state in
      defer { state.subscribers = [:] }
      return Array(state.subscribers.values)
    }
    for subscriber in subscribers { subscriber.finish() }
  }
}
