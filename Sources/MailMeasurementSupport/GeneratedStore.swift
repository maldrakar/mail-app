import Foundation
import MailModel
import MailStore

/// The generated store the measurements share: `count` messages written through the write sync
/// uses (batches of 500 headers), in two accounts, 60% of them in the first account's inbox and
/// the rest in ten mailboxes of both accounts, headers from ``HeaderFactory`` with a fixed seed,
/// so that every run builds the same store.
public enum GeneratedStore {
  /// The headers sync stores in one write: its default batch size.
  public static let syncBatch = 500

  /// The number of messages: `MAIL_STORE_MEASURE_COUNT` (default 100,000), at least 2,000.
  public static func messageCount(_ environment: [String: String]) -> Int {
    max(environment["MAIL_STORE_MEASURE_COUNT"].flatMap { Int($0) } ?? 100_000, 2_000)
  }

  /// A mailbox of the generated store: its account (by index), path, role and share of the
  /// messages.
  public struct PlannedMailbox: Sendable {
    public var account: Int
    public var path: String
    public var role: MailboxRole
    public var share: Double
  }

  public static let plan = [
    PlannedMailbox(account: 0, path: "INBOX", role: .inbox, share: 0.6),
    PlannedMailbox(account: 0, path: "Archive", role: .archive, share: 0.12),
    PlannedMailbox(account: 1, path: "INBOX", role: .inbox, share: 0.08),
    PlannedMailbox(account: 0, path: "Sent", role: .sent, share: 0.06),
    PlannedMailbox(account: 0, path: "Lists/swift-evolution", role: .none, share: 0.04),
    PlannedMailbox(account: 1, path: "Archive", role: .archive, share: 0.032),
    PlannedMailbox(account: 0, path: "Newsletters", role: .none, share: 0.024),
    PlannedMailbox(account: 1, path: "Sent", role: .sent, share: 0.02),
    PlannedMailbox(account: 0, path: "Trash", role: .trash, share: 0.012),
    PlannedMailbox(account: 1, path: "Receipts", role: .none, share: 0.008),
    PlannedMailbox(account: 1, path: "Junk", role: .junk, share: 0.004),
  ]

  /// What the measurements need of the generated store.
  public struct Layout: Sendable {
    public var accounts: [Account]
    /// The large inbox (the first account's).
    public var inbox: Mailbox
    public var inboxCount: Int
    public var inboxMailboxes: Int
    public var largeAccountMailboxes: Int
    /// The next UID and received date of a new message in the large inbox.
    public var nextUID: UInt32
    public var nextDate: Date
  }

  public static func account(_ name: String) -> Account {
    Account(
      displayName: name,
      emailAddress: "\(name.lowercased())@example.com",
      providerKind: .genericIMAP,
      incoming: ServerSettings(
        host: "imap.example.com", port: 993, security: .tls,
        username: "\(name.lowercased())@example.com"),
      outgoing: ServerSettings(
        host: "smtp.example.com", port: 587, security: .startTLS,
        username: "\(name.lowercased())@example.com"))
  }

  /// The generated store is not what it should be.
  public struct GenerationFailed: Error, CustomStringConvertible {
    public var description: String
  }

  /// Builds the store at `file` through the write sync uses, and closes it. Adds the rate of
  /// the writes (`generate.rate`) and their times (`generate.batch_500`) to `report`.
  public static func generate(count: Int, at file: URL, into report: inout MeasurementReport)
    async throws -> Layout
  {
    let store = try MailDatabase.open(at: file)
    let accounts = [account("Work"), account("Personal")]
    var mailboxes: [[Mailbox]] = []
    for (index, account) in accounts.enumerated() {
      try await store.createAccount(account)
      let descriptors = plan.filter { $0.account == index }.map {
        MailboxDescriptor(path: $0.path, delimiter: "/", role: $0.role)
      }
      mailboxes.append(try await store.upsertMailboxes(descriptors, for: account.id))
    }
    var sizes = plan.map { Int(($0.share * Double(count)).rounded()) }
    sizes[0] = count - sizes.dropFirst().reduce(0, +)

    var factory = HeaderFactory(seed: 2_026)
    var writes: [Duration] = []
    for (planned, size) in zip(plan, sizes) {
      guard let mailbox = mailboxes[planned.account].first(where: { $0.path == planned.path })
      else { throw GenerationFailed(description: "no mailbox \(planned.path) was created") }
      let owner = EmailAddress(address: accounts[planned.account].emailAddress)
      var stored = 0
      while stored < size {
        let headers = (stored..<min(stored + syncBatch, size)).map {
          factory.header(
            uid: UInt32($0 + 1), date: HeaderFactory.date(of: $0, in: size), owner: owner)
        }
        stored += headers.count
        let state = MailboxSyncState(uidValidity: 1, uidNext: UInt32(stored + 1))
        writes.append(
          try await timed {
            try await store.writeMessages(headers, to: mailbox.id, syncState: state)
          }.duration)
      }
    }
    let total = writes.reduce(Duration.zero, +)
    report.value("generate.rate", Double(count) / total.seconds, unit: "per_s")
    report.timing("generate.batch_500", writes)

    let summaries = try await store.mailboxes(of: accounts[0].id)
    guard let inbox = summaries.first(where: { $0.mailbox.role == .inbox }) else {
      throw GenerationFailed(description: "the first account has no inbox")
    }
    let others = try await store.mailboxes(of: accounts[1].id)
    guard inbox.totalCount == sizes[0] else {
      throw GenerationFailed(
        description: "the large inbox holds \(inbox.totalCount) messages, not \(sizes[0])")
    }
    let stored = (summaries + others).map(\.totalCount).reduce(0, +)
    guard stored == count else {
      throw GenerationFailed(description: "the store holds \(stored) messages, not \(count)")
    }
    return Layout(
      accounts: accounts, inbox: inbox.mailbox, inboxCount: sizes[0],
      inboxMailboxes: sizes[0] + sizes[2], largeAccountMailboxes: summaries.count,
      nextUID: UInt32(sizes[0] + 1),
      nextDate: HeaderFactory.end.addingTimeInterval(3_600))
  }
}
