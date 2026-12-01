/// The special purpose of a mailbox, used to find the inbox, sent mail and so on across
/// accounts and providers.
public enum MailboxRole: String, Hashable, Sendable, Codable, CaseIterable {
  /// The inbox.
  case inbox
  /// Sent mail.
  case sent
  /// Drafts.
  case drafts
  /// Deleted mail.
  case trash
  /// Spam.
  case junk
  /// Archived mail.
  case archive
  /// A virtual mailbox holding all mail (for example Gmail's "All Mail").
  case allMail
  /// A virtual mailbox holding flagged mail.
  case flagged
  /// No special purpose.
  case none
}

/// A mailbox as the server lists it: what the store needs to create or update a mailbox.
public struct MailboxDescriptor: Hashable, Sendable {
  /// The full server path, unique within an account.
  public var path: String
  /// The hierarchy delimiter, or `nil` when the server has none.
  public var delimiter: String?
  /// The special purpose of the mailbox.
  public var role: MailboxRole

  /// Creates a descriptor.
  public init(path: String, delimiter: String?, role: MailboxRole = .none) {
    self.path = path
    self.delimiter = delimiter
    self.role = role
  }
}

/// A stored mailbox of an account.
public struct Mailbox: Identifiable, Hashable, Sendable {
  /// The local identifier.
  public var id: MailboxID
  /// The account the mailbox belongs to.
  public var accountID: AccountID
  /// The full server path, unique within the account.
  public var path: String
  /// The hierarchy delimiter, or `nil` when the server has none.
  public var delimiter: String?
  /// The special purpose of the mailbox.
  public var role: MailboxRole

  /// Creates a mailbox value.
  public init(
    id: MailboxID, accountID: AccountID, path: String, delimiter: String?, role: MailboxRole
  ) {
    self.id = id
    self.accountID = accountID
    self.path = path
    self.delimiter = delimiter
    self.role = role
  }
}

/// A mailbox with the number of messages stored for it, for display.
public struct MailboxSummary: Identifiable, Hashable, Sendable {
  /// The mailbox.
  public var mailbox: Mailbox
  /// The number of stored messages.
  public var totalCount: Int
  /// The number of stored messages without the seen flag.
  public var unreadCount: Int

  /// The mailbox's identifier.
  public var id: MailboxID { mailbox.id }

  /// Creates a summary.
  public init(mailbox: Mailbox, totalCount: Int, unreadCount: Int) {
    self.mailbox = mailbox
    self.totalCount = totalCount
    self.unreadCount = unreadCount
  }
}

/// Where synchronisation of one mailbox stands.
///
/// An empty state (all `nil`) means the mailbox has never been synchronised.
public struct MailboxSyncState: Hashable, Sendable {
  /// The server's UIDVALIDITY. When it changes, every stored UID of the mailbox is invalid.
  public var uidValidity: UInt32?
  /// The server's UIDNEXT when the state was saved.
  public var uidNext: UInt32?
  /// The server's HIGHESTMODSEQ when the state was saved (CONDSTORE).
  public var highestModSequence: UInt64?
  /// Where an interrupted first sync resumes. Its content belongs to the sync engine; the
  /// store keeps it as is.
  public var progressCursor: String?

  /// Creates a sync state. With no arguments it is the empty state.
  public init(
    uidValidity: UInt32? = nil,
    uidNext: UInt32? = nil,
    highestModSequence: UInt64? = nil,
    progressCursor: String? = nil
  ) {
    self.uidValidity = uidValidity
    self.uidNext = uidNext
    self.highestModSequence = highestModSequence
    self.progressCursor = progressCursor
  }
}
