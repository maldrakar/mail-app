import Foundation
import MailEngine
import MailModel
import MailStore

/// The JSON shapes the client prints with `--json`. They are part of its documented interface
/// (docs/cli.md): fields are added, never renamed or removed, within a major version. Keys are
/// sorted; dates are ISO 8601 in UTC.
enum JSONOutput {
  /// A whole document, pretty-printed (one per command run).
  static func document(_ value: some Encodable) -> String {
    encode(value, pretty: true) + "\n"
  }

  /// One line of a stream (JSON lines).
  static func line(_ value: some Encodable) -> String {
    encode(value, pretty: false) + "\n"
  }

  private static func encode(_ value: some Encodable, pretty: Bool) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting =
      pretty
      ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      : [.sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    // Encoding these plain structures cannot fail.
    return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
  }

  // MARK: Shapes

  struct Server: Encodable {
    var host: String
    var port: Int
    var security: String
    var username: String

    init(_ settings: ServerSettings) {
      host = settings.host
      port = settings.port
      security = settings.security.rawValue
      username = settings.username
    }
  }

  struct AccountInfo: Encodable {
    var id: String
    var name: String
    var email: String
    var provider: String
    var incoming: Server
    /// `null` when not set (an account on a server without a preset).
    var outgoing: Server?
    /// How many days of message bodies are kept; `null` when every body is kept.
    var bodyRetentionDays: Int?

    init(_ account: Account) {
      id = account.id.description
      name = account.displayName
      email = account.emailAddress
      provider = account.providerKind.rawValue
      incoming = Server(account.incoming)
      outgoing = account.outgoing.host.isEmpty ? nil : Server(account.outgoing)
      bodyRetentionDays = JSONOutput.retentionDays(account.bodyRetention)
    }

    private enum CodingKeys: String, CodingKey {
      case id, name, email, provider, incoming, outgoing, bodyRetentionDays
    }

    func encode(to encoder: any Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encode(id, forKey: .id)
      try container.encode(name, forKey: .name)
      try container.encode(email, forKey: .email)
      try container.encode(provider, forKey: .provider)
      try container.encode(incoming, forKey: .incoming)
      try container.encode(outgoing, forKey: .outgoing)
      try container.encode(bodyRetentionDays, forKey: .bodyRetentionDays)
    }
  }

  struct ErrorInfo: Encodable {
    var code: String
    var message: String
  }

  struct ErrorDocument: Encodable {
    var error: ErrorInfo
    var exitCode: Int32
  }

  static func error(_ error: CLIError) -> String {
    line(
      ErrorDocument(
        error: ErrorInfo(code: error.code.rawValue, message: error.message.raw),
        exitCode: error.exitStatus))
  }

  struct Address: Encodable {
    var name: String?
    var address: String

    init(_ address: EmailAddress) {
      name = address.name
      self.address = address.address
    }
  }

  /// The names of a message's system flags, in a fixed order.
  static func flagNames(_ flags: MessageFlags) -> [String] {
    var names: [String] = []
    if flags.contains(.seen) { names.append("seen") }
    if flags.contains(.answered) { names.append("answered") }
    if flags.contains(.flagged) { names.append("flagged") }
    if flags.contains(.deleted) { names.append("deleted") }
    if flags.contains(.draft) { names.append("draft") }
    return names
  }
}
