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
