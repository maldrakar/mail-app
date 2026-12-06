import Foundation
import GRDB
import MailModel
import Testing

@testable import MailStore

/// Two accounts, each with an inbox, a Sent and an archive, in a store whose outgoing files live
/// in a directory of their own: what the outbox, drafts and Sent copy tests share.
struct SendingWorld: Sendable {
  let store: MailDatabase
  let bodies: BodyStore
  let directory: URL
  let first: Account
  let second: Account
  private let mailboxes: [AccountID: [Mailbox]]

  static let start = Fixtures.baseDate

  static func make() async throws -> SendingWorld {
    let directory = Fixtures.temporaryDirectory()
    let store = try MailDatabase.inMemory()
    let first = Fixtures.account("Personal")
    let second = Fixtures.account("Work")
    var mailboxes: [AccountID: [Mailbox]] = [:]
    for account in [first, second] {
      try await store.createAccount(account)
      mailboxes[account.id] = try await store.upsertMailboxes(
        [
          MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
          MailboxDescriptor(path: "Sent", delimiter: "/", role: .sent),
          MailboxDescriptor(path: "Archive", delimiter: "/", role: .archive),
        ], for: account.id)
    }
    return SendingWorld(
      store: store, bodies: BodyStore(directory: directory, database: store),
      directory: directory, first: first, second: second, mailboxes: mailboxes)
  }

  func remove() {
    try? FileManager.default.removeItem(at: directory)
  }

  func mailbox(_ path: String, of account: Account) throws -> MailboxID {
    try #require(mailboxes[account.id]?.first { $0.path == path }).id
  }

  func sent(_ account: Account) throws -> MailboxID { try mailbox("Sent", of: account) }

  static func message(
    from account: Account, subject: String, bcc: [EmailAddress] = [], kind: DraftKind = .new
  ) -> OutgoingMessage {
    let to = [EmailAddress(name: "Friend", address: "friend@example.org")]
    return OutgoingMessage(
      kind: kind, sender: account.emailAddress,
      recipients: (to + bcc).map(\.address),
      messageIDHeader: "<\(UUID().uuidString)@example.com>", date: start,
      from: [EmailAddress(address: account.emailAddress)], to: to, bcc: bcc, subject: subject,
      references: ["<earlier@example.org>"])
  }

  static func bytes(_ subject: String, bcc: Bool = false) -> Data {
    Data(
      ((bcc ? "Bcc: hidden@example.org\r\n" : "") + "Subject: \(subject)\r\n\r\nHello.\r\n").utf8)
  }

  /// Queues a message written in `account`, with a Sent copy file of its own when `bcc`.
  @discardableResult
  func queue(
    _ account: Account, _ subject: String = "Hello", bcc: Bool = false,
    at date: Date = start, replacing draft: DraftID? = nil
  ) async throws -> OutboxEntryID {
    let message = Self.message(
      from: account, subject: subject,
      bcc: bcc ? [EmailAddress(address: "hidden@example.org")] : [])
    var contents: [BodyStore.OutgoingContent] = [.data(Self.bytes(subject))]
    if bcc { contents.append(.data(Self.bytes(subject, bcc: true))) }
    let store = store
    return try await bodies.storeOutgoingFiles(contents, of: account.id) { files in
      try await store.queueOutgoing(
        message, file: files[0], sentCopyFile: files.count > 1 ? files[1] : nil, of: account.id,
        replacing: draft, at: date)
    }
  }

  /// A new entry of `account` brought to `state` through the transitions.
  @discardableResult
  func entry(
    in state: OutboxState, of account: Account, _ subject: String = "Hello", bcc: Bool = false
  ) async throws -> OutboxEntryID {
    let id = try await queue(account, subject, bcc: bcc)
    let at = Self.start
    switch state {
    case .queued:
      break
    case .waiting:
      try await store.beginAttempt(id, at: at)
      try await store.recordSendFailure(id, Self.temporary, at: at)
    case .sending:
      try await store.beginAttempt(id, at: at)
    case .awaitingAnswer:
      try await store.beginAttempt(id, at: at)
      try await store.markEndOfData(id)
    case .mayHaveBeenSent:
      try await store.beginAttempt(id, at: at)
      try await store.markEndOfData(id)
      try await store.markMayHaveBeenSent(id, at: at)
    case .sentCopyWaiting:
      try await store.beginAttempt(id, at: at)
      try await store.markEndOfData(id)
      try await store.recordSent(id, at: at, copy: .waitForMailbox)
    }
    #expect(try await store.outboxEntry(id)?.state == state)
    return id
  }

  static let temporary = SendFailure(reason: .temporary, message: "451 Try again later")

  /// The outgoing files on disk in an account's directory, by name.
  func filesOnDisk(_ account: Account) -> Set<String> {
    let names =
      (try? FileManager.default.contentsOfDirectory(
        atPath: bodies.accountDirectory(account.id).path)) ?? []
    return Set(
      names.compactMap { name in
        guard case .outgoing(let file) = BodyStore.entry(name) else { return nil }
        return file
      })
  }

  /// Collects every account's unnamed files, then checks that the files on disk are exactly
  /// the ones the rows name: no file without a row, no row without its file.
  func expectNoOrphans(sourceLocation: SourceLocation = #_sourceLocation) async throws {
    for account in [first, second] {
      try await bodies.collectOutgoingFiles(account: account.id)
      #expect(
        filesOnDisk(account) == (try await store.outgoingFileNames(of: account.id)),
        sourceLocation: sourceLocation)
    }
  }

  /// Every row of the tables sending writes, as text: equal snapshots mean nothing changed.
  func snapshot() async throws -> [String] {
    try await store.writer.read { db in
      var lines: [String] = []
      for table in [
        "outboxEntry", "draft", "draftAttachment", "message", "pendingOperation", "sentCopy",
        "accountSending", "undoneAction",
      ] {
        lines += try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY 1").map {
          "\(table) \($0)"
        }
      }
      return lines
    }
  }

  /// The contents of an outgoing file, which must be `account`'s.
  func contents(_ file: OutgoingFile, of account: Account) throws -> Data {
    try #require(file.account == account.id)
    return try Data(contentsOf: bodies.outgoingFileURL(file))
  }

  /// A message of `account` accepted by the server, its Sent copy stored in Sent with its
  /// append queued.
  func sentCopy(of account: Account, _ subject: String) async throws -> MessageID {
    let id = try await entry(in: .awaitingAnswer, of: account, subject)
    return try #require(
      await store.recordSent(id, at: Self.start, copy: .append(to: sent(account))))
  }

  /// The Sent copy whose local message is `message`.
  func sentCopyID(of message: MessageID) async throws -> SentCopyID {
    let id = try await store.writer.read { db in
      try Int64.fetchOne(
        db, sql: "SELECT id FROM sentCopy WHERE messageId = ?", arguments: [message.rawValue])
    }
    return SentCopyID(rawValue: try #require(id))
  }

  /// The append queued for a message.
  func append(of message: MessageID, in account: Account) async throws -> PendingOperation {
    try #require(
      await store.pendingOperations(of: account.id).first {
        $0.kind == .append && $0.messageID == message
      })
  }
}
