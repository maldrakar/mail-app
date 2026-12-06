import Foundation

/// The identifier of an outbox entry: its place in its account's outbox, which is sent oldest
/// first (ascending). Assigned by the store, never reused.
public struct OutboxEntryID: RawRepresentable, Hashable, Comparable, Sendable, Codable,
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

/// A file the store keeps for outgoing mail (0026, 0027): a message written for sending, or an
/// attachment of a draft. It lives beside the message bodies, in its account's directory; the
/// store creates it and deletes it together with the rows that name it. Read it, never change,
/// move or delete it.
public struct OutgoingFile: Hashable, Sendable {
  /// The store's own name for the file (32 lower-case hexadecimal digits). Never reused.
  public var name: String
  /// Its size in bytes.
  public var size: Int64

  /// Creates a value.
  public init(name: String, size: Int64) {
    self.name = name
    self.size = size
  }
}

/// What the store keeps about a message written for sending (0026): its envelope, and a summary
/// of its header for lists and for its Sent copy. The message itself is the file of the outbox
/// entry; every attempt sends those same bytes.
public struct OutgoingMessage: Hashable, Sendable {
  /// What it was written as: a draft returned from the outbox is written as that again.
  public var kind: DraftKind
  /// The envelope's sender: the account's address.
  public var sender: String
  /// The envelope's recipients: every To, Cc and Bcc address, once each. Never empty.
  public var recipients: [String]
  /// Whether the message needs the server's SMTPUTF8 (a non-ASCII address, 0025).
  public var requiresUTF8: Bool
  /// The `Message-ID` header.
  public var messageIDHeader: String
  /// The `Date` header: when the user pressed Send.
  public var date: Date
  /// The `From` addresses.
  public var from: [EmailAddress]
  /// The `To` addresses.
  public var to: [EmailAddress]
  /// The `Cc` addresses.
  public var cc: [EmailAddress]
  /// The Bcc recipients: in the envelope and the Sent copy only, never in the sent bytes.
  public var bcc: [EmailAddress]
  /// The subject.
  public var subject: String?
  /// The `In-Reply-To` header.
  public var inReplyTo: String?
  /// The message IDs in the `References` header, oldest first.
  public var references: [String]
  /// The stored message this one replies to or forwards, while it is stored.
  public var originalMessage: MessageID?

  /// Creates a value.
  public init(
    kind: DraftKind = .new, sender: String, recipients: [String], requiresUTF8: Bool = false,
    messageIDHeader: String,
    date: Date, from: [EmailAddress], to: [EmailAddress] = [], cc: [EmailAddress] = [],
    bcc: [EmailAddress] = [], subject: String? = nil, inReplyTo: String? = nil,
    references: [String] = [], originalMessage: MessageID? = nil
  ) {
    self.kind = kind
    self.sender = sender
    self.recipients = recipients
    self.requiresUTF8 = requiresUTF8
    self.messageIDHeader = messageIDHeader
    self.date = date
    self.from = from
    self.to = to
    self.cc = cc
    self.bcc = bcc
    self.subject = subject
    self.inReplyTo = inReplyTo
    self.references = references
    self.originalMessage = originalMessage
  }
}

/// Where an outbox entry is in being sent (0026): the saved step of its current attempt, or
/// what it waits for. The store saves each step before the step's effect can happen, so that
/// the process that sends, reopening the store after a crash at any point, knows whether the
/// message's end of data may have gone out: only ``awaitingAnswer`` says it may have.
///
/// Steps and states:
/// - ``queued``: waiting for its first attempt, or sent again by the user.
/// - ``waiting``: the last attempt failed and proved the message unsent; tried again from
///   ``OutboxEntry/retryAfter`` on, shown with ``OutboxEntry/lastError``.
/// - ``sending``: an attempt began. Nothing that could deliver the message has been written yet,
///   so after a crash it is proven unsent.
/// - ``awaitingAnswer``: saved just before the end of data is written: from here on the server
///   may have accepted the message. After a crash it may have been sent.
/// - ``mayHaveBeenSent``: the answer to the end of data was lost, or a crash came after the
///   mark. Never sent again by itself: the user chooses Send again or Mark as sent.
/// - ``sentCopyWaiting``: accepted; its Sent copy waits for the account to have a Sent mailbox
///   (marked by the server or chosen by the user). It is no unsent mail.
///
/// An entry leaves the outbox when it is accepted (with or without a Sent copy), returned to
/// the user as a draft, or discarded by the user.
///
/// Transitions. Each is one store call and one transaction; a call from any other state throws
/// ``OutgoingMailError/transitionNotAllowed(_:from:_:)`` and changes nothing:
///
/// | From | To | Call (``OutboxTransition``) |
/// |---|---|---|
/// | (none) | ``queued`` | ``OutboxTransition/queue``: the message and its file, in one transaction with deleting the draft it came from |
/// | ``queued``, ``waiting`` | ``sending`` | ``OutboxTransition/beginAttempt`` |
/// | ``sending`` | ``awaitingAnswer`` | ``OutboxTransition/markEndOfData``: before the end of data is written |
/// | ``sending``, ``awaitingAnswer`` | ``waiting`` | ``OutboxTransition/recordFailure``: proven unsent (from ``awaitingAnswer`` only when the server's answer to the end of data refused the message) |
/// | ``awaitingAnswer`` | ``mayHaveBeenSent`` | ``OutboxTransition/markMayHaveBeenSent`` |
/// | ``sending``, ``awaitingAnswer`` | ``queued``, ``waiting``, ``mayHaveBeenSent`` | ``OutboxTransition/settleInterrupted``: after a crash, ``sending`` goes back to ``queued`` (or ``waiting`` when it has a last error), ``awaitingAnswer`` to ``mayHaveBeenSent`` |
/// | ``mayHaveBeenSent`` | ``queued`` | ``OutboxTransition/sendAgain``: the user's choice; failures are forgotten |
/// | ``waiting`` | ``waiting`` | ``OutboxTransition/sendAgain``: due at once, failures kept |
/// | ``awaitingAnswer``, ``mayHaveBeenSent`` | (gone) or ``sentCopyWaiting`` | ``OutboxTransition/recordSent``: accepted, or marked as sent by the user |
/// | ``sentCopyWaiting`` | (gone) | ``OutboxTransition/fileSentCopy`` |
/// | ``queued``, ``waiting``, ``sending``, ``awaitingAnswer`` | (a draft) | ``OutboxTransition/returnToDrafts`` |
/// | ``queued``, ``waiting``, ``mayHaveBeenSent``, ``sentCopyWaiting`` | (gone) | ``OutboxTransition/discard`` |
///
/// A rejected password is not a state of the entry: it holds the whole account
/// (``OutboxEntry/accountHold``) until released.
public enum OutboxState: String, Hashable, Sendable, Codable, CaseIterable {
  case queued
  case waiting
  case sending
  case awaitingAnswer
  case mayHaveBeenSent
  case sentCopyWaiting

  /// Whether the entry holds unsent mail: every state but ``sentCopyWaiting``. Removing an
  /// account with unsent mail needs the user's consent to discard it (0026).
  public var isUnsent: Bool { self != .sentCopyWaiting }
}

/// A store call that changes an outbox entry's state (see ``OutboxState``).
public enum OutboxTransition: String, Hashable, Sendable, CaseIterable {
  case queue
  case beginAttempt
  case markEndOfData
  case recordFailure
  case markMayHaveBeenSent
  case settleInterrupted
  case sendAgain
  case recordSent
  case fileSentCopy
  case returnToDrafts
  case discard
}

/// Why an attempt to send failed, or why a message came back to the user (0026). Holds no
/// message content: the server's reply text at most.
public struct SendFailure: Hashable, Sendable, Codable {
  /// What kind of failure it was.
  public enum Reason: String, Hashable, Sendable, Codable, CaseIterable {
    /// No answer from the server: no network, no connection, no secure connection, a timeout
    /// or a dropped connection with no reply. Being offline: never counted, never returns a
    /// message.
    case noAnswer
    /// The server answered with a temporary refusal (4xx) at some step.
    case temporary
    /// The server refused a recipient for now (452).
    case recipientRefusedForNow
    /// More recipients than the server takes in one transaction (452, or 552 or 5.5.3 after a
    /// recipient was accepted): counted as a temporary refusal.
    case recipientLimit
    /// The server rejected the password: holds the whole account until the user acts.
    case authenticationRejected
    /// The server refused a recipient for good: the message returns naming ``address``.
    case recipientRefused
    /// The message is larger than the server takes (``limit``, when known).
    case tooLarge
    /// Any other permanent refusal (5xx, a missing extension).
    case permanent
    /// The answer to the end of data was lost: the message may have been sent.
    case answerLost
    /// The message's file is missing or damaged on this device.
    case fileMissing
  }

  /// What kind of failure it was.
  public var reason: Reason
  /// What the server said (its reply text), or a description of the local failure.
  public var message: String
  /// The refused recipient, for ``Reason/recipientRefused`` and ``Reason/recipientRefusedForNow``.
  public var address: String?
  /// For ``Reason/recipientLimit``: how many recipients the server accepted before refusing.
  public var acceptedRecipients: Int?
  /// The limit the server named: recipients per transaction for ``Reason/recipientLimit``,
  /// bytes for ``Reason/tooLarge``.
  public var limit: Int64?

  /// Creates a value.
  public init(
    reason: Reason, message: String, address: String? = nil, acceptedRecipients: Int? = nil,
    limit: Int64? = nil
  ) {
    self.reason = reason
    self.message = message
    self.address = address
    self.acceptedRecipients = acceptedRecipients
    self.limit = limit
  }

  /// Whether the failure counts towards the bound that returns a message to the user (the
  /// stage's bound for temporary failures, 0026): only temporary refusals the server answered.
  public var countsTowardsBound: Bool {
    switch reason {
    case .temporary, .recipientRefusedForNow, .recipientLimit: true
    case .noAnswer, .authenticationRejected, .recipientRefused, .tooLarge, .permanent,
      .answerLost, .fileMissing:
      false
    }
  }
}

/// An account's sending held by a rejected password (0026): nothing is sent from the account
/// until the hold is released.
public struct SendingHold: Hashable, Sendable {
  /// The failure that set the hold.
  public var failure: SendFailure
  /// When it was set.
  public var since: Date

  /// Creates a value.
  public init(failure: SendFailure, since: Date) {
    self.failure = failure
    self.since = since
  }
}

/// One message in an account's outbox (0026).
public struct OutboxEntry: Identifiable, Hashable, Sendable {
  /// Its identifier and place in the outbox.
  public var id: OutboxEntryID
  /// The account it is sent from.
  public var accountID: AccountID
  /// Its state, or the saved step of its current attempt.
  public var state: OutboxState
  /// The envelope and a summary of the header.
  public var message: OutgoingMessage
  /// The message as it is sent: no Bcc header.
  public var file: OutgoingFile
  /// The message for the Sent copy, with its Bcc header, when it differs from ``file``.
  public var sentCopyFile: OutgoingFile?
  /// When it entered the outbox.
  public var queuedAt: Date
  /// The attempts begun since it was queued or sent again.
  public var attemptCount: Int
  /// When the current or last attempt began.
  public var attemptStartedAt: Date?
  /// The failures the server answered that count towards the bound
  /// (``SendFailure/countsTowardsBound``).
  public var failureCount: Int
  /// When the first of them happened; `nil` while there is none.
  public var firstFailureAt: Date?
  /// The last failure of any kind, shown while the message waits.
  public var lastError: SendFailure?
  /// When it happened.
  public var lastErrorAt: Date?
  /// When a waiting entry is due again; `nil`: at once.
  public var retryAfter: Date?
  /// For ``OutboxState/sentCopyWaiting``: when the server accepted the message.
  public var sentAt: Date?
  /// The hold on the account's sending, when a rejected password holds it.
  public var accountHold: SendingHold?

  /// Creates a value.
  public init(
    id: OutboxEntryID, accountID: AccountID, state: OutboxState, message: OutgoingMessage,
    file: OutgoingFile, sentCopyFile: OutgoingFile?, queuedAt: Date, attemptCount: Int,
    attemptStartedAt: Date?, failureCount: Int, firstFailureAt: Date?, lastError: SendFailure?,
    lastErrorAt: Date?, retryAfter: Date?, sentAt: Date?, accountHold: SendingHold?
  ) {
    self.id = id
    self.accountID = accountID
    self.state = state
    self.message = message
    self.file = file
    self.sentCopyFile = sentCopyFile
    self.queuedAt = queuedAt
    self.attemptCount = attemptCount
    self.attemptStartedAt = attemptStartedAt
    self.failureCount = failureCount
    self.firstFailureAt = firstFailureAt
    self.lastError = lastError
    self.lastErrorAt = lastErrorAt
    self.retryAfter = retryAfter
    self.sentAt = sentAt
    self.accountHold = accountHold
  }
}

/// Who files an account's sent mail in its Sent mailbox (0026). The default follows the
/// provider kind and is decided outside the store.
public enum SentCopyMode: String, Hashable, Sendable, Codable, CaseIterable {
  /// The provider files a copy itself; the app adds none.
  case providerFiles
  /// The app appends a copy (local first, through the queue of pending operations).
  case append
  /// No copy at all.
  case none
}

/// What becomes of a message's Sent copy once the server accepted it.
public enum SentCopyDisposition: Hashable, Sendable {
  /// A local copy in this Sent mailbox at once, appended to the server through the queue.
  case append(to: MailboxID)
  /// The account has no Sent mailbox yet: the copy waits in the outbox
  /// (``OutboxState/sentCopyWaiting``) until one is marked or chosen.
  case waitForMailbox
  /// No copy: the provider files one itself, or the user turned copies off.
  case none
}

/// An account's settings and state for sending (0026), as the store keeps them.
public struct SentSettings: Hashable, Sendable {
  /// The mailbox the server marks as Sent (the first by path when it marks several), if any.
  public var markedMailbox: MailboxID?
  /// The mailbox the user chose as Sent, if any. Forgotten when that mailbox is deleted.
  public var chosenMailbox: MailboxID?
  /// The per-account choice of who files sent mail; `nil` when the user made none (the
  /// default by provider kind applies).
  public var copyMode: SentCopyMode?
  /// The last size limit the outgoing server announced, in bytes, if known.
  public var outgoingSizeLimit: Int64?
  /// The hold a rejected password put on the account's sending, if any.
  public var hold: SendingHold?

  /// The Sent mailbox: the one the server marks, else the one the user chose.
  public var sentMailbox: MailboxID? { markedMailbox ?? chosenMailbox }

  /// Creates a value; with no arguments, the settings of an account that has none stored.
  public init(
    markedMailbox: MailboxID? = nil, chosenMailbox: MailboxID? = nil,
    copyMode: SentCopyMode? = nil, outgoingSizeLimit: Int64? = nil, hold: SendingHold? = nil
  ) {
    self.markedMailbox = markedMailbox
    self.chosenMailbox = chosenMailbox
    self.copyMode = copyMode
    self.outgoingSizeLimit = outgoingSizeLimit
    self.hold = hold
  }
}

/// A Sent copy the server refused for good, kept in Sent on this device only (0026): never
/// removed locally; the user can retry it or let it be.
public struct KeptSentCopy: Hashable, Sendable {
  /// The local message in Sent.
  public var messageID: MessageID
  /// Its account.
  public var accountID: AccountID
  /// The mailbox it is in.
  public var mailboxID: MailboxID
  /// Its subject.
  public var subject: String?
  /// Its `To` addresses.
  public var to: [EmailAddress]
  /// Its `Date` header.
  public var date: Date?
  /// Why the server refused it.
  public var reason: String
  /// When it was refused, if known.
  public var refusedAt: Date?

  /// Creates a value.
  public init(
    messageID: MessageID, accountID: AccountID, mailboxID: MailboxID, subject: String?,
    to: [EmailAddress], date: Date?, reason: String, refusedAt: Date?
  ) {
    self.messageID = messageID
    self.accountID = accountID
    self.mailboxID = mailboxID
    self.subject = subject
    self.to = to
    self.date = date
    self.reason = reason
    self.refusedAt = refusedAt
  }
}

/// Errors of the outbox, drafts and Sent copies.
public enum OutgoingMailError: Error, Hashable, Sendable {
  /// No outbox entry with this identifier is stored (it was sent, returned or discarded).
  case outboxEntryNotFound(OutboxEntryID)
  /// The entry's state does not allow this transition (see ``OutboxState``); nothing changed.
  case transitionNotAllowed(OutboxEntryID, from: OutboxState, OutboxTransition)
  /// The account has unsent messages in its outbox (this many): removing it needs the user's
  /// consent to discard them (0026).
  case unsentMail(AccountID, count: Int)
  /// No draft with this identifier is stored.
  case draftNotFound(DraftID)
  /// No draft attachment with this identifier is stored.
  case draftAttachmentNotFound(DraftAttachmentID)
  /// The message is not a Sent copy kept on this device only.
  case sentCopyNotKept(MessageID)
}
