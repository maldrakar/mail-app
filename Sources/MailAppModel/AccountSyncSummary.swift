import Foundation
import MailProvider
import MailSync

/// Where sync stands for one account, as the sidebar shows it: one line of text, and what the
/// user can do about it. Never holds a secret: the engine's issues never do.
public struct AccountSyncSummary: Hashable, Sendable {
  /// What the account's sync is doing.
  public enum State: Hashable, Sendable {
    /// This app does not sync (another process does, or sync could not start).
    case notSyncing
    /// Sync is started; the account's first pass has not begun.
    case waiting
    /// A pass runs: `completed` of `total` mailboxes are done (`total` is 0 until the mailbox
    /// list has been read).
    case syncing(completed: Int, total: Int)
    /// The last pass completed; the next one comes by itself.
    case upToDate
    /// The last pass failed in a way that may pass; it is tried again at `retryAt`.
    case retrying(at: Date)
    /// Sync stopped until the user acts (``needsPassword`` tells whether a new password helps).
    case needsAttention
  }

  /// What the account's sync is doing.
  public var state: State
  /// One line to show, such as "Up to date" or "The server rejected the password."
  public var text: String
  /// What went wrong, for a pass that failed or waits for the user.
  public var issue: String?
  /// When a pass over every mailbox last completed.
  public var lastSync: Date?
  /// Whether the account waits for a new password (it was rejected, or none is stored): the
  /// sidebar offers to enter one (``AppModel/makePasswordForm(for:)``).
  public var needsPassword: Bool
  /// The user's changes not sent to the server yet (0020), as one line: "2 changes waiting to
  /// be sent", or, after a failed attempt, "2 changes not sent yet; trying again soon"; `nil`
  /// when none wait.
  public var pendingChanges: String?
  /// Why the last attempt to send the user's changes failed, when it did.
  public var pendingIssue: String?

  /// Sync does not run in this app.
  static let notSyncing = AccountSyncSummary(
    state: .notSyncing, text: "Not syncing", issue: nil, lastSync: nil, needsPassword: false)

  init(state: State, text: String, issue: String?, lastSync: Date?, needsPassword: Bool) {
    self.state = state
    self.text = text
    self.issue = issue
    self.lastSync = lastSync
    self.needsPassword = needsPassword
  }

  /// The summary of the engine's status of an account.
  init(_ status: AccountSyncStatus) {
    lastSync = status.lastSuccessfulSync
    needsPassword = false
    issue = nil
    switch status.activity {
    case .stopped:
      (state, text) = (.waiting, "Waiting to sync")
    case .idle:
      (state, text) = (.upToDate, "Up to date")
    case .syncing(let completed, let total):
      state = .syncing(completed: completed, total: total)
      text = total == 0 ? "Checking for mail…" : "Syncing mailboxes: \(completed) of \(total)"
    case .waitingToRetry(let until, let found):
      (state, text) = (.retrying(at: until), "Could not sync; trying again soon")
      issue = Self.describe(found)
    case .needsAttention(let found):
      state = .needsAttention
      switch found.kind {
      case .authenticationRejected:
        text = "The server rejected the password."
        needsPassword = true
      case .credentialsMissing:
        text = "No password is stored for this account."
        needsPassword = true
      case .secureConnectionFailed:
        text = "No secure connection to the server."
      default:
        text = "Sync stopped."
      }
      issue = Self.describe(found)
    }
    let operations = status.operations
    if operations.pendingCount > 0 {
      let count = operations.pendingCount == 1 ? "1 change" : "\(operations.pendingCount) changes"
      if let failed = operations.issue {
        pendingChanges = "\(count) not sent yet; trying again soon"
        pendingIssue = Self.describe(failed)
      } else {
        pendingChanges = "\(count) waiting to be sent"
      }
    }
  }

  /// What an issue means, in a sentence.
  private static func describe(_ issue: SyncIssue) -> String {
    if issue.localFailure != nil { return "The local mail store failed: \(issue.detail)." }
    switch issue.kind {
    case .authenticationRejected, .credentialsMissing:
      return "Enter the account's password (or app password) again: \(issue.detail)."
    case .secureConnectionFailed:
      return "The server's certificate is not trusted or names another server: \(issue.detail)."
    case .unsupported:
      return "The server does not support what is needed: \(issue.detail)."
    case .transient where issue.reason == nil:
      return "The server could not be reached: \(issue.detail)."
    default:
      return "The server reported a problem: \(issue.detail)."
    }
  }
}
