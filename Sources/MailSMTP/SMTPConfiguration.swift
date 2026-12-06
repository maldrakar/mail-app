import Foundation
import MailTransport

/// How to reach one SMTP submission server, and the limits the client applies to the connection.
///
/// It holds no credentials: they are passed to each call. The timeouts follow RFC 5321 4.5.3.2
/// as a guide, shortened where a person waits for the answer.
public struct SMTPConfiguration: Sendable, Hashable {
  /// The host name or IP address to connect to.
  public var host: String
  /// The TCP port (usually 465 for implicit TLS, 587 for STARTTLS).
  public var port: Int
  /// How the connection is secured.
  public var security: Security
  /// The longest time allowed for the TCP connect, the TLS handshake (implicit TLS) and the
  /// server's greeting together: one deadline taken when connecting starts. Also bounds the TLS
  /// handshake after STARTTLS, counted from the server's 220. Default: 60 seconds.
  public var connectTimeout: Duration
  /// The longest time the server may stay silent while the client waits for the reply to a
  /// command (EHLO, STARTTLS, AUTH, MAIL, RCPT, DATA): an inactivity timeout, so bytes arriving
  /// extend it. Default: 2 minutes (RFC 5321 suggests 2 to 5 minutes).
  public var replyTimeout: Duration
  /// The longest time one chunk of the message may wait for the network to accept it (the server
  /// not reading): a deadline per chunk. Default: 3 minutes (RFC 5321's "data block").
  public var dataBlockTimeout: Duration
  /// The longest time the server may stay silent after the end of the message's data, before its
  /// reply: an inactivity timeout. Default: 10 minutes (RFC 5321's "DATA termination"). A message
  /// whose reply does not come in time "may have been accepted" (``SMTPSendOutcome``).
  public var finalReplyTimeout: Duration
  /// How long the client waits for the reply to QUIT before it closes the connection anyway: a
  /// deadline. Default: 10 seconds. It never changes a result.
  public var quitTimeout: Duration
  /// The longest reply line the client reads, in bytes without its line end; a longer one is a
  /// protocol violation. Default: 4096 (RFC 5321 allows 512; servers send longer texts).
  /// Values below 512 are raised to 512.
  public var maximumReplyLineLength: Int
  /// The most lines one reply may have; more is a protocol violation. Default: 128 (an EHLO
  /// reply has about 15). Values below 16 are raised to 16.
  public var maximumReplyLines: Int

  /// Creates a configuration with the default limits.
  public init(
    host: String,
    port: Int,
    security: Security,
    connectTimeout: Duration = .seconds(60),
    replyTimeout: Duration = .seconds(120),
    dataBlockTimeout: Duration = .seconds(180),
    finalReplyTimeout: Duration = .seconds(600),
    quitTimeout: Duration = .seconds(10),
    maximumReplyLineLength: Int = 4096,
    maximumReplyLines: Int = 128
  ) {
    self.host = host
    self.port = port
    self.security = security
    self.connectTimeout = connectTimeout
    self.replyTimeout = replyTimeout
    self.dataBlockTimeout = dataBlockTimeout
    self.finalReplyTimeout = finalReplyTimeout
    self.quitTimeout = quitTimeout
    self.maximumReplyLineLength = maximumReplyLineLength
    self.maximumReplyLines = maximumReplyLines
  }

  /// How a connection is secured. TLS is version 1.2 or later; the certificate chain and the
  /// server's name are always verified (see ``MailTransport/TLSOptions``).
  public enum Security: Sendable, Hashable {
    /// TLS from the first byte (implicit TLS, usually port 465).
    case tls(TLSOptions)
    /// Plaintext until STARTTLS (RFC 3207), usually port 587. Never downgraded: a server that
    /// does not offer STARTTLS, refuses it or fails the handshake ends the session, with nothing
    /// sent in clear beyond EHLO and STARTTLS (no AUTH, no QUIT, no message).
    case startTLS(TLSOptions)
    /// No encryption at all. Only for test servers: refused unless the host is a loopback
    /// address (`127.0.0.1`, `::1` or `localhost`).
    case plaintextLoopbackOnlyForTesting
  }

  /// Settings for TLS: the shared transport's ``MailTransport/TLSOptions``.
  public typealias TLSOptions = MailTransport.TLSOptions

  /// The certificate authorities TLS trusts: the shared transport's ``MailTransport/TrustRoots``.
  public typealias TrustRoots = MailTransport.TrustRoots
}

extension SMTPConfiguration {
  var effectiveLineLength: Int { max(maximumReplyLineLength, 512) }
  var effectiveLines: Int { max(maximumReplyLines, 16) }

  /// `nil` when the configuration can be used, else what is wrong.
  func problem() -> String? {
    guard (1...65_535).contains(port) else { return "port \(port) is out of range" }
    guard !host.isEmpty else { return "the host is empty" }
    if case .plaintextLoopbackOnlyForTesting = security, !HostAddress.isLoopback(host) {
      return "plaintext is allowed only to a loopback address, not to \(host)"
    }
    let timeouts = [connectTimeout, replyTimeout, dataBlockTimeout, finalReplyTimeout, quitTimeout]
    guard timeouts.allSatisfy({ $0 > .zero }) else { return "timeouts must be positive" }
    return nil
  }

  /// The TLS options of the configuration, `nil` for plaintext.
  var tlsOptions: TLSOptions? {
    switch security {
    case .tls(let options), .startTLS(let options): options
    case .plaintextLoopbackOnlyForTesting: nil
    }
  }
}

/// What the client signs in with. Values are used for one call and never stored, logged or put
/// into an error or a description by this module.
public struct SMTPCredentials: Sendable {
  enum Secret: Sendable {
    case password(username: String, password: String)
    /// Stage 5: XOAUTH2 is written and tested but nothing public creates these yet.
    case oauth2(username: String, accessToken: String)
  }

  let secret: Secret

  /// A user name and a password or app password, sent with AUTH PLAIN when the server offers it
  /// after TLS, else with AUTH LOGIN.
  public static func password(username: String, password: String) -> SMTPCredentials {
    SMTPCredentials(secret: .password(username: username, password: password))
  }

  /// A user name and an OAuth 2.0 access token, sent with AUTH XOAUTH2. Not public until
  /// stage 5 wires OAuth sign-in.
  static func oauth2(username: String, accessToken: String) -> SMTPCredentials {
    SMTPCredentials(secret: .oauth2(username: username, accessToken: accessToken))
  }
}

extension SMTPCredentials: CustomStringConvertible, CustomDebugStringConvertible,
  CustomReflectable
{
  /// The kind and user name only; the secret is never printed.
  public var description: String {
    switch secret {
    case .password(let username, _): "password credentials for \(username)"
    case .oauth2(let username, _): "OAuth 2.0 credentials for \(username)"
    }
  }

  public var debugDescription: String { description }

  public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}
