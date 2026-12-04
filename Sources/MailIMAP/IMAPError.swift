/// Everything that can go wrong in the IMAP client layer, except cancellation, which is reported
/// as `CancellationError`.
///
/// Each case says what happens to the connection. "Closed" means every later call on the same
/// ``IMAPConnection`` throws ``connectionUnavailable(reason:)``; the caller opens a new connection.
public enum IMAPError: Error, Sendable, Hashable {
  /// The configuration cannot be used, for example plaintext to a host that is not a loopback
  /// address. Nothing was sent.
  case invalidConfiguration(String)
  /// The TCP connection could not be opened (refused, unreachable, name not resolved).
  case connectFailed(String)
  /// The TLS handshake failed, for example because the certificate is not trusted or does not
  /// carry the expected server name or IP address (see ``IMAPConfiguration/TLSOptions``).
  case tlsHandshakeFailed(String)
  /// The TCP connect, the TLS handshake and the greeting did not finish within
  /// ``IMAPConfiguration/connectTimeout``.
  case connectTimeout
  /// The server sent nothing for ``IMAPConfiguration/commandInactivityTimeout`` while a command
  /// was waiting for its response. The connection is closed.
  case inactivityTimeout
  /// The server refused the credentials. The connection stays usable (not authenticated).
  case authenticationFailed(ServerResponse?)
  /// The server offers no sign-in mechanism this client can use for the given credentials.
  /// The connection stays usable.
  case noUsableAuthenticationMechanism(String)
  /// The server answered a command with NO or BAD. The connection stays usable.
  case commandFailed(command: String, response: ServerResponse)
  /// The server sent something that is not valid IMAP or not valid at this point. The connection
  /// is closed.
  case protocolViolation(String)
  /// The connection ended while a command was running or before the greeting: closed by the
  /// server (with its BYE text when it sent one) or by the network. A streamed result that throws
  /// this is incomplete. The connection is closed.
  case connectionClosed(String?)
  /// One response element (an ENVELOPE, a BODYSTRUCTURE or a literal in them) is larger than
  /// ``IMAPConfiguration/maximumResponseSize``. Every result before it was delivered; nothing
  /// after it was. `uid` is the message being read when it is known. The connection is closed.
  case responseTooLarge(limit: Int, uid: UInt32?)
  /// The server's data for one message (in a FETCH response) cannot be used: the parser could
  /// not read the response (for example a BODYSTRUCTURE of thousands of parts, which
  /// swift-nio-imap gives up on), the message's UID or INTERNALDATE is invalid, or the command
  /// ended before all of the message's data arrived. Every result before it was delivered;
  /// nothing after it was. `uid` is the message when it is known. The connection is closed:
  /// after a parser failure the rest of the byte stream cannot be trusted.
  ///
  /// A response the parser cannot read outside a FETCH response is a
  /// ``protocolViolation(_:)``.
  case unreadableMessageData(uid: UInt32?, detail: String)
  /// Another command is still running on this connection (one command at a time). Nothing was
  /// sent; the running command is not affected.
  case commandInProgress
  /// Another task is already waiting for the next element of the same streamed result: a
  /// stream must be read by one task at a time. Nothing was read; the other task's read and the
  /// connection are not affected.
  case streamReadConcurrently
  /// The connection was closed before this call: by ``IMAPConnection/close()``, by
  /// ``IMAPConnection/logout()``, or after an earlier error, timeout, cancellation or a stream
  /// left before its end. `reason` describes what closed it.
  case connectionUnavailable(reason: String)
  /// The call needs a selected mailbox; call ``IMAPConnection/examine(_:)`` first.
  case noMailboxSelected
  /// The call changes the selected mailbox, which is open read-only: it was opened with
  /// ``IMAPConnection/examine(_:)``, or the server answered ``IMAPConnection/select(_:)`` with
  /// `READ-ONLY`. The associated value is the mailbox's path. Nothing was sent.
  case mailboxReadOnly(String)
  /// The requested message does not exist (any more) in the selected mailbox.
  case messageNotFound(uid: UInt32)
  /// The server lacks an extension the call needs (for example CONDSTORE). Nothing was sent.
  case unsupportedByServer(String)
  /// The arguments of a call are invalid, for example an empty or zero UID range. Nothing was
  /// sent.
  case invalidArgument(String)
}

/// A status response from the server: its status, the optional response code and the text.
public struct ServerResponse: Sendable, Hashable, CustomStringConvertible {
  /// The status of a response.
  public enum Status: String, Sendable, Hashable {
    /// `OK`.
    case ok = "OK"
    /// `NO`: the command was understood but failed.
    case no = "NO"
    /// `BAD`: the command was not understood.
    case bad = "BAD"
  }

  /// The status.
  public var status: Status
  /// The response code in brackets, without the brackets (for example `AUTHENTICATIONFAILED`),
  /// if the server sent one.
  public var code: String?
  /// The human-readable text.
  public var text: String

  /// Creates a server response value.
  public init(status: Status, code: String?, text: String) {
    self.status = status
    self.code = code
    self.text = text
  }

  public var description: String {
    [status.rawValue, code.map { "[\($0)]" }, text].compactMap { $0 }.joined(separator: " ")
  }
}

extension IMAPError: CustomStringConvertible {
  public var description: String {
    switch self {
    case .invalidConfiguration(let detail): "invalid IMAP configuration: \(detail)"
    case .connectFailed(let detail): "could not connect: \(detail)"
    case .tlsHandshakeFailed(let detail): "TLS handshake failed: \(detail)"
    case .connectTimeout: "timed out connecting to the server"
    case .inactivityTimeout: "the server did not answer in time"
    case .authenticationFailed(let response):
      "authentication failed" + (response.map { ": \($0)" } ?? "")
    case .noUsableAuthenticationMechanism(let detail):
      "no usable authentication mechanism: \(detail)"
    case .commandFailed(let command, let response): "\(command) failed: \(response)"
    case .protocolViolation(let detail): "IMAP protocol violation: \(detail)"
    case .connectionClosed(let detail):
      "the connection was closed" + (detail.map { ": \($0)" } ?? "")
    case .responseTooLarge(let limit, let uid):
      "a response element exceeded \(limit) bytes" + (uid.map { " (UID \($0))" } ?? "")
    case .unreadableMessageData(let uid, let detail):
      "the server's data for "
        + (uid.map { "UID \($0)" } ?? "a message") + " cannot be read: \(detail)"
    case .commandInProgress: "another command is running on this connection"
    case .streamReadConcurrently: "another task is already reading this stream"
    case .connectionUnavailable(let reason): "the connection is closed: \(reason)"
    case .noMailboxSelected: "no mailbox is selected"
    case .mailboxReadOnly(let path): "the mailbox \(path) is open read-only"
    case .messageNotFound(let uid): "message UID \(uid) does not exist"
    case .unsupportedByServer(let detail): "not supported by the server: \(detail)"
    case .invalidArgument(let detail): "invalid argument: \(detail)"
    }
  }
}
