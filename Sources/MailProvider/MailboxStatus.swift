import MailModel

/// An opaque token for the identity of a mailbox's message UIDs.
///
/// While it stays the same, a UID names the same message. When it changes, every UID the local
/// copy holds is meaningless, and the local copy of the mailbox must be rebuilt from scratch.
///
/// Callers only compare tokens for equality and persist them. For IMAP the raw value is
/// UIDVALIDITY in decimal; see ``MailModel/MailboxSyncState`` (in this module's
/// `MailboxSyncState` extension) for how it is stored.
public struct MailboxValidity: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
  /// The provider's representation. Persist it as is.
  public let rawValue: String

  /// Wraps a persisted value.
  public init(rawValue: String) {
    self.rawValue = rawValue
  }

  public var description: String { rawValue }
}

/// An opaque position in a mailbox's change history: "everything up to here is known".
///
/// Passed back to ``MailProviderSession/fetchChanges(in:since:known:_:)`` to learn what changed
/// after it. A cursor is meaningful only together with the ``MailboxValidity`` it was obtained
/// with (see ``SyncPoint``). For IMAP the raw value is HIGHESTMODSEQ (CONDSTORE) in decimal.
public struct ChangeCursor: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
  /// The provider's representation. Persist it as is.
  public let rawValue: String

  /// Wraps a persisted value.
  public init(rawValue: String) {
    self.rawValue = rawValue
  }

  public var description: String { rawValue }
}

/// Where the local copy of a mailbox stands: the validity its UIDs belong to, and, when the
/// backend has change cursors, the cursor it was last synchronised to.
public struct SyncPoint: Hashable, Sendable {
  /// The validity the local UIDs belong to.
  public var validity: MailboxValidity
  /// The cursor of the last completed synchronisation, or `nil` when there is none (never
  /// synchronised with cursors, or the backend has none). `nil` makes
  /// ``MailProviderSession/fetchChanges(in:since:known:_:)`` compare everything.
  public var cursor: ChangeCursor?

  /// Creates a sync point.
  public init(validity: MailboxValidity, cursor: ChangeCursor?) {
    self.validity = validity
    self.cursor = cursor
  }
}

/// The state of a mailbox on the server, from ``MailProviderSession/status(of:)``.
public struct MailboxStatus: Hashable, Sendable {
  /// The mailbox's path as the provider names it (``ProviderMailbox/path``).
  public var path: String
  /// The identity of the mailbox's UIDs. Compare it with the stored one: when they differ, the
  /// local copy must be reset.
  public var validity: MailboxValidity
  /// The current change cursor, or `nil` when the backend keeps none for this mailbox (for IMAP:
  /// no CONDSTORE, or the mailbox answered NOMODSEQ). With `nil`, changes are found by
  /// comparing every message (see ``MailProviderSession/fetchChanges(in:since:known:_:)``).
  public var changeCursor: ChangeCursor?
  /// The number of messages in the mailbox.
  public var messageCount: Int
  /// A lower bound for the UID of the next message to arrive, when the backend knows it (IMAP
  /// UIDNEXT). Messages with a UID at or above it did not exist when the status was taken.
  public var nextUID: UInt32?

  /// Creates a status value.
  public init(
    path: String, validity: MailboxValidity, changeCursor: ChangeCursor?, messageCount: Int,
    nextUID: UInt32?
  ) {
    self.path = path
    self.validity = validity
    self.changeCursor = changeCursor
    self.messageCount = messageCount
    self.nextUID = nextUID
  }

  /// The sync point to save once the local copy reflects this status.
  public var syncPoint: SyncPoint {
    SyncPoint(validity: validity, cursor: changeCursor)
  }
}

// MARK: - Mapping onto the stored sync state

// The store's schema (migration v1) is IMAP-shaped: per mailbox it keeps `uidValidity`
// (UInt32), `uidNext` (UInt32) and `highestModSeq` (UInt64) columns, and message rows keyed by a
// numeric UID. The opaque tokens map onto it like this:
//
// | Provider value               | IMAP meaning    | Store column    |
// |------------------------------|-----------------|-----------------|
// | MailboxStatus.validity       | UIDVALIDITY     | uidValidity     |
// | MailboxStatus.nextUID        | UIDNEXT         | uidNext         |
// | MailboxStatus.changeCursor   | HIGHESTMODSEQ   | highestModSeq   |
//
// A backend whose tokens are not decimal numbers in those ranges (a JMAP state string, a
// Microsoft Graph delta link) cannot be stored in these columns: `MailboxSyncState(storing:)`
// returns nil for it, and such a backend needs a schema migration with text columns first.

extension MailboxValidity {
  /// A validity from a number, the form the store keeps (IMAP UIDVALIDITY).
  public init(uidValidity: UInt32) {
    self.init(rawValue: String(uidValidity))
  }

  /// The value as the store's `uidValidity` number, or `nil` when the token is not a canonical
  /// decimal `UInt32`.
  public var uidValidity: UInt32? {
    guard let value = UInt32(rawValue), String(value) == rawValue else { return nil }
    return value
  }
}

extension ChangeCursor {
  /// A cursor from a number, the form the store keeps (IMAP HIGHESTMODSEQ).
  public init(modSequence: UInt64) {
    self.init(rawValue: String(modSequence))
  }

  /// The value as the store's `highestModSeq` number, or `nil` when the token is not a
  /// canonical decimal `UInt64`.
  public var modSequence: UInt64? {
    guard let value = UInt64(rawValue), String(value) == rawValue else { return nil }
    return value
  }
}

extension MailboxSyncState {
  /// The state to store once the local copy reflects `status`, or `nil` when the status's
  /// tokens cannot be held by the store's numeric columns (see the table above).
  public init?(storing status: MailboxStatus, progressCursor: String? = nil) {
    guard let uidValidity = status.validity.uidValidity else { return nil }
    var highestModSequence: UInt64?
    if let cursor = status.changeCursor {
      guard let value = cursor.modSequence else { return nil }
      highestModSequence = value
    }
    self.init(
      uidValidity: uidValidity, uidNext: status.nextUID, highestModSequence: highestModSequence,
      progressCursor: progressCursor)
  }

  /// The stored sync point, or `nil` when the mailbox was never synchronised (no stored
  /// validity).
  public var syncPoint: SyncPoint? {
    guard let uidValidity else { return nil }
    return SyncPoint(
      validity: MailboxValidity(uidValidity: uidValidity),
      cursor: highestModSequence.map { ChangeCursor(modSequence: $0) })
  }
}
