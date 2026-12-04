import MailModel

/// A mailbox from LIST.
public struct IMAPMailbox: Sendable, Hashable {
  /// The path (decoded to Unicode, `INBOX` in upper case), delimiter and role.
  public var descriptor: MailboxDescriptor
  /// The LIST attributes as the server sent them (for example `\HasChildren`, `\Sent`).
  public var attributes: Set<String>
  /// Whether the mailbox can be selected (it has neither `\Noselect` nor `\NonExistent`).
  public var isSelectable: Bool

  /// Creates a value.
  public init(descriptor: MailboxDescriptor, attributes: Set<String>, isSelectable: Bool) {
    self.descriptor = descriptor
    self.attributes = attributes
    self.isSelectable = isSelectable
  }
}

/// The state of a mailbox opened with ``IMAPConnection/examine(_:)`` or
/// ``IMAPConnection/select(_:)``.
public struct SelectedMailbox: Sendable, Hashable {
  /// The path that was opened.
  public var path: String
  /// UIDVALIDITY.
  public var uidValidity: UInt32
  /// UIDNEXT, when the server sent it.
  public var uidNext: UInt32?
  /// HIGHESTMODSEQ; `nil` when the server has no CONDSTORE or the mailbox has no mod-sequences
  /// (NOMODSEQ).
  public var highestModSequence: UInt64?
  /// The number of messages (EXISTS).
  public var messageCount: Int
  /// Whether the mailbox is open read-only: opened with EXAMINE, or with SELECT answered
  /// `READ-ONLY` (the server does not let this user change it). Commands that change it are
  /// refused before anything is sent.
  public var isReadOnly: Bool

  /// Creates a value.
  public init(
    path: String, uidValidity: UInt32, uidNext: UInt32?, highestModSequence: UInt64?,
    messageCount: Int, isReadOnly: Bool = true
  ) {
    self.path = path
    self.uidValidity = uidValidity
    self.uidNext = uidNext
    self.highestModSequence = highestModSequence
    self.messageCount = messageCount
    self.isReadOnly = isReadOnly
  }

  /// The state in the store's terms (without a progress cursor).
  public var syncState: MailboxSyncState {
    MailboxSyncState(
      uidValidity: uidValidity, uidNext: uidNext, highestModSequence: highestModSequence)
  }
}

/// One message's header data from ``IMAPConnection/fetchHeaders(uids:items:_:)``.
public struct FetchedHeader: Sendable, Hashable {
  /// The header mapped to the store's type. ``MailModel/MessageHeader/bodyStructure`` holds a
  /// ``MIMEStructure`` blob (see ``MIMEStructure/encoded()``); it is absent for a minimal fetch,
  /// and when the server's BODYSTRUCTURE could not be parsed (the rest of the header is kept).
  public var header: MessageHeader
  /// The message's MODSEQ, when the server has CONDSTORE.
  public var modSequence: UInt64?

  /// Creates a value.
  public init(header: MessageHeader, modSequence: UInt64?) {
    self.header = header
    self.modSequence = modSequence
  }
}

/// Which header items to fetch.
public enum HeaderItems: Sendable, Hashable {
  /// UID, flags, INTERNALDATE, RFC822.SIZE, MODSEQ, ENVELOPE, BODYSTRUCTURE and the References
  /// header.
  case full
  /// Only UID, flags, INTERNALDATE, RFC822.SIZE and MODSEQ: small responses, for a message whose
  /// full response exceeded the size limit (``IMAPError/responseTooLarge(limit:uid:)``) or could
  /// not be read (``IMAPError/unreadableMessageData(uid:detail:)``), so it can still be stored
  /// without its envelope and structure. None of these items is written by the message's sender:
  /// the server sets them all, so their size and form do not depend on the message.
  case minimal
}

/// Where a copy or a move put messages, from the server's `COPYUID` response code (RFC 4315).
public struct CopiedUIDs: Sendable, Hashable {
  /// The destination mailbox's UIDVALIDITY.
  public var destinationUIDValidity: UInt32
  /// The UID in the destination mailbox of each source UID the server copied or moved.
  public var destinationUIDs: [UInt32: UInt32]

  /// Creates a value.
  public init(destinationUIDValidity: UInt32, destinationUIDs: [UInt32: UInt32]) {
    self.destinationUIDValidity = destinationUIDValidity
    self.destinationUIDs = destinationUIDs
  }
}

/// Whether ``IMAPConnection/storeFlags(_:flags:keywords:uids:)`` adds flags or removes them.
public enum FlagUpdate: Sendable, Hashable {
  /// `+FLAGS.SILENT`: adds the flags, keeping the others.
  case add
  /// `-FLAGS.SILENT`: removes the flags, keeping the others.
  case remove
}

/// A change reported by ``IMAPConnection/fetchChanges(since:uids:_:)``.
public enum MailboxChange: Sendable, Hashable {
  /// A message whose flags changed (or that is new) since the given mod-sequence.
  case flags(uid: UInt32, flags: MessageFlags, keywords: Set<String>, modSequence: UInt64?)
  /// Messages removed since the given mod-sequence (QRESYNC VANISHED), as UID ranges.
  case vanished([ClosedRange<UInt32>])
}
