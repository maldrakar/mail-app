import Foundation

/// A finished message to send: a file of bytes as it goes on the wire (RFC 5322, line ends CRLF
/// or LF), and what the writer that made it reports about it.
public struct SMTPMessage: Sendable, Hashable {
  /// The file holding the message. It is read in chunks while it is sent, never whole.
  public var file: URL
  /// The message's size in bytes, declared with SIZE and checked against the server's limit
  /// before anything of the message is sent.
  public var byteCount: Int
  /// Whether the message needs SMTPUTF8: its headers carry a non-ASCII address (RFC 6532). An
  /// envelope address that is not ASCII needs it too, whatever this says.
  public var needsSMTPUTF8: Bool
  /// Whether the message holds bytes above 127, so it must be declared `BODY=8BITMIME`.
  public var contains8BitBytes: Bool

  /// Creates a message value.
  public init(file: URL, byteCount: Int, needsSMTPUTF8: Bool, contains8BitBytes: Bool) {
    self.file = file
    self.byteCount = byteCount
    self.needsSMTPUTF8 = needsSMTPUTF8
    self.contains8BitBytes = contains8BitBytes
  }
}

/// Who the message is from and to, on the SMTP level (MAIL FROM and RCPT TO). Bcc recipients are
/// here and nowhere in the message.
public struct SMTPEnvelope: Sendable, Hashable {
  /// The reverse path: the sender's address without angle brackets, or empty for the null path.
  public var sender: String
  /// The recipients' addresses without angle brackets, in the order RCPT is sent; at least one.
  public var recipients: [String]

  /// Creates an envelope.
  public init(sender: String, recipients: [String]) {
    self.sender = sender
    self.recipients = recipients
  }
}

/// A step of an SMTP session, where a failure happened.
public enum SMTPStep: String, Sendable, Hashable, CustomStringConvertible {
  /// Opening the TCP connection, with the TLS handshake for implicit TLS.
  case connect
  /// Waiting for the server's greeting (220).
  case greeting
  /// EHLO (before TLS, or again after STARTTLS).
  case ehlo
  /// STARTTLS and the TLS handshake after it.
  case startTLS
  /// AUTH and its exchange.
  case authentication
  /// Checks against the server's extensions before MAIL (size, SMTPUTF8, 8BITMIME): nothing of
  /// the transaction was sent.
  case preparation
  /// MAIL FROM.
  case mailFrom
  /// RCPT TO.
  case recipient
  /// The DATA command, before the message.
  case data
  /// Sending the message's content, and the caller's moment before the end-of-data terminator.
  case messageContent
  /// The terminator CRLF "." CRLF and the reply to it.
  case endOfData

  public var description: String { rawValue }
}

/// Why a send or a check did not succeed, at which step.
///
/// Nothing in it, including its description, ever holds a credential: replies are the server's
/// text, and commands carrying secrets are never quoted.
public struct SMTPFailure: Error, Sendable, Hashable, CustomStringConvertible {
  /// The step that failed.
  public var step: SMTPStep
  /// What happened.
  public var reason: Reason

  /// Creates a failure value.
  public init(step: SMTPStep, reason: Reason) {
    self.step = step
    self.reason = reason
  }

  /// What happened at the step.
  public enum Reason: Sendable, Hashable {
    /// The server answered the step with a 4xx (``SMTPReply/isTemporaryFailure``, refused for
    /// now) or 5xx reply (``SMTPReply/isPermanentFailure``, refused for good). Not used for AUTH
    /// rejections and recipients, which have their own cases.
    case refused(SMTPReply)
    /// The server rejected the credentials at AUTH: a 535 or 534 reply, or any other 5xx reply
    /// with enhanced code 5.7.8 or 5.7.9. Other 4xx and 5xx replies to AUTH are ``refused(_:)``.
    case authenticationRejected(SMTPReply)
    /// A recipient was refused at RCPT, with a 4xx (for now) or 5xx (for good) reply that is not
    /// the recipient limit. The transaction was abandoned at once (QUIT, no DATA), so nothing was
    /// sent to anyone. `acceptedBefore` recipients had been accepted before it.
    case recipientRefused(address: String, reply: SMTPReply, acceptedBefore: Int)
    /// The server's recipient limit: after at least one accepted recipient, a RCPT was answered
    /// with enhanced code 5.5.3 or 4.5.3 (any 4xx or 5xx code), or with 552 and no enhanced code
    /// (RFC 5321 4.5.3.1.10, RFC 3463); a 552 with another enhanced code (5.2.2, mailbox full)
    /// is ``recipientRefused(address:reply:acceptedBefore:)``, for good. Temporary,
    /// like 452: the message is fine but has more recipients than one transaction takes. The
    /// transaction was abandoned (QUIT, no DATA). `accepted` recipients had been accepted;
    /// `limit` is the first number in the reply's text after the enhanced code, when there is
    /// one (servers name the limit in words, so it is a hint, not a guarantee). The same replies
    /// to the first RCPT are ``recipientRefused(address:reply:acceptedBefore:)``.
    case recipientLimit(accepted: Int, limit: Int?, reply: SMTPReply)
    /// The server's SIZE limit is smaller than the message. Found before MAIL: nothing of the
    /// transaction was sent.
    case messageTooLarge(size: Int, limit: Int)
    /// The server lacks an extension that this configuration, these credentials or this message
    /// need. Found before the step's command was sent.
    case notOffered(SMTPExtensionNeeded)
    /// No answer from the server to the step: the connection could not be made or was lost, TLS
    /// failed, the wait timed out, or the caller cancelled.
    case noAnswer(SMTPConnectionProblem)
    /// The server sent something that is not valid SMTP here: a malformed or over-long reply,
    /// too many lines, a reply nothing asked for, or an unexpected code (for example 250 where
    /// 354 must come). The connection was closed.
    case protocolViolation(String)
    /// The request cannot be sent as given: an invalid configuration, envelope or message file
    /// (for example plaintext to a remote host, no recipient, an address with a line break, a
    /// file that cannot be read). Found before connecting, except a file that fails while it is
    /// read (step ``SMTPStep/messageContent``).
    case invalidRequest(String)
    /// The caller stopped the send: the `beforeEndOfData` closure of
    /// ``SMTPClient/send(_:envelope:credentials:beforeEndOfData:)`` threw (its error's
    /// description is given). Step ``SMTPStep/messageContent``: the whole content had been
    /// handed over, the terminator was not written, and the connection was closed, so the
    /// server cannot have accepted the message.
    case stoppedByCaller(String)
  }

  /// The server's reply that is the failure, when there is one.
  public var reply: SMTPReply? {
    switch reason {
    case .refused(let reply), .authenticationRejected(let reply): reply
    case .recipientRefused(_, let reply, _), .recipientLimit(_, _, let reply): reply
    default: nil
    }
  }

  /// Whether the failure is the server's answer: a 4xx or 5xx reply to the step
  /// (``Reason/refused(_:)``, ``Reason/authenticationRejected(_:)``,
  /// ``Reason/recipientRefused(address:reply:acceptedBefore:)``,
  /// ``Reason/recipientLimit(accepted:limit:reply:)``). `false` for everything else: connection
  /// refused, a name that does not resolve, a TLS failure, a timeout (also before the greeting),
  /// a dropped connection, cancellation, a protocol violation, the client's own refusals (too
  /// large, an extension not offered, an invalid request) and the caller's stop.
  public var serverAnswered: Bool { reply != nil }

  /// Whether trying again later may succeed without anyone changing anything: a 4xx reply (also
  /// for a recipient), the recipient limit, every failure without an answer
  /// (``Reason/noAnswer(_:)``, ``Reason/protocolViolation(_:)``) and the caller's stop
  /// (``Reason/stoppedByCaller(_:)``). `false` for a 5xx reply,
  /// rejected credentials, a message too large, an extension not offered and an invalid request.
  ///
  /// For the outbox (0026): failures without an answer (``Reason/noAnswer(_:)``) and protocol
  /// violations are temporary and are not answers (``serverAnswered`` is `false`), so they never
  /// count toward 0026's bound on answered refusals. A server that always answers wrongly
  /// therefore keeps a message waiting for ever; the caller decides what to show the user (the
  /// failure's step and description say what went wrong each time).
  public var isTemporary: Bool {
    switch reason {
    case .refused(let reply), .recipientRefused(_, let reply, _): reply.isTemporaryFailure
    case .recipientLimit, .noAnswer, .protocolViolation, .stoppedByCaller: true
    case .authenticationRejected, .messageTooLarge, .notOffered, .invalidRequest: false
    }
  }

  public var description: String {
    let what: String =
      switch reason {
      case .refused(let reply): "refused by the server: \(reply)"
      case .authenticationRejected(let reply): "the server rejected the credentials: \(reply)"
      case .recipientRefused(let address, let reply, _):
        "the server refused the recipient \(address): \(reply)"
      case .recipientLimit(let accepted, let limit, let reply):
        "the server's recipient limit was reached after \(accepted) accepted recipients"
          + (limit.map { " (limit \($0))" } ?? "") + ": \(reply)"
      case .messageTooLarge(let size, let limit):
        "the message is \(size) bytes; the server takes at most \(limit)"
      case .notOffered(let needed): "the server does not offer \(needed)"
      case .noAnswer(let problem): "no answer from the server: \(problem)"
      case .protocolViolation(let detail): "SMTP protocol violation: \(detail)"
      case .invalidRequest(let detail): "invalid request: \(detail)"
      case .stoppedByCaller(let detail):
        "the caller stopped the send before the end of data: \(detail)"
      }
    return "\(step): \(what)"
  }
}

/// An extension the server would have to offer.
public enum SMTPExtensionNeeded: Sendable, Hashable, CustomStringConvertible {
  /// STARTTLS, which the configuration requires.
  case startTLS
  /// An AUTH mechanism the client can use with the credentials; `offered` lists what the server
  /// offers (upper case, sorted), empty when it offers AUTH not at all.
  case authentication(offered: [String])
  /// SMTPUTF8, for a message or envelope with a non-ASCII address (RFC 6531).
  case smtpUTF8
  /// 8BITMIME, for a message with 8-bit bytes (RFC 6152).
  case eightBitMIME

  public var description: String {
    switch self {
    case .startTLS: "STARTTLS"
    case .authentication(let offered):
      "an authentication mechanism the client can use (offered: "
        + (offered.isEmpty ? "none" : offered.joined(separator: " ")) + ")"
    case .smtpUTF8: "SMTPUTF8"
    case .eightBitMIME: "8BITMIME"
    }
  }
}

/// Why the server gave no answer.
public enum SMTPConnectionProblem: Sendable, Hashable, CustomStringConvertible {
  /// The TCP connection could not be opened: refused, unreachable, or the name not resolved.
  case connectFailed(String)
  /// The TLS handshake failed (implicit TLS or after STARTTLS), for example an untrusted
  /// certificate or one without the expected name.
  case tlsFailed(String)
  /// The wait timed out: the connect deadline (TCP, TLS, greeting), a reply wait, a chunk of
  /// data the network did not accept, or the wait after the end of data.
  case timedOut
  /// The connection ended: closed by the server or the network.
  case connectionClosed(String?)
  /// The calling task was cancelled; the connection was closed.
  case cancelled

  public var description: String {
    switch self {
    case .connectFailed(let detail): "could not connect: \(detail)"
    case .tlsFailed(let detail): "TLS failed: \(detail)"
    case .timedOut: "timed out"
    case .connectionClosed(let detail):
      "the connection was closed" + (detail.map { ": \($0)" } ?? "")
    case .cancelled: "cancelled"
    }
  }
}

/// What happened to a message.
///
/// The boundary between ``notSent(_:)`` and ``mayHaveBeenAccepted(_:)`` is the end-of-data
/// terminator CRLF "." CRLF. The client always hands it to the channel whole, in one write (the
/// message's last line end is held back for it, or added when the message lacks one). The
/// send becomes "may have been accepted" at the moment the channel handler, on its event loop,
/// writes that buffer: after the caller's `beforeEndOfData` returned, after the client checked
/// that its task was not cancelled, and only if the connection had not already failed (a
/// failure found then writes nothing and stays ``notSent(_:)``). From then on, any failure other than a 4xx or 5xx reply to the terminator —
/// the connection lost, a timeout, cancellation, TLS failing, a malformed or unexpected reply —
/// is ``mayHaveBeenAccepted(_:)``, even if the bytes in fact never left the machine: the choice
/// is conservative, so a message is never sent twice without asking. Every failure before that
/// write is ``notSent(_:)``: the server cannot accept a message without seeing its terminator.
public enum SMTPSendOutcome: Sendable, Hashable {
  /// The server accepted the message for every recipient: a 2xx reply to the end of data, given
  /// here. Whether QUIT then worked does not matter.
  case sent(SMTPReply)
  /// The message was not sent to anyone: the failure happened before the terminator was
  /// written, or the server answered the terminator with 4xx or 5xx.
  case notSent(SMTPFailure)
  /// Unknown: the failure (step ``SMTPStep/endOfData``, reason ``SMTPFailure/Reason/noAnswer(_:)``
  /// or ``SMTPFailure/Reason/protocolViolation(_:)``) came after the terminator may have left
  /// and before a valid reply. The message must not be sent again without asking the user (0026).
  case mayHaveBeenAccepted(SMTPFailure)
}

/// The result of ``SMTPClient/send(_:envelope:credentials:)``.
public struct SMTPSendReport: Sendable, Hashable {
  /// What happened to the message.
  public var outcome: SMTPSendOutcome
  /// What the server offered, after TLS; `nil` when the session did not get that far.
  public var server: SMTPServerInfo?
}

/// What a server offers, as read from its EHLO reply after TLS.
public struct SMTPServerInfo: Sendable, Hashable {
  /// The largest message the server takes, in bytes (SIZE, RFC 1870); `nil` when it announces
  /// no limit (no SIZE, SIZE without a number, or SIZE 0).
  public var sizeLimit: Int?
  /// Whether it offers SMTPUTF8.
  public var supportsSMTPUTF8: Bool
  /// Whether it offers 8BITMIME.
  public var supports8BitMIME: Bool
  /// The AUTH mechanisms it offers, upper case, sorted.
  public var authenticationMechanisms: [String]

  /// Creates a value.
  public init(
    sizeLimit: Int?, supportsSMTPUTF8: Bool, supports8BitMIME: Bool,
    authenticationMechanisms: [String]
  ) {
    self.sizeLimit = sizeLimit
    self.supportsSMTPUTF8 = supportsSMTPUTF8
    self.supports8BitMIME = supports8BitMIME
    self.authenticationMechanisms = authenticationMechanisms
  }
}

/// The extensions from an EHLO reply (RFC 5321 4.1.1.1): every line after the first is a keyword
/// and its parameters.
struct SMTPCapabilities: Sendable, Hashable {
  /// Keywords in upper case, with their parameters.
  var keywords: [String: [String]] = [:]

  init(ehlo reply: SMTPReply) {
    for line in reply.lines.dropFirst() {
      var words = line.split(separator: " ").map(String.init)
      guard !words.isEmpty else { continue }
      var keyword = words.removeFirst().uppercased()
      // Old servers announce "AUTH=PLAIN LOGIN" besides or instead of "AUTH PLAIN LOGIN".
      if keyword.hasPrefix("AUTH=") {
        words.insert(String(keyword.dropFirst(5)), at: 0)
        keyword = "AUTH"
      }
      keywords[keyword, default: []] += words
    }
  }

  func offers(_ keyword: String) -> Bool { keywords[keyword] != nil }

  var startTLS: Bool { offers("STARTTLS") }
  var authMechanisms: Set<String> { Set((keywords["AUTH"] ?? []).map { $0.uppercased() }) }

  var info: SMTPServerInfo {
    let size = keywords["SIZE"]?.first.flatMap { Int($0) }
    return SMTPServerInfo(
      sizeLimit: size.flatMap { $0 > 0 ? $0 : nil }, supportsSMTPUTF8: offers("SMTPUTF8"),
      supports8BitMIME: offers("8BITMIME"), authenticationMechanisms: authMechanisms.sorted())
  }
}
