/// A failure reported by a provider, classified so that the sync engine can decide what to do
/// without knowing the protocol behind it.
///
/// Every error a provider throws is a `MailProviderError`, except errors thrown by the caller's
/// own closure passed to a streamed call, which are rethrown unchanged.
///
/// ``detail`` is for logs and diagnostics. It never contains a password or token: providers
/// build it from protocol errors and remove the secret they signed in with.
public struct MailProviderError: Error, Hashable, Sendable, CustomStringConvertible {
  /// What kind of failure this is, and what the engine is expected to do about it.
  public enum Kind: String, Hashable, Sendable, CaseIterable {
    /// The server refused the credentials (wrong password, revoked app password, expired or
    /// revoked token). Ask the user to sign in again; retrying with the same secret will fail.
    case authenticationRejected
    /// No credential is stored for the account, or the stored one cannot be read. Ask the user
    /// to sign in (0012: an account's settings can arrive on a device before its credential).
    case credentialsMissing
    /// The network or the server failed in a way that may pass: no connection, a timeout, the
    /// connection dropped, the server is temporarily unavailable or overloaded, or the device's
    /// credential store is locked. Retry later, on a new session.
    case transient
    /// A secure connection could not be established: the server's certificate is not trusted or
    /// names another server, or the TLS handshake failed. Do not retry silently; show it to the
    /// user (it can also be a network that intercepts TLS).
    case secureConnectionFailed
    /// The local copy of the mailbox is invalid (its ``MailboxValidity`` changed, or the
    /// backend can no longer report changes since the given cursor). Delete the local copy and
    /// synchronise the mailbox from scratch.
    case mailboxReset
    /// The mailbox does not exist (any more). List the mailboxes again. For a write that names
    /// two mailboxes (a move or a copy), ``MailProviderError/mailbox`` says which one.
    case mailboxNotFound
    /// The message does not exist (any more) in the mailbox. Remove it locally.
    case messageNotFound
    /// One message's header cannot be taken in full: the server's response for it is too large
    /// for the provider's limits, or one the provider cannot read (data it cannot parse, such as
    /// a MIME structure of thousands of parts, or that is invalid). Only ever about one
    /// message, in a header fetch or a body fetch: other responses too large or unreadable are
    /// ``permanent``. ``MailProviderError/uid`` names the message, or is `nil` when the header
    /// batch held several messages and the provider could not tell which of them it was.
    /// Recover as ``MailProviderSession/fetchHeaders(in:validity:uids:options:_:)`` describes:
    /// fetch a named message with ``HeaderFetchOptions/Detail/minimal``, and the rest again (in
    /// batches of 1 when no message was named). When even the minimal fetch reports it, the
    /// provider cannot read anything of the message. From
    /// ``MailProviderSession/fetchBody(in:validity:uid:_:)`` it means the response carrying that
    /// message's body cannot be taken (see there); asking again gets the same answer.
    case messageTooLarge
    /// The server lacks something the request needs (a sign-in mechanism for this kind of
    /// credential, a connection security mode, an extension).
    case unsupported
    /// The caller used the session wrongly: two operations at once, an invalid argument. A bug
    /// in the caller; nothing was changed on the server.
    case invalidRequest
    /// The calling task was cancelled.
    case cancelled
    /// Anything else that retrying the same request will not fix: the server violated the
    /// protocol or refused the request, or the account's settings are invalid. Report it.
    case permanent
  }

  /// The classification.
  public var kind: Kind
  /// A description for logs. Contains no secret.
  public var detail: String
  /// The message concerned, when the failure is about one message
  /// (``Kind/messageTooLarge``, ``Kind/messageNotFound``) and the provider knows it. A
  /// ``Kind/messageTooLarge`` error always names it when its header batch held one message (so
  /// always with a batch size of 1).
  public var uid: UInt32?
  /// The mailbox concerned, for a ``Kind/mailboxNotFound`` thrown by a write (a change of
  /// flags, a move, a copy or a removal): the source, or the target of a move or a copy, so the
  /// caller can tell a message whose mailbox is gone from a move whose target is gone. `nil`
  /// elsewhere.
  public var mailbox: String?
  /// Whether the session that reported the error can no longer be used. When `true`, every
  /// later call on it throws a ``Kind/transient`` error; open a new session.
  public var sessionEnded: Bool
  /// Whether the server was reached and answered with this error itself (in IMAP: a tagged NO
  /// or BAD, a BYE that ended the session, or a mailbox the server opened read-only for a
  /// write), rather than the connection failing or the provider being unable to use what it
  /// received. The connection worked, so a consumer
  /// does not word it as a network problem; ``detail`` then carries the server's text. The
  /// ``kind`` stays as classified: such an error may be ``Kind/transient``.
  public var reportedByServer: Bool

  /// Creates an error.
  public init(
    _ kind: Kind, _ detail: String, uid: UInt32? = nil, mailbox: String? = nil,
    sessionEnded: Bool, reportedByServer: Bool = false
  ) {
    self.kind = kind
    self.detail = detail
    self.uid = uid
    self.mailbox = mailbox
    self.sessionEnded = sessionEnded
    self.reportedByServer = reportedByServer
  }

  public var description: String {
    var text = "\(kind.rawValue): \(detail)"
    if let uid { text += " (UID \(uid))" }
    if let mailbox { text += " (mailbox \(mailbox))" }
    if sessionEnded { text += " [session ended]" }
    return text
  }

  /// The error a session throws for every call after it ended.
  public static func sessionHasEnded(_ reason: String) -> MailProviderError {
    MailProviderError(.transient, "the session has ended: \(reason)", sessionEnded: true)
  }
}
