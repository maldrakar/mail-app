import Foundation

/// The identifier of a local draft. Assigned by the store, never reused.
public struct DraftID: RawRepresentable, Hashable, Comparable, Sendable, Codable,
  CustomStringConvertible
{
  /// The underlying integer value.
  public let rawValue: Int64

  /// Wraps an integer value.
  public init(rawValue: Int64) {
    self.rawValue = rawValue
  }

  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

  public var description: String { String(rawValue) }
}

/// The identifier of a draft's attachment. Assigned by the store, never reused.
public struct DraftAttachmentID: RawRepresentable, Hashable, Comparable, Sendable, Codable,
  CustomStringConvertible
{
  /// The underlying integer value.
  public let rawValue: Int64

  /// Wraps an integer value.
  public init(rawValue: Int64) {
    self.rawValue = rawValue
  }

  public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

  public var description: String { String(rawValue) }
}

/// What a draft is written as (0027).
public enum DraftKind: String, Hashable, Sendable, Codable, CaseIterable {
  /// A new message.
  case new
  /// A reply to the original's sender.
  case reply
  /// A reply to all.
  case replyAll
  /// An inline forward.
  case forward
}

/// The part of a draft the user edits (0027): plain text and its header fields.
public struct DraftContent: Hashable, Sendable {
  /// What it is written as.
  public var kind: DraftKind
  /// The stored message it replies to or forwards, while it is stored.
  public var originalMessage: MessageID?
  /// The `In-Reply-To` header it will have.
  public var inReplyTo: String?
  /// The `References` it will have, oldest first.
  public var references: [String]
  /// The `To` addresses.
  public var to: [EmailAddress]
  /// The `Cc` addresses.
  public var cc: [EmailAddress]
  /// The Bcc recipients.
  public var bcc: [EmailAddress]
  /// The subject.
  public var subject: String?
  /// The text. For a returned message not edited yet, empty: the text is in its file
  /// (``ReturnedMessage/file``).
  public var text: String

  /// Creates a value.
  public init(
    kind: DraftKind = .new, originalMessage: MessageID? = nil, inReplyTo: String? = nil,
    references: [String] = [], to: [EmailAddress] = [], cc: [EmailAddress] = [],
    bcc: [EmailAddress] = [], subject: String? = nil, text: String = ""
  ) {
    self.kind = kind
    self.originalMessage = originalMessage
    self.inReplyTo = inReplyTo
    self.references = references
    self.to = to
    self.cc = cc
    self.bcc = bcc
    self.subject = subject
    self.text = text
  }
}

/// A file attached to a draft, copied into the store (0027): moving or deleting the original
/// file later changes nothing.
public struct DraftAttachment: Identifiable, Hashable, Sendable {
  /// Its identifier; attachments are listed in the order they were added.
  public var id: DraftAttachmentID
  /// The file name shown and sent.
  public var name: String
  /// Its media type (for example `application/pdf`).
  public var mediaType: String
  /// The store's copy.
  public var file: OutgoingFile

  /// Creates a value.
  public init(id: DraftAttachmentID, name: String, mediaType: String, file: OutgoingFile) {
    self.id = id
    self.name = name
    self.mediaType = mediaType
    self.file = file
  }
}

/// Why a message came back from the outbox as a draft (0026), with the message as it was
/// written.
public struct ReturnedMessage: Hashable, Sendable {
  /// The reason: a refused address, the recipient limit, the bound for temporary failures (the
  /// last of them), a permanent refusal.
  public var reason: SendFailure
  /// When it came back.
  public var returnedAt: Date
  /// The message as it was written, Bcc header included; `nil` once the draft was edited and
  /// the file let go.
  public var file: OutgoingFile?
  /// The `Message-ID` it was written with.
  public var messageIDHeader: String?

  /// Creates a value.
  public init(
    reason: SendFailure, returnedAt: Date, file: OutgoingFile?, messageIDHeader: String?
  ) {
    self.reason = reason
    self.returnedAt = returnedAt
    self.file = file
    self.messageIDHeader = messageIDHeader
  }
}

/// A message being written, kept on this device only (0027), or one that came back from the
/// outbox (0026).
public struct Draft: Identifiable, Hashable, Sendable {
  /// Its identifier.
  public var id: DraftID
  /// The account it is to be sent from.
  public var accountID: AccountID
  /// What the user edits.
  public var content: DraftContent
  /// Its attachments, in the order they were added.
  public var attachments: [DraftAttachment]
  /// When it was created.
  public var createdAt: Date
  /// When it was last saved.
  public var updatedAt: Date
  /// Why it came back from the outbox, for a returned message; `nil` for a draft the user
  /// started.
  public var returned: ReturnedMessage?

  /// Creates a value.
  public init(
    id: DraftID, accountID: AccountID, content: DraftContent, attachments: [DraftAttachment],
    createdAt: Date, updatedAt: Date, returned: ReturnedMessage?
  ) {
    self.id = id
    self.accountID = accountID
    self.content = content
    self.attachments = attachments
    self.createdAt = createdAt
    self.updatedAt = updatedAt
    self.returned = returned
  }
}
