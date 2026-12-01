import Foundation
import MailModel

@testable import MailStore

/// Builders shared by the store tests.
enum Fixtures {
  static func account(_ name: String = "Personal") -> Account {
    let server = ServerSettings(
      host: "imap.example.com", port: 993, security: .tls, username: "\(name)@example.com")
    return Account(
      displayName: name,
      emailAddress: "\(name.lowercased())@example.com",
      providerKind: .genericIMAP,
      incoming: server,
      outgoing: ServerSettings(
        host: "smtp.example.com", port: 587, security: .startTLS,
        username: "\(name)@example.com")
    )
  }

  static let baseDate = Date(timeIntervalSince1970: 1_780_000_000)

  static func header(
    uid: UInt32,
    received: Date? = nil,
    flags: MessageFlags = [],
    subject: String? = nil
  ) -> MessageHeader {
    MessageHeader(
      uid: uid,
      messageIDHeader: "<\(uid)@example.com>",
      subject: subject ?? "Message \(uid)",
      from: [EmailAddress(name: "Sender", address: "sender@example.com")],
      to: [EmailAddress(address: "me@example.com")],
      receivedDate: received ?? baseDate.addingTimeInterval(Double(uid) * 60),
      size: 1_024,
      flags: flags
    )
  }

  static func headers(_ uids: ClosedRange<UInt32>, flags: MessageFlags = []) -> [MessageHeader] {
    uids.map { header(uid: $0, flags: flags) }
  }

  /// A fresh in-memory store with one account and the given mailboxes.
  static func store(
    mailboxes: [MailboxDescriptor] = [
      MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox)
    ]
  ) async throws -> (MailDatabase, Account, [Mailbox]) {
    let store = try MailDatabase.inMemory()
    let account = account()
    try await store.createAccount(account)
    let stored = try await store.upsertMailboxes(mailboxes, for: account.id)
    return (store, account, stored)
  }

  static func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appending(
      path: "MailStoreTests-\(UUID().uuidString)", directoryHint: .isDirectory)
  }
}
