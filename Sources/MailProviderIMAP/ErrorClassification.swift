import Foundation
import MailCredentials
import MailIMAP
import MailProvider

/// How every failure of the IMAP layer maps onto ``MailProvider/MailProviderError``.
///
/// | `IMAPError` case                  | Kind                     | Session ends |
/// |-----------------------------------|--------------------------|--------------|
/// | `invalidConfiguration`            | `permanent`              | yes          |
/// | `connectFailed`                   | `transient`              | yes          |
/// | `tlsHandshakeFailed`              | `secureConnectionFailed` | yes          |
/// | `connectTimeout`                  | `transient`              | yes          |
/// | `inactivityTimeout`               | `transient`              | yes          |
/// | `authenticationFailed`            | by response (4)          | no (1)       |
/// | `noUsableAuthenticationMechanism` | `unsupported`            | no (1)       |
/// | `commandFailed`, NO or BAD        | by response code (2)     | no           |
/// | `protocolViolation`               | `permanent`              | yes          |
/// | `connectionClosed`                | `transient`              | yes          |
/// | `responseTooLarge`                | `permanent` (5)          | yes          |
/// | `unreadableMessageData`           | `permanent` (5)          | yes          |
/// | `commandInProgress`               | `invalidRequest`         | no           |
/// | `streamReadConcurrently`          | `invalidRequest`         | no           |
/// | `connectionUnavailable`           | `transient`              | yes          |
/// | `noMailboxSelected`               | `invalidRequest`         | no           |
/// | `mailboxReadOnly`                 | `permanent` (6)          | no           |
/// | `messageNotFound`                 | `messageNotFound` + UID  | no           |
/// | `unsupportedByServer`             | `unsupported`            | no           |
/// | `invalidArgument`                 | `invalidRequest`         | no           |
/// | `CancellationError`               | `cancelled`              | yes (3)      |
/// | anything else                     | `permanent`              | yes          |
///
/// (1) These happen while a session is being opened, so no session exists; ``IMAPProvider``
///     closes the connection.
/// (2) The response code decides (RFC 5530): `AUTHENTICATIONFAILED`, `AUTHORIZATIONFAILED` and
///     `EXPIRED` are `authenticationRejected`; `UNAVAILABLE`, `INUSE`, `LIMIT`, `SERVERBUG` and
///     `EXPUNGEISSUED` are `transient`; `NONEXISTENT` and `TRYCREATE` (the target of a copy or a
///     move does not exist) are `mailboxNotFound`; every other code (among them `OVERQUOTA`,
///     `NOPERM`, `CANNOT`), no code, and BAD are `permanent`. `EXPUNGEISSUED` (RFC 2180,
///     RFC 9051) means another client expunged messages of the mailbox while this command ran
///     (a FETCH that covered one of them): the next attempt, after the mailbox is read again, does not meet it. A NO without
///     a code stays `permanent` even for a FETCH: it says nothing of why, and a server that
///     refuses a fetch for good would otherwise be retried for ever.
/// (3) The IMAP layer leaves the connection untouched when the task was cancelled before a
///     command was sent, and closes it otherwise; the provider cannot tell which, so it always
///     closes the session.
/// (4) A refused sign-in: NO with `UNAVAILABLE`, `INUSE`, `LIMIT` or `SERVERBUG` is `transient`
///     (the server's authentication backend is down or busy; the password may be right); BAD is
///     `permanent` (the server did not understand the command, which says nothing about the
///     password); any other NO, with or without a code, and no response at all are
///     `authenticationRejected`. The IMAP layer reports a BAD to LOGIN as `authenticationFailed`
///     and a BAD to AUTHENTICATE as `commandFailed`; both end up `permanent`.
/// (5) The detail says during which operation it happened. Two exceptions. In a header batch
///     fetch (`HeaderBatchSource`) both are `messageTooLarge` (one message's header cannot be
///     taken in full: too large, or its FETCH data unreadable), because the batch's commands
///     cover no other message that might exist, so they concern the header of a message of the
///     batch; the error names that message when the IMAP layer had its UID (a server may send
///     ENVELOPE or BODYSTRUCTURE before UID) or when the batch holds one UID. In a body's stream
///     (`IMAPProviderSession.bodyFailure`) a response too large is `messageTooLarge` naming the
///     message (its FETCH response cannot be taken; the body literal itself has no limit) only
///     when the IMAP layer read it in a FETCH response under that message's UID, already read;
///     with no UID yet, another UID, or outside a FETCH response it stays `permanent`.
///     Everywhere else (opening a mailbox, listing mailboxes or UIDs, a change stream) they are
///     not about one message: the recovery recipe for `messageTooLarge` must not loop on them.
///     (The IMAP layer reports `unreadableMessageData` only for data inside a
///     FETCH response; a response the parser cannot read anywhere else is a
///     `protocolViolation`, `permanent` everywhere.)
///
/// (6) The IMAP layer refuses, before sending anything, a change to a mailbox open read-only.
///     ``IMAPProviderSession`` checks the answer to SELECT itself and throws `permanent` marked
///     as reported by the server, so this case only follows a mistake in the provider.
///
/// Writes (changing flags, moving, copying, removing) in short, for the layer that queues
/// them: `transient` may pass (retry later, on a new session when it ended);
/// `authenticationRejected` needs the user; `mailboxReset`, `mailboxNotFound` (with
/// ``MailProvider/MailProviderError/mailbox`` naming the source or the target) and
/// `messageNotFound` say what is gone; `permanent`, `unsupported` and `invalidRequest` are
/// refusals that retrying does not change. A NO without a code, a read-only mailbox and
/// `OVERQUOTA` are refusals: retrying cannot help until the user acts, and the user learns of
/// it from the refused change, with the server's text. IMAP's UID commands skip messages that
/// no longer exist without an error, so a write never reports one gone.
///
/// "Session ends" mirrors `IMAPConnection`'s concurrency contract: after these errors the
/// connection is closed.
enum ErrorClassification {
  /// Classifies `error` (an `IMAPError`, a `CancellationError`, or anything else), removing
  /// every string of `secrets` from the description. `operation` says what was being done
  /// ("signing in", "fetching changes in INBOX"); details that need it (a response too large)
  /// name it.
  ///
  /// `serverBye` is the text of the BYE the server sent on this connection, if any
  /// (`IMAPConnection.serverBye`): a closed connection is then the server's doing, and the
  /// detail says so.
  ///
  /// The detail tells a consumer who failed, so it can word the problem properly (the kind
  /// alone does not: a server error and a network failure are both `transient`):
  /// - the server reported an error: it answered NO or BAD (`commandFailed`, or a sign-in
  ///   refused with a response), or ended the session with BYE. The error is marked
  ///   ``MailProvider/MailProviderError/reportedByServer`` (what consumers go by), and its
  ///   detail starts with ``serverErrorPrefix`` and carries the server's text;
  /// - the network or the connection failed: "could not connect: …", "the connection was
  ///   closed…" (no BYE), "timed out connecting to the server", "the server did not answer in
  ///   time", "TLS handshake failed: …".
  static func classify(
    _ error: any Error, removing secrets: [String] = [], during operation: String? = nil,
    serverBye: String? = nil
  ) -> MailProviderError {
    if let error = error as? MailProviderError { return error }
    var classified = classifyUnredacted(error)
    if let detail = serverErrorDetail(error, serverBye: serverBye) {
      classified.detail = detail
      classified.reportedByServer = true
    }
    if let operation, Self.namesTheOperation(error) {
      classified.detail += " while \(operation)"
    }
    classified.detail = Redaction.remove(secrets, from: classified.detail)
    return classified
  }

  /// Whether the detail of `error` says during which operation it happened (note 5).
  private static func namesTheOperation(_ error: any Error) -> Bool {
    switch error as? IMAPError {
    case .responseTooLarge?, .unreadableMessageData?: true
    default: false
    }
  }

  /// How the detail of an error the server reported begins.
  static let serverErrorPrefix = "the server reported an error"

  /// The detail of an error the server reported (see ``classify(_:removing:during:serverBye:)``),
  /// or `nil` for any other error.
  private static func serverErrorDetail(_ error: any Error, serverBye: String?) -> String? {
    switch error as? IMAPError {
    case .commandFailed?, .authenticationFailed(.some)?:
      return "\(serverErrorPrefix): \(error)"
    case .connectionClosed(let text?)? where text == serverBye:
      let said = text.isEmpty ? "" : ": \(text)"
      return "\(serverErrorPrefix) and ended the session (BYE)\(said)"
    default:
      return nil
    }
  }

  private static func classifyUnredacted(_ error: any Error) -> MailProviderError {
    if error is CancellationError {
      return MailProviderError(.cancelled, "the operation was cancelled", sessionEnded: true)
    }
    if let error = error as? CredentialStoreError {
      switch error {
      case .temporarilyUnavailable:
        return MailProviderError(.transient, "\(error)", sessionEnded: true)
      case .unreadableItem:
        return MailProviderError(.credentialsMissing, "\(error)", sessionEnded: true)
      case .failed:
        return MailProviderError(.permanent, "\(error)", sessionEnded: true)
      }
    }
    guard let error = error as? IMAPError else {
      return MailProviderError(.permanent, "unexpected error: \(error)", sessionEnded: true)
    }
    let detail = error.description
    switch error {
    case .invalidConfiguration:
      return MailProviderError(.permanent, detail, sessionEnded: true)
    case .connectFailed, .connectTimeout, .inactivityTimeout, .connectionClosed,
      .connectionUnavailable:
      return MailProviderError(.transient, detail, sessionEnded: true)
    case .tlsHandshakeFailed:
      return MailProviderError(.secureConnectionFailed, detail, sessionEnded: true)
    case .authenticationFailed(let response):
      return MailProviderError(signInKind(of: response), detail, sessionEnded: false)
    case .noUsableAuthenticationMechanism:
      return MailProviderError(.unsupported, detail, sessionEnded: false)
    case .commandFailed(_, let response):
      return MailProviderError(kind(of: response), detail, sessionEnded: false)
    case .protocolViolation:
      return MailProviderError(.permanent, detail, sessionEnded: true)
    case .responseTooLarge, .unreadableMessageData:
      return MailProviderError(.permanent, detail, sessionEnded: true)
    case .commandInProgress, .streamReadConcurrently, .noMailboxSelected, .invalidArgument:
      return MailProviderError(.invalidRequest, detail, sessionEnded: false)
    case .mailboxReadOnly:
      return MailProviderError(.permanent, detail, sessionEnded: false)
    case .messageNotFound(let uid):
      return MailProviderError(.messageNotFound, detail, uid: uid, sessionEnded: false)
    case .unsupportedByServer:
      return MailProviderError(.unsupported, detail, sessionEnded: false)
    }
  }

  /// The kind of a refused sign-in, from the server's answer (note 4 above).
  static func signInKind(of response: ServerResponse?) -> MailProviderError.Kind {
    guard let response else { return .authenticationRejected }
    guard response.status == .no else { return .permanent }
    switch codeName(response) {
    case "UNAVAILABLE", "INUSE", "LIMIT", "SERVERBUG": return .transient
    default: return .authenticationRejected
    }
  }

  private static func codeName(_ response: ServerResponse) -> String {
    response.code?.split(separator: " ", maxSplits: 1).first.map { $0.uppercased() } ?? ""
  }

  /// The kind of a NO or BAD answer, from its response code.
  static func kind(of response: ServerResponse) -> MailProviderError.Kind {
    guard response.status == .no else { return .permanent }
    switch codeName(response) {
    case "AUTHENTICATIONFAILED", "AUTHORIZATIONFAILED", "EXPIRED": return .authenticationRejected
    case "UNAVAILABLE", "INUSE", "LIMIT", "SERVERBUG", "EXPUNGEISSUED": return .transient
    case "NONEXISTENT", "TRYCREATE": return .mailboxNotFound
    default: return .permanent
    }
  }
}

/// Removes secrets from text that may echo them (a server's error message, for example).
enum Redaction {
  /// Replaces every occurrence of each non-empty string of `secrets` in `text`.
  static func remove(_ secrets: [String], from text: String) -> String {
    // Longest first, so a shorter form inside a longer one does not break the longer one up.
    secrets.filter { !$0.isEmpty }.sorted { $0.count > $1.count }.reduce(text) {
      $0.replacingOccurrences(of: $1, with: "<redacted>")
    }
  }

  /// What may reveal `secret` in text: the secret itself, its Base64 form, and the Base64 forms
  /// of the SASL initial responses that carry it (PLAIN, XOAUTH2 and OAUTHBEARER, built as the
  /// IMAP layer builds them), each with and without padding.
  static func forms(of secret: String, username: String, host: String, port: Int) -> [String] {
    guard !secret.isEmpty else { return [] }
    let escaped = username.replacingOccurrences(of: "=", with: "=3D")
      .replacingOccurrences(of: ",", with: "=2C")
    let payloads: [[UInt8]] = [
      Array(secret.utf8),
      [0] + Array(username.utf8) + [0] + Array(secret.utf8),
      Array("user=\(username)\u{1}auth=Bearer \(secret)\u{1}\u{1}".utf8),
      Array(
        ("n,a=\(escaped),\u{1}host=\(host)\u{1}port=\(port)\u{1}auth=Bearer \(secret)"
          + "\u{1}\u{1}").utf8),
    ]
    var forms = [secret]
    for payload in payloads {
      var encoded = Data(payload).base64EncodedString()
      forms.append(encoded)
      while encoded.hasSuffix("=") { encoded.removeLast() }
      forms.append(encoded)
    }
    return forms
  }
}
