import Foundation
import MailModel

/// Errors raised by ``MailDatabase`` itself. Database failures are rethrown as they come.
public enum MailStoreError: Error, Hashable, Sendable {
  /// No account with this identifier is stored.
  case accountNotFound(AccountID)
  /// No mailbox with this identifier is stored.
  case mailboxNotFound(MailboxID)
  /// A stored value could not be read back; the database holds something this version does
  /// not understand.
  case corruptValue(column: String, value: String)
  /// No message with this identifier is shown: it was never stored, was deleted, or the user
  /// removed it for good.
  case messageNotFound(MessageID)
  /// Headers were written to a mailbox without the validity their UIDs belong to: a UID is
  /// stored only with the validity it was reported for.
  case validityMissing(MailboxID)
  /// The action or operation cannot be applied as asked (the text says why): for example a
  /// flag no action sets, or a move to another account's mailbox.
  case invalidAction(String)
  /// The UID is stored for another message of the mailbox that has pending operations of its
  /// own, so it cannot be given to a moved message.
  case uidInUse(MailboxID, uid: UInt32)
}

/// A message's UID with the mailbox validity it was reported for. The store keeps a UID only
/// together with its validity.
public struct StoredUID: Hashable, Sendable {
  /// The UID, unique within its mailbox for that validity. Never 0.
  public var uid: UInt32
  /// The mailbox's validity (IMAP's UIDVALIDITY) the UID belongs to.
  public var uidValidity: UInt32

  /// Creates a value.
  public init(uid: UInt32, uidValidity: UInt32) {
    self.uid = uid
    self.uidValidity = uidValidity
  }
}

/// What the user does to a message (0020). Recorded with ``MailDatabase/record(_:on:)``.
public enum MessageAction: Hashable, Sendable {
  /// Sets (`true`) or clears (`false`) flags: any of seen, answered, flagged and draft (not
  /// deleted: deleting is ``remove`` or a move to the Trash). Each flag is its own operation.
  case setFlag(MessageFlags, Bool)
  /// Moves the message to another mailbox of its account.
  case move(to: MailboxID)
  /// Removes the message for good from its mailbox.
  case remove
}

/// Where a message is when an action is chosen for it
/// (``MailDatabase/record(on:planning:)``).
public struct MessagePlace: Hashable, Sendable {
  /// The message.
  public var message: MessageID
  /// Its account.
  public var accountID: AccountID
  /// The mailbox it is in.
  public var mailboxID: MailboxID
  /// Its account's Trash (0020): the mailbox the server marks as Trash (the first by path when
  /// it marks several); only when it marks none, the one the user chose
  /// (``MailDatabase/setChosenTrash(_:for:)``); `nil` without either.
  public var trash: MailboxID?

  /// Creates a value.
  public init(message: MessageID, accountID: AccountID, mailboxID: MailboxID, trash: MailboxID?) {
    self.message = message
    self.accountID = accountID
    self.mailboxID = mailboxID
    self.trash = trash
  }
}

/// The identifier of a pending operation: its place in its account's queue (operations of an
/// account are sent in ascending order). Never reused.
public struct PendingOperationID: RawRepresentable, Hashable, Comparable, Sendable {
  public let rawValue: Int64

  public init(rawValue: Int64) {
    self.rawValue = rawValue
  }

  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// A user action applied to the local store and waiting to be sent to the server (0020).
public struct PendingOperation: Hashable, Sendable {
  /// What the operation does.
  public enum Kind: Hashable, Sendable {
    /// Sets one flag to `value`; `previousValue` is the flag's value in the local state just
    /// before the first of the actions merged into this operation.
    case setFlag(MessageFlags, value: Bool, previousValue: Bool)
    /// Moves the message to the mailbox.
    case move(to: MailboxID)
    /// Removes the message for good.
    case remove
    /// Appends the message, a Sent copy stored by this device (0026), to ``mailboxID`` from
    /// its local file: ``uid`` is always `nil`; the server names the copy's UID, given to
    /// ``MailDatabase/completeOperation(_:revision:newUID:)``. Never reported as undone.
    case append
  }

  /// The operation's identifier and place in the queue.
  public var id: PendingOperationID
  /// The account whose queue holds it.
  public var accountID: AccountID
  /// The message it applies to, by the store's own identifier.
  public var messageID: MessageID
  /// What it does.
  public var kind: Kind
  /// The mailbox the message was in, in the local state, when the action was taken: where
  /// the operation acts on the server.
  public var mailboxID: MailboxID
  /// The message's UID in ``mailboxID``, or `nil` while it is not known (an earlier move put
  /// the message there and its new UID is not proven yet): the operation then waits behind
  /// that move, which fills it in when it completes.
  public var uid: StoredUID?
  /// Grows each time a later action is merged into the operation (a flag action on the same
  /// flag of the same message). Pass it to ``MailDatabase/completeOperation(_:revision:newUID:)``.
  public var revision: Int
  /// What the sending side recorded about the steps it took, or `nil`. The store keeps it and
  /// gives it back; it never reads it.
  public var progress: String?
}

/// Why a pending operation was dropped, and so what its undoing does to the message.
public enum UndoReason: String, Hashable, Sendable, CaseIterable {
  /// The server refused the change. The local change is undone.
  case refused
  /// Another failure that trying again will not fix. The local change is undone.
  case failed
  /// The message no longer exists on the server. Its row is deleted.
  case messageGone
  /// The mailbox the operation acts in no longer exists. The message's row is deleted.
  case mailboxGone
  /// The mailbox the operation acts in was reset (a new validity): the UID it recorded names
  /// nothing any more. The message's row is deleted; the mailbox's full fetch brings it back if
  /// it still exists.
  case mailboxReset
  /// The mailbox a move was going to no longer exists. The message goes back where it was.
  case targetMailboxGone

  /// Whether dropping for this reason deletes the message's row.
  public var deletesMessage: Bool {
    switch self {
    case .messageGone, .mailboxGone, .mailboxReset: true
    case .refused, .failed, .targetMailboxGone: false
    }
  }
}

/// The identifier of an undone action in the report.
public struct UndoneActionID: RawRepresentable, Hashable, Comparable, Sendable {
  public let rawValue: Int64

  public init(rawValue: Int64) {
    self.rawValue = rawValue
  }

  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// A user action that was undone, for the report to the user (0020). Kept until removed with
/// ``MailDatabase/removeUndoneActions(_:)``; it outlives the message's row.
public struct UndoneAction: Identifiable, Hashable, Sendable {
  /// What the user had done.
  public enum Action: Hashable, Sendable {
    /// Set or cleared one flag.
    case setFlag(MessageFlags, Bool)
    /// Moved the message to the mailbox at this path.
    case move(toPath: String)
    /// Removed the message for good.
    case remove
  }

  /// The entry's identifier; entries are recorded in ascending order.
  public var id: UndoneActionID
  /// The account the message belongs to.
  public var accountID: AccountID
  /// The operation that recorded the action.
  public var operationID: PendingOperationID
  /// The operation whose drop undid this one: itself, or an earlier operation on the same
  /// message. Actions undone together share it.
  public var droppedOperationID: PendingOperationID
  /// The message, by the store's identifier. Its row may be gone (see ``reason``).
  public var messageID: MessageID
  /// What the user had done.
  public var action: Action
  /// Why it was undone.
  public var reason: UndoReason
  /// The path of the mailbox the message was in when the action was taken.
  public var mailboxPath: String
  /// The message's subject when the action was undone.
  public var subject: String?
  /// The message's senders when the action was undone.
  public var from: [EmailAddress]
  /// When the server received the message.
  public var receivedDate: Date
}

/// A message, or every message of a mailbox, whose server state is to be fetched again,
/// ignoring the unchanged-mailbox shortcut and the new-mail floor (0020): left by dropping an
/// operation, since the local state restored from what the operation recorded may be stale.
public struct RefetchRequest: Hashable, Sendable {
  /// The mailbox.
  public var mailboxID: MailboxID
  /// The message's UID, or `nil` for every message of the mailbox (a message was put back in
  /// it whose UID there is not known).
  public var uid: StoredUID?

  /// Creates a value.
  public init(mailboxID: MailboxID, uid: StoredUID?) {
    self.mailboxID = mailboxID
    self.uid = uid
  }
}

/// A position in a newest-first message list. Pass it back to get the next page.
///
/// Paging is by key (date, then identifier), so pages stay stable while new mail arrives.
public struct MessageCursor: Hashable, Sendable {
  let receivedDate: Int64
  let id: Int64
}

/// One page of a newest-first message list.
public struct MessagePage: Hashable, Sendable {
  /// The messages, newest first.
  public var messages: [Message]
  /// Where the next page starts, or `nil` when this is the last page.
  public var nextCursor: MessageCursor?
}

/// A partial change to the sync state of a mailbox, saved together with flag changes or
/// removals.
///
/// Every field left at its default leaves the stored value unchanged, so an update can never
/// erase what it does not mention. To replace the whole state, use
/// ``MailDatabase/writeMessages(_:to:syncState:)`` or ``MailDatabase/resetMailbox(_:syncState:)``.
///
/// There is deliberately no UIDVALIDITY field: a new UIDVALIDITY invalidates every stored UID,
/// so it is only ever saved together with the message data that matches it, by the two
/// methods above. UIDNEXT and the highest mod-sequence are server counters that a flag change
/// or a removal can only move to a new known value, never back to unknown, so `nil` for them
/// means "unchanged". Only the progress cursor can be cleared, for example when an
/// interrupted pass that removed or re-flagged messages completes.
public struct MailboxSyncStateUpdate: Hashable, Sendable {
  /// What to do with the stored progress cursor.
  public enum ProgressCursorUpdate: Hashable, Sendable {
    /// Leave the stored cursor as it is.
    case unchanged
    /// Store this cursor.
    case set(String)
    /// Remove the stored cursor.
    case clear
  }

  /// The server's new UIDNEXT, or `nil` to leave the stored value unchanged.
  public var uidNext: UInt32?
  /// The server's new HIGHESTMODSEQ, or `nil` to leave the stored value unchanged.
  public var highestModSequence: UInt64?
  /// What to do with the stored progress cursor.
  public var progressCursor: ProgressCursorUpdate

  /// Creates an update. With no arguments it changes nothing.
  public init(
    uidNext: UInt32? = nil,
    highestModSequence: UInt64? = nil,
    progressCursor: ProgressCursorUpdate = .unchanged
  ) {
    self.uidNext = uidNext
    self.highestModSequence = highestModSequence
    self.progressCursor = progressCursor
  }
}

/// A change to the flags and keywords of a set of messages in one mailbox.
public struct FlagChange: Hashable, Sendable {
  /// How the change combines with the flags a message already has.
  public enum Operation: Hashable, Sendable {
    /// Set the given flags and keywords, keeping the others.
    case add
    /// Clear the given flags and keywords, keeping the others.
    case remove
    /// Make the flags and keywords exactly the given ones.
    case replace
  }

  /// The UIDs of the messages to change. UIDs that are not stored are ignored.
  public var uids: [UInt32]
  /// How to combine the change with the current flags.
  public var operation: Operation
  /// The system flags to add, remove or set.
  public var flags: MessageFlags
  /// The keywords to add, remove or set.
  public var keywords: Set<String>

  /// Creates a flag change.
  public init(
    uids: [UInt32], operation: Operation, flags: MessageFlags, keywords: Set<String> = []
  ) {
    self.uids = uids
    self.operation = operation
    self.flags = flags
    self.keywords = keywords
  }
}
