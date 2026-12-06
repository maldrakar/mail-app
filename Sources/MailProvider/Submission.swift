import Foundation
import MailModel

// MARK: - Submitting a message

extension ProviderKind {
  /// Whether this kind of provider files a copy of each sent message in Sent itself (0026's
  /// default, from reports, not detected): Gmail, Microsoft and Fastmail do; every other kind,
  /// generic IMAP included, does not.
  public var filesSentMessagesItself: Bool {
    self == .gmail || self == .microsoft || self == .fastmail
  }
}

/// A finished message to submit: a file of bytes, sent as it is (0026). Named apart from the
/// composer's `OutgoingMessage`, which a module may import alongside.
public struct OutgoingMessageFile: Hashable, Sendable {
  /// The file holding the whole message (headers and body, CRLF line ends). It is read while
  /// the message is sent, never held whole in memory, and must not change until the call
  /// returns.
  public var file: URL
  /// The file's size in bytes, checked against the server's size limit before anything is sent.
  public var byteCount: Int
  /// Whether an address, in the envelope or the headers, is not ASCII: the server must accept
  /// such addresses (SMTPUTF8, RFC 6531), or the message is refused before it is sent
  /// (``OutgoingFailure/Reason/notOffered(_:)``).
  public var hasNonASCIIAddresses: Bool
  /// Whether the message holds bytes above 127 outside the headers' addresses; the server must
  /// accept 8-bit content (8BITMIME, RFC 6152). Messages the composer writes never do (0027).
  public var contains8BitBytes: Bool

  /// Creates a value.
  public init(file: URL, byteCount: Int, hasNonASCIIAddresses: Bool, contains8BitBytes: Bool) {
    self.file = file
    self.byteCount = byteCount
    self.hasNonASCIIAddresses = hasNonASCIIAddresses
    self.contains8BitBytes = contains8BitBytes
  }
}

/// Who a submitted message is from and who receives it, apart from its headers: Bcc recipients
/// are here only (0026).
public struct SubmissionEnvelope: Hashable, Sendable {
  /// The sender's address (bare, without a display name).
  public var sender: String
  /// Every recipient's address (bare), at least one.
  public var recipients: [String]

  /// Creates a value.
  public init(sender: String, recipients: [String]) {
    self.sender = sender
    self.recipients = recipients
  }
}

/// What ``MailProvider/submit(_:envelope:beforeCommitting:)`` did.
public struct SubmissionResult: Hashable, Sendable {
  /// What happened to the message.
  public var outcome: SubmissionOutcome
  /// What the outgoing server offers, when the call got far enough to learn it.
  public var server: OutgoingServerInfo?

  /// Creates a value.
  public init(outcome: SubmissionOutcome, server: OutgoingServerInfo?) {
    self.outcome = outcome
    self.server = server
  }
}

/// What happened to a submitted message (0026). Each case is final for the call; deciding when
/// to try again is the caller's.
public enum SubmissionOutcome: Hashable, Sendable {
  /// The server accepted the message for every recipient: the message is sent (0026's only
  /// meaning of "sent"). `serverText` is the server's final answer, as it gave it (lines joined
  /// with a line feed; it may be empty).
  case accepted(serverText: String)
  /// The message was sent to no one: the failure came before the message's end was handed to
  /// the network (also everything before the submission's `beforeCommitting` moment returned),
  /// or the server refused the whole message. Every ``OutgoingFailure/Reason`` can come here;
  /// ``OutgoingFailure/category`` says what to do next.
  case notSent(OutgoingFailure)
  /// Unknown: the message's end may have reached the server, and then no valid answer came (the
  /// connection was lost, a wait timed out, the call was cancelled, an answer was malformed).
  /// The server may have accepted it. Never submit it again without asking the user (0026). The
  /// failure's reason is ``OutgoingFailure/Reason/noAnswer(_:)``.
  case mayHaveBeenAccepted(OutgoingFailure)
}

/// What an outgoing server offers, as far as the caller needs to know before submitting.
public struct OutgoingServerInfo: Hashable, Sendable {
  /// The largest message the server takes, in bytes, when it says (`nil`: no limit announced).
  public var sizeLimit: Int?
  /// Whether it accepts non-ASCII addresses (SMTPUTF8).
  public var acceptsNonASCIIAddresses: Bool
  /// Whether it accepts 8-bit content (8BITMIME).
  public var accepts8BitContent: Bool

  /// Creates a value.
  public init(sizeLimit: Int?, acceptsNonASCIIAddresses: Bool, accepts8BitContent: Bool) {
    self.sizeLimit = sizeLimit
    self.acceptsNonASCIIAddresses = acceptsNonASCIIAddresses
    self.accepts8BitContent = accepts8BitContent
  }
}

/// Why a submission or a check of the outgoing server did not succeed.
///
/// What the caller does next (0026): first the outcome — a failure in
/// ``SubmissionOutcome/mayHaveBeenAccepted(_:)`` means "may have been sent", whatever its
/// category, and is never retried without asking the user — then, for
/// ``SubmissionOutcome/notSent(_:)``, the ``category``; ``countsTowardBound`` alone says
/// whether the failure counts toward 0026's bound on answered temporary refusals.
///
/// Nothing in it ever holds a credential.
public struct OutgoingFailure: Error, Hashable, Sendable, CustomStringConvertible {
  /// What went wrong; ``category`` groups the reasons by what the caller does next.
  public let reason: Reason
  /// The server's answer that is the failure, as it gave it (lines joined with a line feed;
  /// it may be empty); `nil` when the server gave none. Present exactly when
  /// ``serverAnswered`` is `true`, and always present for the reasons that are only ever an
  /// answer (``Reason/refused(temporary:)``,
  /// ``Reason/recipientRefused(address:temporary:)``,
  /// ``Reason/recipientLimit(accepted:limit:)``, ``Reason/authenticationRejected``).
  public let serverText: String?
  /// What happened, for people and logs: the step and the cause. Never holds a credential.
  public var detail: String

  /// Creates a value. For a reason that is only ever the server's answer
  /// (``Reason/refused(temporary:)``, ``Reason/recipientRefused(address:temporary:)``,
  /// ``Reason/recipientLimit(accepted:limit:)``, ``Reason/authenticationRejected``), a missing
  /// `serverText` is taken as an answer without text (empty): such a failure is always
  /// answered, so a refusal for now always counts toward the bound.
  public init(_ reason: Reason, serverText: String? = nil, detail: String) {
    self.reason = reason
    self.serverText = serverText ?? (reason.isOnlyAnAnswer ? "" : nil)
    self.detail = detail
  }

  /// What went wrong.
  public enum Reason: Hashable, Sendable {
    /// No answer from the server: being offline (0026). The connection could not be made or
    /// secured, a wait timed out, the connection was lost, the server's answer was not valid,
    /// or the call was cancelled. Category ``Category/waits``.
    case noAnswer(NoAnswer)
    /// The account's credential cannot be read right now (the device is locked, the Keychain is
    /// busy) but may be later. Nothing was sent. Category ``Category/waits``.
    case credentialUnavailable
    /// The server refused the message, or a step before it, with an answer. `temporary`: it said
    /// "not now" (an SMTP 4xx), category ``Category/refusedForNow``; otherwise it refused for
    /// good (5xx), category ``Category/permanent``. Not used for the cases below that have their
    /// own reason (a recipient, the recipient limit, a message too large, the credentials).
    case refused(temporary: Bool)
    /// The server refused the recipient `address`, before the message was sent: the attempt was
    /// abandoned and the message was sent to no one, not even to the recipients accepted before
    /// it. `temporary`: refused for now (category ``Category/refusedForNow``); otherwise for
    /// good (``Category/permanent``; 0026 returns the message naming the address).
    case recipientRefused(address: String, temporary: Bool)
    /// The server's limit of recipients per message: after `accepted` recipients were accepted,
    /// the next was refused as one too many. The message was sent to no one. `limit` is the
    /// number the server named in its text, when it named one (a hint, not a guarantee).
    /// Counts as a refusal for now (0026, RFC 5321 4.5.3.1.10): category
    /// ``Category/refusedForNow``.
    case recipientLimit(accepted: Int, limit: Int?)
    /// The message is larger than the server takes: found from the server's announced limit
    /// before anything of the message was sent (no ``serverText``), or answered by the server
    /// (an SMTP 552, or enhanced code x.3.4 or x.2.3). `limit` is the server's announced limit,
    /// when it announced one. Category ``Category/permanent``.
    case tooLarge(limit: Int?)
    /// The server rejected the credentials. Nothing can be sent from the account until the user
    /// acts (0026 holds the whole account). Category ``Category/needsUser``.
    case authenticationRejected
    /// No credential is stored for the account, the stored one cannot be read any more, or the
    /// credential store failed in a way that retrying will not help (for example a missing
    /// entitlement). Nothing was sent. Category ``Category/needsUser``.
    case credentialsMissing
    /// The account's outgoing server cannot be used as configured: no outgoing server (no host,
    /// no port), plaintext to a host that is not this machine, or a sign-in this build cannot
    /// do. Nothing was sent. Category ``Category/needsUser``.
    case notConfigured
    /// The server lacks something that is needed (see ``Capability``). Nothing of the message
    /// was sent. Category ``Category/needsUser`` for what the account needs
    /// (``Capability/secureConnectionUpgrade``, ``Capability/signInMethod(offered:)``), and
    /// ``Category/permanent`` for what this message needs
    /// (``Capability/nonASCIIAddresses``, ``Capability/eightBitContent``).
    case notOffered(Capability)
    /// The request cannot be submitted as given: an envelope without recipients or with an
    /// invalid address, a message file that cannot be read. Category ``Category/permanent``.
    case invalidRequest
    /// The caller stopped the submission: its `beforeCommitting` closure threw (see
    /// ``MailProvider/submit(_:envelope:beforeCommitting:)``). The whole message had been
    /// handed over and its end was not; the connection was closed, so the server cannot have
    /// accepted it. The caller's own failure (for example to save its progress), not the
    /// server's: category ``Category/waits``, never counted toward the bound, and the message is
    /// not returned to the user for it.
    case stoppedBeforeCommitting

    /// Whether the reason is only ever the server's answer, so ``OutgoingFailure/serverText``
    /// is always present.
    var isOnlyAnAnswer: Bool {
      switch self {
      case .refused, .recipientRefused, .recipientLimit, .authenticationRejected: true
      default: false
      }
    }
  }

  /// Why there was no answer.
  public enum NoAnswer: Hashable, Sendable {
    /// The connection could not be made: refused, unreachable, or the name not resolved.
    case connectFailed
    /// The connection could not be secured: the TLS handshake failed (for example an untrusted
    /// certificate, or one without the server's name).
    case secureConnectionFailed
    /// A wait for the server timed out.
    case timedOut
    /// The connection was closed by the server or the network.
    case connectionLost
    /// The server's answer was not valid here (malformed, unexpected, or too long); the
    /// connection was closed.
    case invalidAnswer
    /// The calling task was cancelled; the connection was closed.
    case cancelled
  }

  /// Something the server would have to offer.
  public enum Capability: Hashable, Sendable {
    /// Upgrading the connection to a secure one (STARTTLS), which the account's settings
    /// require.
    case secureConnectionUpgrade
    /// A way of signing in that works with the account's credential; `offered` lists the
    /// server's (upper case, sorted), empty when it offers none.
    case signInMethod(offered: [String])
    /// Non-ASCII addresses (SMTPUTF8), for a message that has one.
    case nonASCIIAddresses
    /// 8-bit content (8BITMIME), for a message that has some.
    case eightBitContent
  }

  /// What a failure means for the outbox (0026). Look at the outcome first: a failure in
  /// ``SubmissionOutcome/mayHaveBeenAccepted(_:)`` is "may have been sent" whatever its
  /// category.
  public enum Category: Hashable, Sendable {
    /// Temporary, without an answer from the server: being offline (no connection, no secure
    /// connection, a timeout, a lost connection, an invalid answer, cancellation), a credential
    /// store that cannot be read right now, or the caller's own stop
    /// (``Reason/stoppedBeforeCommitting``). Wait and try again, for as long as it takes; it
    /// never counts toward the bound on answered refusals.
    case waits
    /// Temporary, answered by the server ("not now" at any step, a recipient refused for now,
    /// the recipient limit): try again. Every failure of this category, and
    /// only these, counts toward 0026's bound on answered refusals (``countsTowardBound``); it
    /// always carries the server's answer (``serverText``).
    case refusedForNow
    /// Nothing can be sent from the account until the user acts (credentials, settings, or the
    /// server's support for them): hold the whole account. A missing secure-connection upgrade
    /// or sign-in method (``Capability/secureConnectionUpgrade``,
    /// ``Capability/signInMethod(offered:)``) is here: no message can be sent without it.
    case needsUser
    /// Refused for good: return the message to the user with the reason. A missing extension
    /// that only this message needs (``Capability/nonASCIIAddresses``,
    /// ``Capability/eightBitContent``) is here, for this message only. So is a 5xx answer to
    /// signing in other than a rejected credential (``Reason/refused(temporary:)``, `false`):
    /// it refuses this message, it does not hold the account.
    case permanent
  }

  /// What the failure means for the outbox.
  public var category: Category {
    switch reason {
    case .noAnswer, .credentialUnavailable, .stoppedBeforeCommitting: .waits
    case .refused(let temporary), .recipientRefused(_, let temporary):
      temporary ? .refusedForNow : .permanent
    case .recipientLimit: .refusedForNow
    case .authenticationRejected, .credentialsMissing, .notConfigured: .needsUser
    case .notOffered(.secureConnectionUpgrade), .notOffered(.signInMethod): .needsUser
    case .notOffered(.nonASCIIAddresses), .notOffered(.eightBitContent): .permanent
    case .tooLarge, .invalidRequest: .permanent
    }
  }

  /// Whether the failure counts toward 0026's bound on answered temporary refusals: exactly
  /// when ``category`` is ``Category/refusedForNow``. The one rule for the bound; such a failure
  /// is always ``serverAnswered`` (the initialiser makes sure), while an answered failure of
  /// another category (a permanent refusal, a rejected credential) does not count.
  public var countsTowardBound: Bool { category == .refusedForNow }

  /// Whether the failure is the server's answer (``serverText`` is set). For showing the
  /// server's words; the bound follows ``countsTowardBound``, not this.
  public var serverAnswered: Bool { serverText != nil }

  public var description: String { detail }
}

// MARK: - Adding a message to a mailbox

/// Where ``MailProviderSession/appendMessage(from:to:flags:receivedDate:)`` put a message.
public enum NewUID: Hashable, Sendable {
  /// The backend named the new message's UID, valid with `validity` (the mailbox's). This is
  /// proof that the message is in the mailbox under that UID.
  case reported(validity: MailboxValidity, uid: UInt32)
  /// The backend added the message but did not name it (an IMAP server without UIDPLUS, or an
  /// answer that is not trusted); find it by other means, for example its Message-ID.
  case notReported
}
