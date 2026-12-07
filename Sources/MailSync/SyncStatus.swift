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
  /// Set when the failure happened on this device, in the local store, and not at the server
  /// or on the network. ``kind`` is then ``MailProvider/MailProviderError/Kind/transient``
  /// (retried later), and ``detail`` says what failed.
  public var localFailure: LocalFailure?
  /// What happened at the server, when the engine knows more than ``kind`` says; `nil` for a
  /// failure of the connection (or one the engine cannot tell more of). Lets a consumer say
  /// what happened instead of wording every ``MailProvider/MailProviderError/Kind/transient``
  /// issue as a network problem.
  public var reason: Reason?

  /// What happened at the server (see ``SyncIssue/reason``). In every case the server was
  /// reached.
  public enum Reason: Hashable, Sendable {
    /// The server answered with an error (in IMAP: NO, BAD, or BYE ending the session); the
    /// connection works. ``SyncIssue/detail`` carries the server's text
    /// (``MailProvider/MailProviderError/reportedByServer``).
    case reportedByServer
    /// Headers of messages in the mailbox at `path` could not be taken in full or read at all,
    /// so many that this pass's recovery budget for the mailbox
    /// (``SyncPolicy/headerRecoveryLimit``) ran out: `count` such responses, each of which
    /// ended the session. Progress, slowly: what arrived is stored, and the next pass goes on
    /// from there. ``SyncIssue/kind`` is ``MailProvider/MailProviderError/Kind/transient``.
    case unreadableHeaders(path: String, count: Int)
    /// The server's mailbox list has no inbox: it listed `listed` mailboxes (0: none). Nothing
    /// was changed locally, and the account tries again later (a server in maintenance can
    /// list nothing for a while). ``SyncIssue/kind`` is
    /// ``MailProvider/MailProviderError/Kind/transient``.
    case listingWithoutInbox(listed: Int)
  }

  /// A failure of the local store.
  public enum LocalFailure: String, Hashable, Sendable {
    /// Another process kept the database locked for longer than
    /// ``MailStore/MailDatabase/busyTimeout``.
    case busy
    /// The device (or the user's quota) is full.
    case outOfSpace
    /// Another failure of the database or of the body files.
    case failed
  }

  /// Creates an issue.
  public init(
    kind: MailProviderError.Kind, detail: String, localFailure: LocalFailure? = nil,
    reason: Reason? = nil
  ) {
    self.kind = kind
    self.detail = detail
    self.localFailure = localFailure
    self.reason = reason
  }

  /// The issue for a provider's `error`: ``Reason/reportedByServer`` when the server reported
  /// it, unless the engine gives a `reason` of its own.
  package init(_ error: MailProviderError, reason: Reason? = nil) {
    self.init(
      kind: error.kind, detail: error.detail,
      reason: reason ?? (error.reportedByServer ? .reportedByServer : nil))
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
    /// mailbox's own ``MailboxSyncStatus/lastSuccessfulSync`` does). Passes that work through
    /// many unreadable headers, storing some each time, come at the shortest retry delay
    /// (``SyncPolicy/retryBaseDelay``), a bounded number of times a day.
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
  /// Where the background download of message bodies stands.
  public var bodies: BodyDownloadStatus
  /// Where sending the user's changes stands (0020).
  public var operations: PendingOperationsStatus
  /// Where sending the account's mail stands (0026).
  public var outbox: OutboxStatus

  /// Creates a status value.
  public init(
    activity: Activity = .stopped, lastSuccessfulSync: Date? = nil, nextSync: Date? = nil,
    finishedPasses: Int = 0, mailboxes: [MailboxSyncStatus] = [],
    bodies: BodyDownloadStatus = BodyDownloadStatus(),
    operations: PendingOperationsStatus = PendingOperationsStatus(),
    outbox: OutboxStatus = OutboxStatus()
  ) {
    self.activity = activity
    self.lastSuccessfulSync = lastSuccessfulSync
    self.nextSync = nextSync
    self.finishedPasses = finishedPasses
    self.mailboxes = mailboxes
    self.bodies = bodies
    self.operations = operations
    self.outbox = outbox
  }

  /// The status of the mailbox at `path`, if it is listed.
  public func mailbox(_ path: String) -> MailboxSyncStatus? {
    mailboxes.first { $0.path == path }
  }
}

/// Where the background download of one account's message bodies stands (0015).
///
/// The counts are taken from the store when the download starts and as it goes; they cover the
/// account's retention period (every message when it keeps everything). The background
/// download runs after each header sync, between passes: the account's
/// ``AccountSyncStatus/activity``, ``AccountSyncStatus/finishedPasses`` and
/// ``AccountSyncStatus/lastSuccessfulSync`` are about headers only.
public struct BodyDownloadStatus: Hashable, Sendable {
  /// Whether bodies are being downloaded in the background right now.
  public var isDownloading: Bool
  /// Bodies still to download in the background.
  public var queuedCount: Int
  /// The sizes of the queued bodies added up, as their headers declare them.
  public var queuedBytes: Int64
  /// Bodies stored on the device, in the retention period or not (opened ones are kept for a
  /// while).
  public var downloadedCount: Int
  /// The sizes of the stored bodies added up.
  public var downloadedBytes: Int64
  /// Bodies in the retention period left for on demand because they are larger than
  /// ``SyncPolicy/backgroundBodySizeLimit`` ("not downloaded: large").
  public var skippedLargeCount: Int
  /// Bodies in the retention period that the background download stopped trying: for good
  /// (the server refused them), or for now (set aside for ``SyncPolicy/bodyCoolDown`` after
  /// repeated failures). They are still fetched on demand.
  public var failedCount: Int
  /// How many times the background download went through its whole queue since the engine
  /// started (it then waits for the next pass).
  public var completedRuns: Int
  /// Why bodies cannot be stored right now (the device is full, the bodies directory cannot be
  /// used), or `nil`.
  public var storageIssue: BodyFetchError?

  /// Creates a status value.
  public init(
    isDownloading: Bool = false, queuedCount: Int = 0, queuedBytes: Int64 = 0,
    downloadedCount: Int = 0, downloadedBytes: Int64 = 0, skippedLargeCount: Int = 0,
    failedCount: Int = 0, completedRuns: Int = 0, storageIssue: BodyFetchError? = nil
  ) {
    self.isDownloading = isDownloading
    self.queuedCount = queuedCount
    self.queuedBytes = queuedBytes
    self.downloadedCount = downloadedCount
    self.downloadedBytes = downloadedBytes
    self.skippedLargeCount = skippedLargeCount
    self.failedCount = failedCount
    self.completedRuns = completedRuns
    self.storageIssue = storageIssue
  }
}

/// Where sending one account's queue of the user's changes stands (0020), as the syncing
/// process last saw it. Actions undone because they could not be sent are reported by the store
/// (``MailStore/MailDatabase/undoneActions(of:)``), not here.
///
/// Why the queue waits (``issue``, ``nextAttempt``) is known only to the process that sends it:
/// the store does not keep it. Another process (one that records actions while this one syncs)
/// sees the operations in the queue and the actions undone, not the failure that holds them.
public struct PendingOperationsStatus: Hashable, Sendable {
  /// Operations in the queue: recorded and not yet confirmed by the server. Counted when the
  /// syncing process last went through the queue.
  public var pendingCount: Int
  /// Why the last attempt to send stopped, when it was a failure that may pass (no network, a
  /// server that does not answer); `nil` once an attempt went through. The queue is kept and
  /// sent again at ``nextAttempt``, or with the next pass. A failure that needs the user (a
  /// rejected password) is the account's own ``AccountSyncStatus/Activity/needsAttention(_:)``.
  public var issue: SyncIssue?
  /// When the queue is sent again after ``issue``, unless a pass comes first.
  public var nextAttempt: Date?

  /// Creates a status value.
  public init(pendingCount: Int = 0, issue: SyncIssue? = nil, nextAttempt: Date? = nil) {
    self.pendingCount = pendingCount
    self.issue = issue
    self.nextAttempt = nextAttempt
  }
}

/// Where sending one account's mail stands (0026), as the syncing process last read it from the
/// store: when it went through the outbox, and after each message it tried. Another process's
/// changes (a message queued, sent again or discarded) show from its next look.
///
/// Every way a message leaves an attempt is one of these lists: still to send (``queued``),
/// waiting to be tried again (``waiting``, with the last error), waiting for the user
/// (``mayHaveBeenSent``, or every message while ``hold`` is set), returned as a draft
/// (``returned``), or sent, with its Sent copy waiting for a Sent mailbox
/// (``copiesWaitingForSentMailbox``) or kept on this device only (``keptSentCopies``). A message
/// that was sent and whose copy is filed is in none of them.
public struct OutboxStatus: Hashable, Sendable {
  /// The account's outbox, oldest first: the order it is sent in.
  public var entries: [OutboxEntry]
  /// Messages returned to the user as drafts, with why (``MailModel/ReturnedMessage``), oldest
  /// first. A returned message stays here until it is sent again or deleted.
  public var returned: [ReturnedDraft]
  /// Sent copies the server does not hold and will not get by itself, kept on this device only
  /// (a copy refused for good, or one whose Sent mailbox went away).
  public var keptSentCopies: [KeptSentCopy]
  /// The hold on the account's sending (a rejected password, missing credentials, a server
  /// that does not offer what the account's settings need): nothing is sent until the user
  /// acts, by updating the account (new credentials or settings) or syncing it by name.
  public var hold: SendingHold?

  /// Messages to send, oldest first: not tried yet, or being sent right now.
  public var queued: [OutboxEntry] {
    entries.filter { [.queued, .sending, .awaitingAnswer].contains($0.state) }
  }

  /// Messages proven unsent by their last attempt, tried again from
  /// ``MailModel/OutboxEntry/retryAfter`` on (while no ``hold`` is set), with the last error
  /// (``MailModel/OutboxEntry/lastError``).
  public var waiting: [OutboxEntry] { entries.filter { $0.state == .waiting } }

  /// Messages whose end of data may have reached the server without an answer: never sent
  /// again by themselves; the user chooses to send again or to mark them as sent.
  public var mayHaveBeenSent: [OutboxEntry] { entries.filter { $0.state == .mayHaveBeenSent } }

  /// Messages sent whose Sent copy waits for the account to have a Sent mailbox (none marked by
  /// the server, none chosen). They are no unsent mail.
  public var copiesWaitingForSentMailbox: [OutboxEntry] {
    entries.filter { $0.state == .sentCopyWaiting }
  }

  /// Creates a status value.
  public init(
    entries: [OutboxEntry] = [], returned: [ReturnedDraft] = [],
    keptSentCopies: [KeptSentCopy] = [], hold: SendingHold? = nil
  ) {
    self.entries = entries
    self.returned = returned
    self.keptSentCopies = keptSentCopies
    self.hold = hold
  }
}

/// A message the outbox returned to the user as a draft (0026), for the status.
public struct ReturnedDraft: Hashable, Sendable {
  /// The draft.
  public var draftID: DraftID
  /// Its subject.
  public var subject: String?
  /// Its `To` addresses.
  public var to: [EmailAddress]
  /// Why it was returned: the last failure.
  public var reason: SendFailure
  /// When.
  public var returnedAt: Date

  /// Creates a value.
  public init(
    draftID: DraftID, subject: String?, to: [EmailAddress], reason: SendFailure,
    returnedAt: Date
  ) {
    self.draftID = draftID
    self.subject = subject
    self.to = to
    self.reason = reason
    self.returnedAt = returnedAt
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
///
/// Changes are yielded under the lock, so that every subscriber sees them in order. Yielding
/// resumes a waiting subscriber's task, which needs that task's own lock; cancelling the task
/// holds that lock while it ends the subscriber's stream. So nothing that runs when a stream
/// ends may take this lock: a subscriber whose stream ended is dropped when a yield to it
/// finds it ended, not by a termination handler (one that took the lock deadlocked a
/// cancelling thread, the app's main thread say, with a thread publishing a change).
final class SyncStatusHub: Sendable {
  private struct State {
    var status = SyncStatus()
    var subscribers: [UInt64: AsyncStream<SyncStatus>.Continuation] = [:]
    var nextID: UInt64 = 0

    /// Hands the current status to every subscriber, and drops those whose stream ended.
    mutating func publish() {
      for (id, subscriber) in subscribers {
        if case .terminated = subscriber.yield(status) { subscribers[id] = nil }
      }
    }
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
      state.publish()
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
      state.publish()
    }
  }

  /// A stream that starts with the current status and then delivers every change.
  func subscribe(bufferingPolicy: AsyncStream<SyncStatus>.Continuation.BufferingPolicy)
    -> AsyncStream<SyncStatus>
  {
    let (stream, continuation) = AsyncStream<SyncStatus>.makeStream(
      bufferingPolicy: bufferingPolicy)
    // No termination handler: see the type's documentation.
    state.withLock { state in
      state.nextID += 1
      state.subscribers[state.nextID] = continuation
      continuation.yield(state.status)
    }
    return stream
  }

  /// The number of subscribers held. For tests.
  var subscriberCount: Int { state.withLock { $0.subscribers.count } }

  /// Ends every subscriber's stream.
  func finishAll() {
    let subscribers = state.withLock { state in
      defer { state.subscribers = [:] }
      return Array(state.subscribers.values)
    }
    for subscriber in subscribers { subscriber.finish() }
  }
}
