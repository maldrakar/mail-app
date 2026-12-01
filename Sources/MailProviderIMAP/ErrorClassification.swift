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
/// | `authenticationFailed`            | `authenticationRejected` | no (1)       |
/// | `noUsableAuthenticationMechanism` | `unsupported`            | no (1)       |
/// | `commandFailed`, NO or BAD        | by response code (2)     | no           |
/// | `protocolViolation`               | `permanent`              | yes          |
/// | `connectionClosed`                | `transient`              | yes          |
/// | `responseTooLarge`                | `messageTooLarge` + UID  | yes          |
/// | `commandInProgress`               | `invalidRequest`         | no           |
/// | `streamReadConcurrently`          | `invalidRequest`         | no           |
/// | `connectionUnavailable`           | `transient`              | yes          |
/// | `noMailboxSelected`               | `invalidRequest`         | no           |
/// | `messageNotFound`                 | `messageNotFound` + UID  | no           |
/// | `unsupportedByServer`             | `unsupported`            | no           |
/// | `invalidArgument`                 | `invalidRequest`         | no           |
/// | `CancellationError`               | `cancelled`              | yes (3)      |
/// | anything else                     | `permanent`              | yes          |
///
/// (1) These happen while a session is being opened, so no session exists; ``IMAPProvider``
///     closes the connection.
/// (2) The response code decides (RFC 5530): `AUTHENTICATIONFAILED`, `AUTHORIZATIONFAILED` and
///     `EXPIRED` are `authenticationRejected`; `UNAVAILABLE`, `INUSE`, `LIMIT` and `SERVERBUG`
///     are `transient`; `NONEXISTENT` is `mailboxNotFound`; every other code, no code, and BAD
///     are `permanent`.
/// (3) The IMAP layer leaves the connection untouched when the task was cancelled before a
///     command was sent, and closes it otherwise; the provider cannot tell which, so it always
///     closes the session.
///
/// "Session ends" mirrors `IMAPConnection`'s concurrency contract: after these errors the
/// connection is closed.
enum ErrorClassification {
  /// Classifies `error` (an `IMAPError`, a `CancellationError`, or anything else), removing
  /// `secret` from the description when it is given.
  static func classify(_ error: any Error, removing secret: String? = nil) -> MailProviderError {
    if let error = error as? MailProviderError { return error }
    var classified = classifyUnredacted(error)
    if let secret {
      classified.detail = Redaction.remove(secret, from: classified.detail)
    }
    return classified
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
    case .authenticationFailed:
      return MailProviderError(.authenticationRejected, detail, sessionEnded: false)
    case .noUsableAuthenticationMechanism:
      return MailProviderError(.unsupported, detail, sessionEnded: false)
    case .commandFailed(_, let response):
      return MailProviderError(kind(of: response), detail, sessionEnded: false)
    case .protocolViolation:
      return MailProviderError(.permanent, detail, sessionEnded: true)
    case .responseTooLarge(_, let uid):
      return MailProviderError(.messageTooLarge, detail, uid: uid, sessionEnded: true)
    case .commandInProgress, .streamReadConcurrently, .noMailboxSelected, .invalidArgument:
      return MailProviderError(.invalidRequest, detail, sessionEnded: false)
    case .messageNotFound(let uid):
      return MailProviderError(.messageNotFound, detail, uid: uid, sessionEnded: false)
    case .unsupportedByServer:
      return MailProviderError(.unsupported, detail, sessionEnded: false)
    }
  }

  /// The kind of a NO or BAD answer, from its response code.
  static func kind(of response: ServerResponse) -> MailProviderError.Kind {
    guard response.status == .no, let code = response.code else { return .permanent }
    let name = code.split(separator: " ", maxSplits: 1).first.map { $0.uppercased() } ?? ""
    switch name {
    case "AUTHENTICATIONFAILED", "AUTHORIZATIONFAILED", "EXPIRED": return .authenticationRejected
    case "UNAVAILABLE", "INUSE", "LIMIT", "SERVERBUG": return .transient
    case "NONEXISTENT": return .mailboxNotFound
    default: return .permanent
    }
  }
}

/// Removes a secret from text that may echo it (a server's error message, for example).
enum Redaction {
  static func remove(_ secret: String, from text: String) -> String {
    guard !secret.isEmpty else { return text }
    return text.replacingOccurrences(of: secret, with: "<redacted>")
  }
}
