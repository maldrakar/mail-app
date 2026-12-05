import Foundation

/// An email address with an optional display name.
public struct EmailAddress: Hashable, Sendable, Codable {
  /// The display name, if any.
  public var name: String?
  /// The address itself (`local@domain`).
  public var address: String

  /// Creates an address.
  public init(name: String? = nil, address: String) {
    self.name = name
    self.address = address
  }
}

/// The system flags of a message. Keywords (user-defined flags) are kept separately in
/// ``MessageHeader/keywords``.
public struct MessageFlags: OptionSet, Hashable, Sendable {
  public let rawValue: Int

  public init(rawValue: Int) {
    self.rawValue = rawValue
  }

  /// The message has been read.
  public static let seen = MessageFlags(rawValue: 1 << 0)
  /// The message has been answered.
  public static let answered = MessageFlags(rawValue: 1 << 1)
  /// The message is flagged for attention.
  public static let flagged = MessageFlags(rawValue: 1 << 2)
  /// The message is marked for deletion.
  public static let deleted = MessageFlags(rawValue: 1 << 3)
  /// The message is a draft.
  public static let draft = MessageFlags(rawValue: 1 << 4)
}

/// Whether a message's body has been downloaded to the device.
public enum BodyState: String, Hashable, Sendable, Codable, CaseIterable {
  /// Only the header is stored.
  case notDownloaded
  /// The body has been downloaded.
  case downloaded
}

/// The header data of one message, as fetched from the server.
public struct MessageHeader: Hashable, Sendable {
  /// The message's UID, unique within its mailbox. Never 0.
  public var uid: UInt32
  /// The `Message-ID` header.
  public var messageIDHeader: String?
  /// The `In-Reply-To` header.
  public var inReplyTo: String?
  /// The message IDs in the `References` header, oldest first.
  public var references: [String]
  /// The subject.
  public var subject: String?
  /// The `From` addresses.
  public var from: [EmailAddress]
  /// The `To` addresses.
  public var to: [EmailAddress]
  /// The `Cc` addresses.
  public var cc: [EmailAddress]
  /// The `Bcc` addresses.
  public var bcc: [EmailAddress]
  /// The `Reply-To` addresses.
  public var replyTo: [EmailAddress]
  /// The `Date` header.
  public var sentDate: Date?
  /// When the server received the message (the IMAP internal date). Lists are ordered by it.
  public var receivedDate: Date
  /// The size of the full message in bytes.
  public var size: Int64?
  /// The system flags.
  public var flags: MessageFlags
  /// The keywords (user-defined flags such as `$Forwarded`).
  public var keywords: Set<String>
  /// The body structure as fetched. Its format belongs to the sync engine; the store keeps
  /// it as is.
  public var bodyStructure: Data?

  /// Creates a header value.
  public init(
    uid: UInt32,
    messageIDHeader: String? = nil,
    inReplyTo: String? = nil,
    references: [String] = [],
    subject: String? = nil,
    from: [EmailAddress] = [],
    to: [EmailAddress] = [],
    cc: [EmailAddress] = [],
    bcc: [EmailAddress] = [],
    replyTo: [EmailAddress] = [],
    sentDate: Date? = nil,
    receivedDate: Date,
    size: Int64? = nil,
    flags: MessageFlags = [],
    keywords: Set<String> = [],
    bodyStructure: Data? = nil
  ) {
    self.uid = uid
    self.messageIDHeader = messageIDHeader
    self.inReplyTo = inReplyTo
    self.references = references
    self.subject = subject
    self.from = from
    self.to = to
    self.cc = cc
    self.bcc = bcc
    self.replyTo = replyTo
    self.sentDate = sentDate
    self.receivedDate = receivedDate
    self.size = size
    self.flags = flags
    self.keywords = keywords
    self.bodyStructure = bodyStructure
  }
}

/// A stored message: its header and where it lives.
public struct Message: Identifiable, Hashable, Sendable {
  /// The local identifier.
  public var id: MessageID
  /// The account the message belongs to.
  public var accountID: AccountID
  /// The mailbox the message belongs to, in the local state: after the user moved it, the
  /// mailbox it was moved to, even before the server has it there.
  public var mailboxID: MailboxID
  /// The message's UID in ``mailboxID``, or `nil` while it is not known: the user moved the
  /// message there and the server has not yet named (or the target's sync not yet proven) its
  /// new UID. Every use of the server's identifier of a stored message reads this, never
  /// `header.uid`.
  public var uid: UInt32?
  /// The header data, with the flags of the local state (the user's pending actions applied).
  ///
  /// Its `uid` is the message's UID when ``uid`` has one, and 0 when ``uid`` is `nil`: never a
  /// valid UID, so a request that uses it by mistake fails instead of naming another message.
  public var header: MessageHeader
  /// Whether the body has been downloaded.
  public var bodyState: BodyState

  /// Creates a message value whose UID is the one in its header: none when the header's is 0,
  /// which is never a valid UID.
  public init(
    id: MessageID,
    accountID: AccountID,
    mailboxID: MailboxID,
    header: MessageHeader,
    bodyState: BodyState
  ) {
    self.init(
      id: id, accountID: accountID, mailboxID: mailboxID, uid: header.uid, header: header,
      bodyState: bodyState)
  }

  /// Creates a message value whose UID may be unknown (`nil`, or 0, which is never a valid UID
  /// and is taken as unknown); the header's `uid` is set to match (0 when unknown).
  public init(
    id: MessageID,
    accountID: AccountID,
    mailboxID: MailboxID,
    uid: UInt32?,
    header: MessageHeader,
    bodyState: BodyState
  ) {
    let uid = uid == 0 ? nil : uid
    self.id = id
    self.accountID = accountID
    self.mailboxID = mailboxID
    self.uid = uid
    var header = header
    header.uid = uid ?? 0
    self.header = header
    self.bodyState = bodyState
  }
}
