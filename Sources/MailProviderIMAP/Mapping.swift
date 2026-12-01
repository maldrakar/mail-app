import Foundation
import MailCredentials
import MailIMAP
import MailModel
import MailProvider

/// Pure mappings between the IMAP layer and the provider interface.
enum Mapping {
  /// IMAP's name for the inbox. RFC 9051 makes it case-insensitive (only the mailbox itself,
  /// not its children), so every spelling is normalised to this one.
  static let inbox = "INBOX"

  /// `path` with the inbox spelled `INBOX`, whatever case it came in.
  static func normalizedPath(_ path: String) -> String {
    path.uppercased() == inbox ? inbox : path
  }

  /// The provider's view of a LIST result: paths normalised, the inbox listed once, and every
  /// mailbox's parent derived from its delimiter.
  ///
  /// When two entries normalise to the same path (a server listing both `INBOX` and `Inbox`),
  /// they are merged: the first entry's position, the first role that is not `none`, and
  /// selectable when either is.
  static func mailboxes(_ listed: [IMAPMailbox]) -> [ProviderMailbox] {
    var result: [ProviderMailbox] = []
    var index: [String: Int] = [:]
    for mailbox in listed {
      var descriptor = mailbox.descriptor
      descriptor.path = normalizedPath(descriptor.path)
      if descriptor.path == inbox { descriptor.role = .inbox }
      if let existing = index[descriptor.path] {
        if result[existing].descriptor.role == .none {
          result[existing].descriptor.role = descriptor.role
        }
        result[existing].isSelectable = result[existing].isSelectable || mailbox.isSelectable
        continue
      }
      index[descriptor.path] = result.count
      result.append(
        ProviderMailbox(
          descriptor: descriptor, parentPath: parentPath(descriptor),
          isSelectable: mailbox.isSelectable))
    }
    return result
  }

  /// The path up to the last delimiter, or `nil` for a top-level mailbox.
  static func parentPath(_ descriptor: MailboxDescriptor) -> String? {
    guard let delimiter = descriptor.delimiter, !delimiter.isEmpty,
      let range = descriptor.path.range(of: delimiter, options: .backwards),
      range.lowerBound > descriptor.path.startIndex
    else { return nil }
    return normalizedPath(String(descriptor.path[..<range.lowerBound]))
  }

  /// The status of an EXAMINEd mailbox.
  static func status(_ selected: SelectedMailbox) -> MailboxStatus {
    MailboxStatus(
      path: selected.path, validity: MailboxValidity(uidValidity: selected.uidValidity),
      changeCursor: selected.highestModSequence.map { ChangeCursor(modSequence: $0) },
      messageCount: selected.messageCount, nextUID: selected.uidNext)
  }

  /// What the IMAP layer signs in with, for a stored secret. Passwords and app passwords sign
  /// in the same way; OAuth sends the access token.
  static func credentials(_ secret: AccountSecret, username: String) -> IMAPCredentials {
    switch secret {
    case .password(let password), .appPassword(let password):
      .password(username: username, password: password)
    case .oauth(let tokens):
      .oauth2(username: username, accessToken: tokens.accessToken)
    }
  }

  /// The part of a secret that is sent to the server, to remove from error descriptions.
  static func sentSecret(_ secret: AccountSecret) -> String {
    switch secret {
    case .password(let password), .appPassword(let password): password
    case .oauth(let tokens): tokens.accessToken
    }
  }

  /// The IMAP layer's configuration for an account's incoming server.
  ///
  /// - Throws: ``MailProvider/MailProviderError/Kind/unsupported`` for STARTTLS, which the IMAP
  ///   layer does not offer yet.
  static func configuration(_ server: ServerSettings, options: IMAPProvider.Options) throws
    -> IMAPConfiguration
  {
    let security: IMAPConfiguration.Security
    switch server.security {
    case .tls:
      security = .tls(
        IMAPConfiguration.TLSOptions(
          trustRoots: options.trustRoots, serverName: options.tlsServerName))
    case .startTLS:
      throw MailProviderError(
        .unsupported, "STARTTLS is not supported yet; use implicit TLS (usually port 993)",
        sessionEnded: true)
    case .none:
      // The IMAP layer refuses this for any host but a loopback address.
      security = .plaintextLoopbackOnlyForTesting
    }
    return IMAPConfiguration(
      host: server.host, port: server.port, security: security,
      connectTimeout: options.connectTimeout,
      commandInactivityTimeout: options.commandInactivityTimeout,
      maximumResponseSize: options.maximumResponseSize)
  }

  /// UID ranges to send for `set`: the set itself, or, when it has many ranges, its span (the
  /// caller then drops what it did not ask for), so a command line stays short.
  static func requestRanges(_ set: MessageUIDSet) -> [ClosedRange<UInt32>] {
    guard set.ranges.count > maximumRangesPerCommand, let span = set.span else {
      return set.ranges
    }
    return [span]
  }

  /// The most UID ranges sent in one command (each takes up to 22 bytes; servers accept lines
  /// of at least 8,000 bytes).
  static let maximumRangesPerCommand = 200
}
