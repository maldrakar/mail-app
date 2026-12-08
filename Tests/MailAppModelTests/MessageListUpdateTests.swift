import Dispatch
import Foundation
import MailModel
import Observation
import Synchronization
import Testing

@testable import MailAppModel
@testable import MailStore

/// A message list with several pages follows the store's writes: a write runs the query of
/// each page it can change and no other, and the list then shows what the store holds. On an
/// in-memory store, whose fetches run one after another on one queue: once the store handed a
/// write to its observations and ran a read after them, every fetch the write caused has run,
/// so the test counts them without waiting for time.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct MessageListUpdateTests {
  static let base = Date(timeIntervalSince1970: 1_780_000_000)

  /// Message `uid`, received `minute` minutes after ``base``.
  static func header(_ uid: UInt32, minute: Double, subject: String? = nil) -> MessageHeader {
    MessageHeader(
      uid: uid, messageIDHeader: "<\(uid).\(minute)@example.test>",
      subject: subject ?? "Message \(uid)",
      from: [EmailAddress(name: "Sender", address: "sender@example.test")],
      to: [EmailAddress(address: "me@example.test")],
      receivedDate: base.addingTimeInterval(minute * 60), size: 1_024)
  }

  static func account(_ name: String) -> Account {
    Account(
      displayName: name,
      emailAddress: "\(name.lowercased())@example.test",
      providerKind: .genericIMAP,
      incoming: ServerSettings(
        host: "imap.example.test", port: 993, security: .tls,
        username: "\(name.lowercased())@example.test"),
      outgoing: ServerSettings(
        host: "smtp.example.test", port: 587, security: .startTLS,
        username: "\(name.lowercased())@example.test"))
  }

  /// An in-memory store with an account and its inbox and archive.
  @MainActor
  struct World {
    var store: MailDatabase
    var account: Account
    var inbox: Mailbox
    var archive: Mailbox
    let fetches = FetchLog()

    /// A world in `store`, in memory by default.
    static func make(store: MailDatabase? = nil) async throws -> World {
      let store = try store ?? MailDatabase.inMemory()
      let world = try await World(store: store, adding: "Alice")
      let fetches = world.fetches
      store.fetchTestHook.withLock { hook in
        hook = { value in
          if let page = value as? MessagePage { fetches.append(page) }
        }
      }
      return world
    }

    /// Another account in the same store.
    init(store: MailDatabase, adding name: String) async throws {
      self.store = store
      account = MessageListUpdateTests.account(name)
      try await store.createAccount(account)
      let mailboxes = try await store.upsertMailboxes(
        [
          MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
          MailboxDescriptor(path: "Archive", delimiter: "/", role: .archive),
        ], for: account.id)
      inbox = try #require(mailboxes.first { $0.path == "INBOX" })
      archive = try #require(mailboxes.first { $0.path == "Archive" })
    }

    func write(_ headers: [MessageHeader], to mailbox: Mailbox) async throws {
      try await store.writeMessages(
        headers, to: mailbox.id, syncState: MailboxSyncState(uidValidity: 1))
    }

    /// Returns once every fetch the writes made so far caused has run.
    func settle() async {
      await store.observations.handedOver()
      await withCheckedContinuation { continuation in
        store.observations.read { _ in continuation.resume() }
      }
    }

    /// A list of `mailbox` with `pages` pages of `pageSize` loaded, once every fetch has run;
    /// the fetches counted start after it.
    func openList(_ mailbox: Mailbox, pages: Int, pageSize: Int = 5) async -> MessageList {
      let list = MessageList(database: store, mailbox: mailbox, pageSize: pageSize)
      await until { !list.isLoading }
      for _ in 1..<pages {
        list.loadMore()
        await until { !list.isLoadingMore }
      }
      await settle()
      _ = fetches.take()
      return list
    }
  }

  /// The values of every fetch of a message page.
  final class FetchLog: Sendable {
    private let values = Mutex<[MessagePage]>([])

    func append(_ page: MessagePage) { values.withLock { $0.append(page) } }

    /// The values fetched since the last call.
    func take() -> [MessagePage] {
      values.withLock { values in
        defer { values = [] }
        return values
      }
    }
  }

  /// How many fetches since the last count read each of `pages` (given by the messages they
  /// held), and how many read none of them.
  static func counts(_ fetches: [MessagePage], pages: [[Message]]) -> (pages: [Int], other: Int) {
    var counts = Array(repeating: 0, count: pages.count)
    var other = 0
    let ids = pages.map { Set($0.map(\.id)) }
    for fetched in fetches {
      if let index = ids.firstIndex(where: { !$0.isDisjoint(with: fetched.messages.map(\.id)) }) {
        counts[index] += 1
      } else {
        other += 1
      }
    }
    return (counts, other)
  }

  /// The pages of a list just loaded, each `pageSize` messages.
  static func pages(_ list: MessageList, pageSize: Int = 5) -> [[Message]] {
    stride(from: 0, to: list.messages.count, by: pageSize).map {
      Array(list.messages[$0..<min($0 + pageSize, list.messages.count)])
    }
  }

  /// A seeded random generator (SplitMix64), so that each run makes the same writes.
  struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
      state &+= 0x9E37_79B9_7F4A_7C15
      var value = state
      value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
      value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
      return value ^ (value >> 31)
    }
  }

  static func subjects(_ list: MessageList) -> [String] {
    list.messages.map { $0.header.subject ?? "" }
  }

  /// Returns once `list` shows what the store holds in `mailbox` from its top down to `end`
  /// (included; everything for `nil`), and says whether it holds older messages; then checks it
  /// still does once every fetch has run.
  func expectShowsStore(
    _ world: World, _ list: MessageList, _ mailbox: Mailbox, downTo end: MessageList.Key?,
    sourceLocation: SourceLocation = #_sourceLocation
  ) async throws {
    let all = try await world.store.messages(in: mailbox.id, limit: 100_000).messages
    let expected = all.filter { message in end.map { MessageList.Key(message) >= $0 } ?? true }
    let more = all.count > expected.count
    await until(sourceLocation: sourceLocation) {
      list.messages == expected && list.hasMore == more
    }
    await world.settle()
    await until(sourceLocation: sourceLocation) {
      list.messages == expected && list.hasMore == more
    }
    #expect(list.messages == expected, sourceLocation: sourceLocation)
    #expect(list.hasMore == more, sourceLocation: sourceLocation)
  }

  // MARK: Which pages fetch

  @Test func aWriteRunsTheQueryOfThePageItChangesOnly() async throws {
    let world = try await World.make()
    // Messages 1 to 20, ten minutes apart; three pages of five loaded (20 to 6), more below.
    try await world.write(
      (1...20).map { Self.header($0, minute: Double($0) * 10) }, to: world.inbox)
    let list = await world.openList(world.inbox, pages: 3)
    let pages = Self.pages(list)
    #expect(Self.subjects(list) == (6...20).reversed().map { "Message \($0)" })

    // New mail at the top: only the first page's query runs.
    try await world.write([Self.header(21, minute: 215)], to: world.inbox)
    await until { list.messages.first?.header.subject == "Message 21" }
    await world.settle()
    var counts = Self.counts(world.fetches.take(), pages: pages)
    #expect(counts.pages[0] >= 1)
    #expect(counts.pages[1...] == [0, 0])
    #expect(counts.other == 0)
    #expect(Self.subjects(list) == (6...21).reversed().map { "Message \($0)" })
    #expect(list.hasMore)

    // A flag of a message of the middle page: only that page's query runs, once.
    try await world.store.applyFlagChanges(
      [FlagChange(uids: [13], operation: .add, flags: .seen)], in: world.inbox.id)
    let thirteen = try #require(pages[1].first { $0.uid == 13 }?.id)
    await until { list.message(thirteen).map { !MessageList.isUnread($0) } == true }
    await world.settle()
    counts = Self.counts(world.fetches.take(), pages: pages)
    #expect(counts.pages == [0, 1, 0])
    #expect(counts.other == 0)
    #expect(Self.subjects(list) == (6...21).reversed().map { "Message \($0)" })

    // A message stored below the last page changes nothing the list shows: no query runs.
    try await world.write([Self.header(22, minute: 5)], to: world.inbox)
    await world.settle()
    counts = Self.counts(world.fetches.take(), pages: pages)
    #expect(counts.pages == [0, 0, 0])
    #expect(counts.other == 0)
    #expect(list.hasMore)
  }

  /// A write the store cannot describe row by row (more rows than it notes), or a write to
  /// another table the pages read (the mailboxes), runs every page's query, as before.
  @Test func aLargeWriteOrAMailboxWriteRunsEveryPagesQuery() async throws {
    let world = try await World.make()
    try await world.write(
      (1...20).map { Self.header($0, minute: Double($0) * 10) }, to: world.inbox)
    let list = await world.openList(world.inbox, pages: 3)
    let pages = Self.pages(list)
    let end = MessageList.Key(try #require(list.messages.last))

    // One message in the middle page's range and the rest older than the list.
    let many = StoreObservations.describedMessageRows + 1
    var headers = [Self.header(1_000, minute: 125)]
    headers += (0..<many).map { Self.header(2_000 + UInt32($0), minute: -Double($0) - 1) }
    try await world.write(headers, to: world.inbox)
    try await expectShowsStore(world, list, world.inbox, downTo: end)
    #expect(list.messages.contains { $0.uid == 1_000 })
    var counts = Self.counts(world.fetches.take(), pages: pages)
    #expect(counts.pages.allSatisfy { $0 >= 1 }, "\(counts)")

    // A new mailbox: every page's query reads the mailboxes too.
    try await world.store.upsertMailboxes(
      [
        MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
        MailboxDescriptor(path: "Archive", delimiter: "/", role: .archive),
        MailboxDescriptor(path: "Receipts", delimiter: "/", role: .none),
      ], for: world.account.id)
    await world.settle()
    counts = Self.counts(world.fetches.take(), pages: pages)
    #expect(counts.pages.allSatisfy { $0 >= 1 }, "\(counts)")
    try await expectShowsStore(world, list, world.inbox, downTo: end)
  }

  /// The sidebar's mailboxes of one account, received on the main actor.
  @MainActor
  @Observable
  final class Sidebar {
    private(set) var summaries: [MailboxSummary]?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(store: MailDatabase, account: AccountID) {
      let values = store.observeMailboxes(of: account)
      task = Task { [weak self] in
        do {
          for try await summaries in values { self?.summaries = summaries }
        } catch {}
      }
    }

    func stop() { task?.cancel() }
  }

  /// Every sync pass lists the account's mailboxes again: a listing that changes nothing runs
  /// no page's query and no sidebar's; a new mailbox, or a changed role or delimiter, runs
  /// every page's query and the sidebar's, and the sidebar shows the change.
  @Test func anUnchangedMailboxListingRunsNoQuery() async throws {
    let world = try await World.make()
    let sidebarFetches = Mutex(0)
    let fetches = world.fetches
    world.store.fetchTestHook.withLock { hook in
      hook = { value in
        if let page = value as? MessagePage { fetches.append(page) }
        if value is [MailboxSummary] { sidebarFetches.withLock { $0 += 1 } }
      }
    }
    try await world.write(
      (1...20).map { Self.header($0, minute: Double($0) * 10) }, to: world.inbox)
    let sidebar = Sidebar(store: world.store, account: world.account.id)
    defer { sidebar.stop() }
    let list = await world.openList(world.inbox, pages: 3)
    await until { sidebar.summaries?.first { $0.mailbox.path == "INBOX" }?.totalCount == 20 }
    await world.settle()
    _ = world.fetches.take()
    sidebarFetches.withLock { $0 = 0 }
    let pages = Self.pages(list)
    let end = MessageList.Key(try #require(list.messages.last))

    var listing = [
      MailboxDescriptor(path: "INBOX", delimiter: "/", role: .inbox),
      MailboxDescriptor(path: "Archive", delimiter: "/", role: .archive),
    ]
    /// Lists `listing` again and returns how many page and sidebar queries ran.
    func relist() async throws -> (pages: [Int], other: Int, sidebar: Int) {
      try await world.store.upsertMailboxes(listing, for: world.account.id)
      await world.settle()
      let counts = Self.counts(world.fetches.take(), pages: pages)
      let sidebar = sidebarFetches.withLock { count in
        defer { count = 0 }
        return count
      }
      return (counts.pages, counts.other, sidebar)
    }

    // The same listing, twice: nothing is written, nothing fetches.
    for _ in 1...2 {
      let counts = try await relist()
      #expect(counts.pages == [0, 0, 0], "\(counts)")
      #expect(counts.other == 0, "\(counts)")
      #expect(counts.sidebar == 0, "\(counts)")
    }

    // A changed role, a changed delimiter, a new mailbox: every page and the sidebar fetch.
    listing[1] = MailboxDescriptor(path: "Archive", delimiter: "/", role: .trash)
    var counts = try await relist()
    #expect(counts.pages.allSatisfy { $0 >= 1 }, "\(counts)")
    #expect(counts.sidebar >= 1, "\(counts)")
    await until {
      sidebar.summaries?.first { $0.mailbox.path == "Archive" }?.mailbox.role == .trash
    }

    listing[1] = MailboxDescriptor(path: "Archive", delimiter: ".", role: .trash)
    counts = try await relist()
    #expect(counts.pages.allSatisfy { $0 >= 1 }, "\(counts)")
    #expect(counts.sidebar >= 1, "\(counts)")
    await until {
      sidebar.summaries?.first { $0.mailbox.path == "Archive" }?.mailbox.delimiter == "."
    }

    listing.append(MailboxDescriptor(path: "Receipts", delimiter: "/", role: .none))
    counts = try await relist()
    #expect(counts.pages.allSatisfy { $0 >= 1 }, "\(counts)")
    #expect(counts.sidebar >= 1, "\(counts)")
    await until { sidebar.summaries?.map(\.mailbox.path) == ["Archive", "INBOX", "Receipts"] }

    try await expectShowsStore(world, list, world.inbox, downTo: end)
  }

  @Test func listsOfOtherMailboxesAndAccountsDoNotFetch() async throws {
    let world = try await World.make()
    let other = try await World(store: world.store, adding: "Bob")
    try await world.write(
      (1...20).map { Self.header($0, minute: Double($0) * 10) }, to: world.inbox)
    try await world.write(
      (1...8).map { Self.header($0, minute: Double($0) * 10) }, to: world.archive)
    try await other.write(
      (1...12).map { Self.header($0, minute: Double($0) * 10) }, to: other.inbox)
    let inbox = await world.openList(world.inbox, pages: 3)
    let archive = await world.openList(world.archive, pages: 1)
    let otherInbox = await world.openList(other.inbox, pages: 2)
    let inboxPages = Self.pages(inbox)
    let archivePages = Self.pages(archive)
    let otherPages = Self.pages(otherInbox)
    let all = inboxPages + archivePages + otherPages

    // New mail in the other account's inbox: only its first page's query runs.
    try await other.write([Self.header(13, minute: 500)], to: other.inbox)
    await until { otherInbox.messages.first?.uid == 13 }
    await world.settle()
    var counts = Self.counts(world.fetches.take(), pages: all)
    #expect(counts.pages[0..<4].allSatisfy { $0 == 0 }, "\(counts)")
    #expect(counts.pages[4] >= 1)
    #expect(counts.pages[5] == 0)
    #expect(counts.other == 0)

    // A flag in the first account's archive: only the archive's page.
    try await world.store.applyFlagChanges(
      [FlagChange(uids: [8], operation: .add, flags: .flagged)], in: world.archive.id)
    await until { archive.messages.first.map(MessageList.isFlagged) == true }
    await world.settle()
    counts = Self.counts(world.fetches.take(), pages: all)
    #expect(counts.pages == [0, 0, 0, 1, 0, 0], "\(counts)")
    #expect(counts.other == 0)
  }

  // MARK: What the list shows

  /// Every kind of write that touches a page, one after another, and the list shows the store
  /// each time: the last page's range ends at the message it ended at when loaded.
  @Test func theListShowsEveryWriteToItsPages() async throws {
    let world = try await World.make()
    try await world.write(
      (1...20).map { Self.header($0, minute: Double($0) * 10) }, to: world.inbox)
    // Archived mail dated inside the inbox list's pages.
    try await world.write(
      [Self.header(1, minute: 125), Self.header(2, minute: 75), Self.header(3, minute: 35)],
      to: world.archive)
    let list = await world.openList(world.inbox, pages: 3)
    let archiveList = await world.openList(world.archive, pages: 1)
    let end = MessageList.Key(try #require(list.messages.last))
    #expect(list.messages.last?.uid == 6)
    let selected = try #require(list.messages.first { $0.uid == 9 }?.id)
    list.selection = selected
    func expectShown(_ sourceLocation: SourceLocation = #_sourceLocation) async throws {
      try await expectShowsStore(
        world, list, world.inbox, downTo: end, sourceLocation: sourceLocation)
      try await expectShowsStore(
        world, archiveList, world.archive, downTo: nil, sourceLocation: sourceLocation)
    }

    // New mail at the top, then dated inside the middle page, then below the last page.
    try await world.write([Self.header(21, minute: 215)], to: world.inbox)
    try await expectShown()
    try await world.write([Self.header(22, minute: 125)], to: world.inbox)
    try await expectShown()
    #expect(list.messages.contains { $0.uid == 22 })
    try await world.write([Self.header(23, minute: 5)], to: world.inbox)
    try await expectShown()
    #expect(!list.messages.contains { $0.uid == 23 })

    // A flag.
    try await world.store.applyFlagChanges(
      [FlagChange(uids: [8], operation: .add, flags: .flagged)], in: world.inbox.id)
    try await expectShown()
    #expect(list.messages.first { $0.uid == 8 }.map(MessageList.isFlagged) == true)

    // A message shown removed on the server.
    try await world.store.removeMessages(uids: [18], in: world.inbox.id)
    try await expectShown()
    #expect(!list.messages.contains { $0.uid == 18 })

    // The older messages removed but one, then that one: nothing older is left.
    try await world.store.removeMessages(uids: [1, 2, 3, 4, 5], in: world.inbox.id)
    try await expectShown()
    #expect(list.hasMore)
    try await world.store.removeMessages(uids: [23], in: world.inbox.id)
    try await expectShown()
    #expect(!list.hasMore)
    // And a message stored older again.
    try await world.write([Self.header(24, minute: 3)], to: world.inbox)
    try await expectShown()
    #expect(list.hasMore)

    // A message whose received date changes: from the first page to the last one's range,
    // then back up to the middle one's.
    try await world.write([Self.header(19, minute: 95)], to: world.inbox)
    try await expectShown()
    #expect(Self.subjects(list).firstIndex(of: "Message 19") == 11)
    try await world.write([Self.header(19, minute: 145)], to: world.inbox)
    try await expectShown()

    // A message moved by the user to the archive, and one moved from the archive here.
    let moved = try #require(list.messages.first { $0.uid == 12 }?.id)
    try await world.store.record(.move(to: world.archive.id), on: [moved])
    try await expectShown()
    #expect(!list.messages.contains { $0.id == moved })
    #expect(archiveList.messages.contains { $0.id == moved })
    let archived = try #require(archiveList.messages.first { $0.header.subject == "Message 2" }?.id)
    try await world.store.record(.move(to: world.inbox.id), on: [archived])
    try await expectShown()
    #expect(list.messages.contains { $0.id == archived })

    // A message removed for good by the user, then the selection is still the same message.
    let removed = try #require(list.messages.first { $0.uid == 16 }?.id)
    try await world.store.record(.remove, on: [removed])
    try await expectShown()
    #expect(!list.messages.contains { $0.id == removed })
    #expect(list.selection == selected)
  }

  /// A write committed while a page's fetch is under way (held here once it read, before its
  /// value is handed over) is compared with the rows of that fetch's value, and fetched after
  /// it.
  @Test func aWriteDuringThePagesFetchIsFetchedAfterIt() async throws {
    let directory = TemporaryDirectory()
    defer { directory.remove() }
    let world = try await World.make(
      store: try MailDatabase.open(at: directory.url.appending(path: "mail.sqlite")))
    try await world.write(
      (1...20).map { Self.header($0, minute: Double($0) * 10) }, to: world.inbox)
    let list = await world.openList(world.inbox, pages: 3)
    let (held, holding) = AsyncStream<Void>.makeStream()
    let release = DispatchSemaphore(value: 0)
    let first = Mutex(true)
    // Held on a reader's thread, never on one of Swift's tasks.
    world.store.observationTestHook.withLock { hook in
      hook = { event in
        guard case .delivering(let value as MessagePage) = event,
          value.messages.contains(where: { $0.uid == 13 && $0.header.flags.contains(.seen) }),
          first.withLock({ first in
            defer { first = false }
            return first
          })
        else { return }
        holding.yield()
        release.wait()
      }
    }
    defer { world.store.observationTestHook.withLock { $0 = nil } }

    try await world.store.applyFlagChanges(
      [FlagChange(uids: [13], operation: .add, flags: .seen)], in: world.inbox.id)
    var holds = held.makeAsyncIterator()
    _ = await holds.next()
    // The middle page's fetch read before this write, which changes a row it read too.
    try await world.store.applyFlagChanges(
      [FlagChange(uids: [12], operation: .add, flags: .flagged)], in: world.inbox.id)
    await world.store.observations.handedOver()
    release.signal()
    await until {
      list.messages.contains { $0.uid == 12 && MessageList.isFlagged($0) }
        && list.messages.contains { $0.uid == 13 && !MessageList.isUnread($0) }
    }
    try await expectShowsStore(world, list, world.inbox, downTo: MessageList.Key(list.messages[14]))
  }

  /// Writes of every kind back to back, in a store opened from a file (whose fetches run on
  /// several readers, while the next writes commit): once they are all done, the list shows
  /// the store.
  @Test(arguments: [1, 2, 3] as [UInt64])
  func writesBackToBackLeaveTheListShowingTheStore(seed: UInt64) async throws {
    let directory = TemporaryDirectory()
    defer { directory.remove() }
    let world = try await World.make(
      store: try MailDatabase.open(at: directory.url.appending(path: "mail.sqlite")))
    try await world.write(
      (1...60).map { Self.header($0, minute: Double($0) * 10) }, to: world.inbox)
    let list = await world.openList(world.inbox, pages: 6)
    let end = MessageList.Key(try #require(list.messages.last))
    #expect(list.messages.count == 30)
    var random = SplitMix(seed: seed)
    var uids = Array(UInt32(1)...60)
    var next: UInt32 = 61
    for _ in 0..<200 {
      let uid = uids[Int(random.next() % UInt64(uids.count))]
      let minute = Double(random.next() % 700)
      switch random.next() % 6 {
      case 0:
        try await world.write([Self.header(next, minute: minute)], to: world.inbox)
        uids.append(next)
        next += 1
      case 1:
        try await world.store.applyFlagChanges(
          [
            FlagChange(
              uids: [uid], operation: random.next() % 2 == 0 ? .add : .remove, flags: .seen)
          ],
          in: world.inbox.id)
      case 2:
        try await world.store.removeMessages(uids: [uid], in: world.inbox.id)
        uids.removeAll { $0 == uid }
      case 3:
        // Its received date changes.
        try await world.write([Self.header(uid, minute: minute)], to: world.inbox)
      case 4:
        // Moved by the user to the archive (it keeps no UID in the inbox).
        if let message = try await world.store.messages(in: world.inbox.id, limit: 1_000).messages
          .first(where: { $0.uid == uid })
        {
          try await world.store.record(.move(to: world.archive.id), on: [message.id])
          uids.removeAll { $0 == uid }
        }
      default:
        // Moved back from the archive.
        if let message = try await world.store.messages(in: world.archive.id, limit: 1).messages
          .first
        {
          try await world.store.record(.move(to: world.inbox.id), on: [message.id])
        }
      }
      if uids.isEmpty {
        try await world.write([Self.header(next, minute: minute)], to: world.inbox)
        uids.append(next)
        next += 1
      }
    }
    try await expectShowsStore(world, list, world.inbox, downTo: end)
  }

  // MARK: Growing the first page

  /// A batch of 1,000 new messages above an open first page (stored as sync stores them, two
  /// writes of 500): the page's query starts again once, for its whole range, and every message
  /// it showed stays in the list meanwhile.
  @Test func aBatchAboveTheFirstPageRestartsItsQueryOnceAndKeepsItsRows() async throws {
    let world = try await World.make()
    let pageSize = MessageList.defaultPageSize
    try await world.write(
      (1...300).map { Self.header($0, minute: Double($0)) }, to: world.inbox)
    let list = await world.openList(world.inbox, pages: 1, pageSize: pageSize)
    let shown = Set(list.messages.map(\.id))
    #expect(shown.count == pageSize)
    #expect(list.hasMore)
    #expect(list.queryStarts == [1])

    for batch in 0..<2 {
      let first = 301 + UInt32(batch * 500)
      try await world.write(
        (first..<(first + 500)).map { Self.header($0, minute: Double($0)) }, to: world.inbox)
    }
    var lost = false
    await until {
      if !shown.isSubset(of: list.messages.lazy.map(\.id)) { lost = true }
      return list.messages.count == pageSize + 1_000
    }
    await world.settle()
    #expect(!lost)
    #expect(list.messages.first?.uid == 1_300)
    #expect(list.messages.count == pageSize + 1_000)
    #expect(Self.subjects(list) == (101...1_300).reversed().map { "Message \($0)" })
    #expect(list.hasMore)
    #expect(list.queryStarts == [2])

    // More mail: the page asks for its whole range already, its query does not start again.
    try await world.write([Self.header(1_301, minute: 1_301)], to: world.inbox)
    await until { list.messages.first?.uid == 1_301 }
    #expect(list.queryStarts == [2])
    // The next page follows the grown one without gap.
    list.loadMore()
    await until { !list.isLoadingMore }
    #expect(Self.subjects(list) == (1...1_301).reversed().map { "Message \($0)" })
    #expect(!list.hasMore)
  }
}
