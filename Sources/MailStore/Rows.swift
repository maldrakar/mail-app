import Foundation
import GRDB
import MailModel

/// Conversions between model values and database rows. Kept internal so that the model types
/// stay free of database concerns.
enum Rows {
  // MARK: Scalars

  static func millis(_ date: Date) -> Int64 {
    Int64((date.timeIntervalSince1970 * 1000).rounded())
  }

  static func date(millis: Int64) -> Date {
    Date(timeIntervalSince1970: Double(millis) / 1000)
  }

  static func accountID(_ text: String) throws -> AccountID {
    guard let uuid = UUID(uuidString: text) else {
      throw MailStoreError.corruptValue(column: "accountId", value: text)
    }
    return AccountID(rawValue: uuid)
  }

  // MARK: JSON columns

  static func encodeJSON<T: Encodable & Collection>(_ value: T, _ encoder: JSONEncoder) throws
    -> String?
  {
    if value.isEmpty { return nil }
    return String(decoding: try encoder.encode(value), as: UTF8.self)
  }

  static func decodeJSON<T: Decodable & RangeReplaceableCollection>(
    _ text: String?, _ decoder: JSONDecoder
  ) throws -> T {
    guard let text else { return T() }
    return try decoder.decode(T.self, from: Data(text.utf8))
  }

  static func encodeKeywords(_ keywords: Set<String>, _ encoder: JSONEncoder) throws -> String? {
    try encodeJSON(keywords.sorted(), encoder)
  }

  // MARK: Account

  static func accountArguments(_ account: Account) -> StatementArguments {
    let retentionDays: Int?
    switch account.bodyRetention {
    case .days(let days): retentionDays = days
    case .keepEverything: retentionDays = nil
    }
    return [
      account.id.rawValue.uuidString,
      account.displayName,
      account.emailAddress,
      account.providerKind.rawValue,
      account.incoming.host,
      account.incoming.port,
      account.incoming.security.rawValue,
      account.incoming.username,
      account.outgoing.host,
      account.outgoing.port,
      account.outgoing.security.rawValue,
      account.outgoing.username,
      retentionDays,
    ]
  }

  static func account(_ row: Row) throws -> Account {
    let retentionDays: Int? = row["bodyRetentionDays"]
    return Account(
      id: try accountID(row["id"]),
      displayName: row["displayName"],
      emailAddress: row["emailAddress"],
      providerKind: ProviderKind(rawValue: row["providerKind"]),
      incoming: try server(row, prefix: "incoming"),
      outgoing: try server(row, prefix: "outgoing"),
      bodyRetention: retentionDays.map { .days($0) } ?? .keepEverything
    )
  }

  private static func server(_ row: Row, prefix: String) throws -> ServerSettings {
    let securityText: String = row[prefix + "Security"]
    guard let security = ConnectionSecurity(rawValue: securityText) else {
      throw MailStoreError.corruptValue(column: prefix + "Security", value: securityText)
    }
    return ServerSettings(
      host: row[prefix + "Host"],
      port: row[prefix + "Port"],
      security: security,
      username: row[prefix + "Username"]
    )
  }

  // MARK: Mailbox

  static func mailbox(_ row: Row) throws -> Mailbox {
    let roleText: String = row["role"]
    guard let role = MailboxRole(rawValue: roleText) else {
      throw MailStoreError.corruptValue(column: "role", value: roleText)
    }
    return Mailbox(
      id: MailboxID(rawValue: row["id"]),
      accountID: try accountID(row["accountId"]),
      path: row["path"],
      delimiter: row["delimiter"],
      role: role
    )
  }

  static func syncState(_ row: Row) -> MailboxSyncState {
    let uidValidity: Int64? = row["uidValidity"]
    let uidNext: Int64? = row["uidNext"]
    let highestModSeq: Int64? = row["highestModSeq"]
    return MailboxSyncState(
      uidValidity: uidValidity.map { UInt32(truncatingIfNeeded: $0) },
      uidNext: uidNext.map { UInt32(truncatingIfNeeded: $0) },
      highestModSequence: highestModSeq.map { UInt64(bitPattern: $0) },
      progressCursor: row["progressCursor"]
    )
  }

  static func syncStateArguments(_ state: MailboxSyncState) -> StatementArguments {
    [
      state.uidValidity.map { Int64($0) },
      state.uidNext.map { Int64($0) },
      state.highestModSequence.map { Int64(bitPattern: $0) },
      state.progressCursor,
    ]
  }

  // MARK: Message

  /// The columns written for a message header, in the order of ``headerArguments``.
  static let headerColumns = [
    "uid", "messageIdHeader", "inReplyTo", "referencesHeader", "subject",
    "fromAddresses", "toAddresses", "ccAddresses", "bccAddresses", "replyToAddresses",
    "sentDate", "receivedDate", "size",
    "isSeen", "isAnswered", "isFlagged", "isDeleted", "isDraft", "keywords", "bodyStructure",
  ]

  static func headerArguments(_ header: MessageHeader, _ encoder: JSONEncoder) throws
    -> [(any DatabaseValueConvertible)?]
  {
    [
      Int64(header.uid),
      header.messageIDHeader,
      header.inReplyTo,
      try encodeJSON(header.references, encoder),
      header.subject,
      try encodeJSON(header.from, encoder),
      try encodeJSON(header.to, encoder),
      try encodeJSON(header.cc, encoder),
      try encodeJSON(header.bcc, encoder),
      try encodeJSON(header.replyTo, encoder),
      header.sentDate.map(millis),
      millis(header.receivedDate),
      header.size,
      header.flags.contains(.seen),
      header.flags.contains(.answered),
      header.flags.contains(.flagged),
      header.flags.contains(.deleted),
      header.flags.contains(.draft),
      try encodeKeywords(header.keywords, encoder),
      header.bodyStructure,
    ]
  }

  /// The flag columns and the flag each one stores.
  static let flagColumns: [(column: String, flag: MessageFlags)] = [
    ("isSeen", .seen),
    ("isAnswered", .answered),
    ("isFlagged", .flagged),
    ("isDeleted", .deleted),
    ("isDraft", .draft),
  ]

  /// The select list for ``message(_:_:)``: every message column plus the owning account.
  static let messageSelection = "message.*, mailbox.accountId AS accountId"

  static func message(_ row: Row, _ decoder: JSONDecoder) throws -> Message {
    var flags: MessageFlags = []
    for (column, flag) in flagColumns where row[column] as Bool {
      flags.insert(flag)
    }
    let sentDate: Int64? = row["sentDate"]
    let uid = (row["uid"] as Int64?).map { UInt32(truncatingIfNeeded: $0) }
    let keywords: [String] = try decodeJSON(row["keywords"], decoder)
    let header = MessageHeader(
      uid: uid ?? 0,
      messageIDHeader: row["messageIdHeader"],
      inReplyTo: row["inReplyTo"],
      references: try decodeJSON(row["referencesHeader"], decoder),
      subject: row["subject"],
      from: try decodeJSON(row["fromAddresses"], decoder),
      to: try decodeJSON(row["toAddresses"], decoder),
      cc: try decodeJSON(row["ccAddresses"], decoder),
      bcc: try decodeJSON(row["bccAddresses"], decoder),
      replyTo: try decodeJSON(row["replyToAddresses"], decoder),
      sentDate: sentDate.map { date(millis: $0) },
      receivedDate: date(millis: row["receivedDate"]),
      size: row["size"],
      flags: flags,
      keywords: Set(keywords),
      bodyStructure: row["bodyStructure"]
    )
    let bodyStateText: String = row["bodyState"]
    guard let bodyState = BodyState(rawValue: bodyStateText) else {
      throw MailStoreError.corruptValue(column: "bodyState", value: bodyStateText)
    }
    return Message(
      id: MessageID(rawValue: row["id"]),
      accountID: try accountID(row["accountId"]),
      mailboxID: MailboxID(rawValue: row["mailboxId"]),
      uid: uid,
      header: header,
      bodyState: bodyState
    )
  }

  /// The column of a flag a user action can set, or `nil` for a flag no action sets.
  static func actionFlagColumn(_ flag: MessageFlags) -> String? {
    switch flag {
    case .seen: "isSeen"
    case .answered: "isAnswered"
    case .flagged: "isFlagged"
    case .draft: "isDraft"
    default: nil
    }
  }

  /// The flag stored in an action flag column.
  static func actionFlag(column: String) throws -> MessageFlags {
    guard let flag = flagColumns.first(where: { $0.column == column })?.flag,
      actionFlagColumn(flag) != nil
    else { throw MailStoreError.corruptValue(column: "flag", value: column) }
    return flag
  }
}
