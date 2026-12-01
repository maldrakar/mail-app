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
  /// The mailbox the message belongs to.
  public var mailboxID: MailboxID
  /// The header data.
  public var header: MessageHeader
  /// Whether the body has been downloaded.
  public var bodyState: BodyState

  /// Creates a message value.
  public init(
    id: MessageID,
    accountID: AccountID,
    mailboxID: MailboxID,
    header: MessageHeader,
    bodyState: BodyState
  ) {
    self.id = id
    self.accountID = accountID
    self.mailboxID = mailboxID
    self.header = header
    self.bodyState = bodyState
  }
}
