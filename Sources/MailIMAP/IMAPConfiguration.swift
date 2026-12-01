import Foundation

/// How to reach one IMAP server, and the limits the client applies to the connection.
///
/// It holds no credentials: they are passed to ``IMAPConnection/authenticate(_:)`` per call.
public struct IMAPConfiguration: Sendable, Hashable {
  /// The host name or IP address to connect to.
  public var host: String
  /// The TCP port (usually 993 for implicit TLS).
  public var port: Int
  /// How the connection is secured.
  public var security: Security
  /// The longest time allowed for the TCP connect, the TLS handshake and the server's greeting
  /// together: one deadline, taken when ``IMAPConnection/connect(_:)`` starts connecting, which
  /// bytes trickling in do not extend. It does not cover reading the capabilities when the
  /// greeting lacks them (that is a command, bounded by ``commandInactivityTimeout``). Default:
  /// 30 seconds, enough for a TLS handshake over a slow mobile link.
  public var connectTimeout: Duration
  /// The longest time the server may stay silent while a command is waiting for its response.
  ///
  /// It is an inactivity timeout, not a deadline for the whole command: a long fetch that keeps
  /// receiving data never times out, and time spent while the caller is not reading (back-pressure)
  /// does not count. Default: 60 seconds; large servers can take tens of seconds before they start
  /// answering a fetch or search over a cold mailbox.
  public var commandInactivityTimeout: Duration
  /// The largest response element the client holds in memory at once, in bytes.
  ///
  /// This bounds what swift-nio-imap's parser buffers while it waits for the end of one element
  /// of a response: an ENVELOPE, a BODYSTRUCTURE or a string literal inside them. Message bodies
  /// and the References header are streamed and do not count. A response element larger than this
  /// makes the command fail with ``IMAPError/responseTooLarge(limit:uid:)``. (The codec checks
  /// the limit after each network read, so an element up to one read, 64 KiB, larger can pass.)
  ///
  /// Default: 1 MiB. An ENVELOPE with 400 recipients is about 18 KB, so the default fits tens of
  /// thousands of recipients or a MIME tree of thousands of parts, while one connection never holds
  /// more than about this much in its parser. Values below ``minimumResponseSizeLimit`` are raised
  /// to it, because the parser's buffer also holds up to one network read (64 KiB) at a time.
  public var maximumResponseSize: Int

  /// The smallest accepted ``maximumResponseSize``: 128 KiB.
  public static let minimumResponseSizeLimit = 128 * 1024

  /// Creates a configuration with the default limits.
  public init(
    host: String,
    port: Int,
    security: Security,
    connectTimeout: Duration = .seconds(30),
    commandInactivityTimeout: Duration = .seconds(60),
    maximumResponseSize: Int = 1024 * 1024
  ) {
    self.host = host
    self.port = port
    self.security = security
    self.connectTimeout = connectTimeout
    self.commandInactivityTimeout = commandInactivityTimeout
    self.maximumResponseSize = maximumResponseSize
  }

  /// How a connection is secured.
  ///
  /// STARTTLS is not offered yet. It would be a third case here, upgrading the plaintext stream
  /// after the greeting (see `IMAPTransport` for where the TLS handler is installed).
  public enum Security: Sendable, Hashable {
    /// TLS from the first byte (implicit TLS, usually port 993), version 1.2 or later. The
    /// certificate chain and the server's name are always verified; see ``TLSOptions``.
    case tls(TLSOptions)
    /// No encryption at all. Only for test servers: connecting fails with
    /// ``IMAPError/invalidConfiguration(_:)`` unless the host is a loopback address
    /// (`127.0.0.1`, `::1` or `localhost`).
    case plaintextLoopbackOnlyForTesting
  }

  /// Settings for implicit TLS.
  public struct TLSOptions: Sendable, Hashable {
    /// Which certificate authorities are trusted.
    public var trustRoots: TrustRoots
    /// The name the server certificate is verified against. `nil` means the configuration's
    /// host.
    ///
    /// What is verified, besides a certificate chain to one of ``trustRoots``:
    /// - When the name is a DNS name, it is sent in SNI, and the certificate must carry a
    ///   matching DNS name in its subjectAltName: equal ignoring case, or a wildcard `*.` that
    ///   stands for exactly one leftmost label. IP-address entries never satisfy a DNS name, even
    ///   when they equal the address actually connected to.
    /// - When the name is an IP address literal, no SNI is sent, and the certificate must carry
    ///   an IP-address entry equal to the address actually connected to.
    public var serverName: String?

    /// Creates TLS settings. The default trusts the system's certificate authorities.
    public init(trustRoots: TrustRoots = .system, serverName: String? = nil) {
      self.trustRoots = trustRoots
      self.serverName = serverName
    }
  }

  /// The certificate authorities a TLS connection trusts.
  public enum TrustRoots: Sendable, Hashable {
    /// The platform's trust store.
    case system
    /// Only the given certificates, PEM-encoded (one or more `BEGIN CERTIFICATE` blocks), for
    /// example a self-hosted server's own certificate authority or a test server's certificate.
    case pemCertificates(Data)
  }
}

extension IMAPConfiguration {
  /// The configured response size limit, raised to the minimum.
  var effectiveResponseSizeLimit: Int {
    max(maximumResponseSize, Self.minimumResponseSizeLimit)
  }

  /// Throws if the configuration must not be used to connect.
  func validate() throws(IMAPError) {
    guard (1...65_535).contains(port) else {
      throw .invalidConfiguration("port \(port) is out of range")
    }
    guard !host.isEmpty else { throw .invalidConfiguration("the host is empty") }
    if case .plaintextLoopbackOnlyForTesting = security, !Self.isLoopback(host) {
      throw .invalidConfiguration(
        "plaintext is allowed only to a loopback address, not to \(host)")
    }
    guard connectTimeout > .zero, commandInactivityTimeout > .zero else {
      throw .invalidConfiguration("timeouts must be positive")
    }
  }

  static func isLoopback(_ host: String) -> Bool {
    let lowered = host.lowercased()
    if lowered == "localhost" || lowered == "::1" || lowered == "[::1]" { return true }
    let parts = lowered.split(separator: ".", omittingEmptySubsequences: false)
    return parts.count == 4 && parts[0] == "127" && parts.allSatisfy { UInt8($0) != nil }
  }

  static func isIPAddress(_ host: String) -> Bool {
    if host.contains(":") { return true }
    let parts = host.split(separator: ".", omittingEmptySubsequences: false)
    return parts.count == 4 && parts.allSatisfy { UInt8($0) != nil }
  }
}

/// What a client signs in with. Values are used for one call and never stored or logged by this
/// layer.
public enum IMAPCredentials: Sendable {
  /// A user name and a password or app password.
  ///
  /// Sent with `AUTHENTICATE PLAIN` when the server advertises `AUTH=PLAIN`, otherwise with
  /// `LOGIN` (unless the server advertises `LOGINDISABLED`).
  case password(username: String, password: String)
  /// A user name and an OAuth 2.0 access token obtained by the caller.
  ///
  /// Sent with `AUTHENTICATE OAUTHBEARER` (RFC 7628) when the server advertises
  /// `AUTH=OAUTHBEARER`, otherwise with `AUTHENTICATE XOAUTH2` when it advertises `AUTH=XOAUTH2`.
  case oauth2(username: String, accessToken: String)
}

extension IMAPCredentials: CustomStringConvertible, CustomDebugStringConvertible,
  CustomReflectable
{
  /// The kind and user name only; the secret is never printed.
  public var description: String {
    switch self {
    case .password(let username, _): "password credentials for \(username)"
    case .oauth2(let username, _): "OAuth 2.0 credentials for \(username)"
    }
  }

  public var debugDescription: String { description }

  public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .enum) }
}
