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

  /// What an action command did (`mark`, `move`, `delete`).
  struct ActionDocument: Encodable {
    /// `markRead`, `markUnread`, `flag`, `unflag`, `move` or `delete`.
    var action: String
    /// The messages' ids, as given (each once).
    var messages: [String]
    /// The operations recorded (or merged into); 0 when there was nothing to change.
    var operations: Int
    /// Whether SIGINT or SIGTERM cut the sending short (what was not sent stays queued).
    var interrupted: Bool
    var accounts: [AccountDelivery]
    /// Why part of the call failed after another part was recorded (a delete in two parts).
    var error: ErrorInfo?
    /// The messages that part concerns, when nothing of it was recorded.
    var notRecorded: [String]?
    /// The messages that part concerns, when its failure may have come after they were
    /// recorded: they may or may not have been.
    var mayBeRecorded: [String]?
  }

  /// What became of an action, or of a send of the queue, in one account.
  struct AccountDelivery: Encodable {
    var account: String
    var email: String
    /// `sent`, `queued` or `leftForSyncingProcess`.
    var result: String
    /// Why the queue waits (with `queued`), when this process tried to send it.
    var error: ErrorInfo?
    /// The actions the server could not apply, undone (with `sent`).
    var undone: [Undone]
    /// With `delete`: the account's messages moved to the Trash, and removed for good.
    var movedToTrash: Int?
    var removedForGood: Int?
  }

  /// An entry of the report of undone actions.
  struct Undone: Encodable {
    /// The entry's identifier.
    var id: Int64
    /// The message's id (its row may be gone, see `reason`).
    var message: String
    /// `markRead`, `markUnread`, `flag`, `unflag`, `setFlags`, `clearFlags`, `move` or
    /// `removeForGood`.
    var action: String
    /// With `move`: the target mailbox's path.
    var to: String?
    /// With `setFlags` and `clearFlags`: the flags.
    var flags: [String]?
    /// `refused`, `failed`, `messageGone`, `mailboxGone`, `mailboxReset` or
    /// `targetMailboxGone`.
    var reason: String
    /// The mailbox the message was in when the action was taken.
    var mailbox: String
    var subject: String?
    var from: [Address]
    /// When the server received the message.
    var date: Date

    init(_ entry: UndoneAction) {
      id = entry.id.rawValue
      message = entry.messageID.description
      reason = entry.reason.rawValue
      mailbox = entry.mailboxPath
      subject = entry.subject
      from = entry.from.map(Address.init)
      date = entry.receivedDate
      switch entry.action {
      case .setFlag(let set, let value) where set == .seen:
        action = value ? "markRead" : "markUnread"
      case .setFlag(let set, let value) where set == .flagged:
        action = value ? "flag" : "unflag"
      case .setFlag(let set, let value):
        action = value ? "setFlags" : "clearFlags"
        flags = flagNames(set)
      case .move(let path):
        action = "move"
        to = path
      case .remove:
        action = "removeForGood"
      }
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
