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

/// The state of a mailbox opened with ``IMAPConnection/examine(_:)``.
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

  /// Creates a value.
  public init(
    path: String, uidValidity: UInt32, uidNext: UInt32?, highestModSequence: UInt64?,
    messageCount: Int
  ) {
    self.path = path
    self.uidValidity = uidValidity
    self.uidNext = uidNext
    self.highestModSequence = highestModSequence
    self.messageCount = messageCount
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

/// A change reported by ``IMAPConnection/fetchChanges(since:uids:_:)``.
public enum MailboxChange: Sendable, Hashable {
  /// A message whose flags changed (or that is new) since the given mod-sequence.
  case flags(uid: UInt32, flags: MessageFlags, keywords: Set<String>, modSequence: UInt64?)
  /// Messages removed since the given mod-sequence (QRESYNC VANISHED), as UID ranges.
  case vanished([ClosedRange<UInt32>])
}
