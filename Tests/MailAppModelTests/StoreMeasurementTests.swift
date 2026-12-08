import Foundation
import MailContent
import MailModel
import MailStore
import Observation
import Synchronization
import Testing

@testable import MailAppModel

#if canImport(Darwin)
  import Darwin
  import MailContentApple
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// How the local store and the message list behave at scale. A measurement, not a check: it runs
/// only when asked for, in a release build, prints a table and asserts only that what it read is
/// right (never a time).
///
///     MAIL_STORE_MEASURE=1 swift test -c release -Xswiftc -enable-testing \
///       --filter StoreMeasurement
///
/// It builds a store of `MAIL_STORE_MEASURE_COUNT` messages (default 100,000) in a temporary
/// directory, through the write sync uses (batches of 500 headers): two accounts, 60% of the
/// messages in one account's inbox and the rest in ten mailboxes of both accounts. Then it times
/// opening the store as the app does, the reads of the message list, the sidebar and the unified
/// inbox, and sync-like writes while a ``MessageList`` of the large inbox has 1, 10 or 50 pages
/// loaded and the sidebar's observations run, from the write until the list and the sidebar show
/// its result, with the processor time of the whole process per write (``ProcessorTime``) and
/// how many times a batch made the first page's query start again; and bodies recorded as stored
/// for the messages the list has loaded, as the background download stores them, with the main
/// actor's share (``MainThreadTime``). When `MAIL_MEASURE_OUTPUT` names a file, every number is
/// appended to it as one JSON object per line, its name starting with `store.c` and the number
/// of messages, so that runs of different sizes never share a name
/// (`{"name":"store.c100000.first_page.p95","value":1.9,"unit":"ms"}`).
/// `MAIL_STORE_MEASURE_KEEP=1` keeps the store and prints where it is, to look at its queries.
@MainActor
@Suite(
  .enabled(if: ProcessInfo.processInfo.environment["MAIL_STORE_MEASURE"] == "1"), .serialized,
  .timeLimit(.minutes(30)))
struct StoreMeasurementTests {
  static let environment = ProcessInfo.processInfo.environment
  static let pageSize = MessageList.defaultPageSize
  /// The headers sync stores in one write: its default batch size.
  static let syncBatch = 500
  /// Repetitions of each read, after one that is not counted.
  static let readRepetitions = 50
  static let openRepetitions = 20
  /// Repetitions of the single-header and flag writes (even, so that the flag ends as it began).
  static let writeRepetitions = 30
  static let batchRepetitions = 10
  static let batchSize = 1_000
  /// The bodies stored in a row, without waiting for the list in between, and how many times.
  static let bodyBurst = 1_000
  static let burstRepetitions = 3

  /// What is open while the writes are measured: loaded pages of the large inbox's list, and
  /// whether both accounts' sidebars are observed.
  struct Setup {
    var name: String
    var pages: Int
    var sidebars: Bool
  }

  static let setups = [
    Setup(name: "pages_0", pages: 0, sidebars: false),
    Setup(name: "sidebar", pages: 0, sidebars: true),
    Setup(name: "pages_1", pages: 1, sidebars: true),
    Setup(name: "pages_10", pages: 10, sidebars: true),
    Setup(name: "pages_50", pages: 50, sidebars: true),
  ]

  @Test func storeAndMessageListAtScale() async throws {
    let count = max(
      Self.environment["MAIL_STORE_MEASURE_COUNT"].flatMap { Int($0) } ?? 100_000, 2_000)
    let directory = FileManager.default.temporaryDirectory.appending(
      path: "StoreMeasurement-\(UUID().uuidString)", directoryHint: .isDirectory)
    let keep = Self.environment["MAIL_STORE_MEASURE_KEEP"] == "1"
    defer {
      if keep {
        print("The measured store is kept in \(directory.path(percentEncoded: false))")
      } else {
        try? FileManager.default.removeItem(at: directory)
      }
    }
    let file = directory.appending(path: "mail.sqlite")
    var report = MeasurementReport(prefix: "store.c\(count)")
    report.value("messages", Double(count), unit: "count")

    var layout = try await Self.generate(count: count, at: file, into: &report)
    let databaseBytes = [file.path, file.path + "-wal"].map(Self.fileSize).reduce(0, +)
    report.value("database.size", Double(databaseBytes) / 1_048_576, unit: "MB")
    // The process's peak resident size is a high-water mark: these show where it grew.
    report.value("peak_memory.generated", Self.peakResidentMegabytes, unit: "MB")

    try await Self.measureOpening(file, into: &report)
    let store = try await MailDatabase.openInBackground(at: file)
    try await Self.measureReads(store, layout, into: &report)
    report.value("peak_memory.read", Self.peakResidentMegabytes, unit: "MB")
    for setup in Self.setups {
      try await Self.measureWrites(store, &layout, setup, into: &report)
    }
    for setup in Self.setups where setup.pages > 0 {
      try await Self.measureBodies(store, layout, setup, into: &report)
    }

    report.value("peak_memory", Self.peakResidentMegabytes, unit: "MB")
    print(report.table(title: "Local store and message list, \(count) messages"))
    if let output = Self.environment["MAIL_MEASURE_OUTPUT"], !output.isEmpty {
      try report.append(toFile: output)
    }
  }

  // MARK: - The generated store

  /// A mailbox of the generated store: its account (by index), path, role and share of the
  /// messages.
  struct PlannedMailbox {
    var account: Int
    var path: String
    var role: MailboxRole
    var share: Double
  }

  static let plan = [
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
  struct Layout {
    var accounts: [Account]
    /// The large inbox (the first account's).
    var inbox: Mailbox
    var inboxCount: Int
    var inboxMailboxes: Int
    var largeAccountMailboxes: Int
    /// The next UID and received date of a new message in the large inbox.
    var nextUID: UInt32
    var nextDate: Date
  }

  static func account(_ name: String) -> Account {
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

  /// Builds the store at `file` through the write sync uses, and closes it.
  static func generate(count: Int, at file: URL, into report: inout MeasurementReport)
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
      let mailbox = try #require(mailboxes[planned.account].first { $0.path == planned.path })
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
    let inbox = try #require(summaries.first { $0.mailbox.role == .inbox })
    let others = try await store.mailboxes(of: accounts[1].id)
    #expect(inbox.totalCount == sizes[0])
    #expect((summaries + others).map(\.totalCount).reduce(0, +) == count)
    return Layout(
      accounts: accounts, inbox: inbox.mailbox, inboxCount: sizes[0],
      inboxMailboxes: sizes[0] + sizes[2], largeAccountMailboxes: summaries.count,
      nextUID: UInt32(sizes[0] + 1),
      nextDate: HeaderFactory.end.addingTimeInterval(3_600))
  }

  // MARK: - Opening and reading

  /// Opens the store as the app does (``MailDatabase/openInBackground(at:)``, which brings the
  /// schema up to date), with no other connection open.
  static func measureOpening(_ file: URL, into report: inout MeasurementReport) async throws {
    var times: [Duration] = []
    for repetition in 0...openRepetitions {
      let (store, _, duration) = try await timed {
        try await MailDatabase.openInBackground(at: file)
      }
      // Closed (when released) outside the time.
      _ = store
      if repetition > 0 { times.append(duration) }
    }
    report.timing("open", times)
  }

  static func measureReads(
    _ store: MailDatabase, _ layout: Layout, into report: inout MeasurementReport
  ) async throws {
    let inbox = layout.inbox.id
    let pageSize = pageSize
    report.timing(
      "first_page",
      try await repeated {
        let page = try await store.messages(in: inbox, limit: pageSize)
        #expect(page.messages.count == pageSize)
      })
    // As many rows as the first page reads after a batch of 1,000 new headers above it.
    let grownPage = pageSize + batchSize
    report.timing(
      "first_page_\(grownPage)",
      try await repeated {
        let page = try await store.messages(in: inbox, limit: grownPage)
        #expect(page.messages.count == grownPage)
      })

    // The cursor after about the 50,000th message (fewer in a smaller store).
    let depth = min(50_000, layout.inboxCount - 2 * pageSize)
    var cursor: MessageCursor?
    for _ in 0..<(depth / 1_000) {
      cursor = try await store.messages(in: inbox, after: cursor, limit: 1_000).nextCursor
    }
    if depth % 1_000 > 0 {
      cursor = try await store.messages(in: inbox, after: cursor, limit: depth % 1_000).nextCursor
    }
    let deep = try #require(cursor)
    report.value("deep_page.position", Double(depth), unit: "count")
    report.timing(
      "deep_page",
      try await repeated {
        let page = try await store.messages(in: inbox, after: deep, limit: pageSize)
        #expect(page.messages.count == pageSize)
      })

    let account = layout.accounts[0].id
    let mailboxes = layout.largeAccountMailboxes
    let inboxCount = layout.inboxCount
    report.timing(
      "sidebar",
      try await repeated {
        let summaries = try await store.mailboxes(of: account)
        #expect(summaries.count == mailboxes)
        #expect(summaries.first { $0.id == inbox }?.totalCount == inboxCount)
      })

    report.timing(
      "unified_first_page",
      try await repeated {
        let page = try await store.unifiedMessages(role: .inbox, limit: pageSize)
        #expect(page.messages.count == pageSize)
      })
  }

  // MARK: - Writes while the list is open

  /// Sync-like writes to the large inbox with `setup` open: one new header, one flag change,
  /// and a batch of 1,000 new headers stored as sync stores them (two writes of 500). Each is
  /// timed until the write returns (`commit`) and until every observation shows its result
  /// (`settled`). What the writes add is removed afterwards, so each setup starts from the same
  /// store.
  static func measureWrites(
    _ store: MailDatabase, _ layout: inout Layout, _ setup: Setup,
    into report: inout MeasurementReport
  ) async throws {
    let prefix = "write"
    let inbox = layout.inbox
    var factory = HeaderFactory(seed: 7)
    let owner = EmailAddress(address: layout.accounts[0].emailAddress)
    let sidebars =
      setup.sidebars ? layout.accounts.map { SidebarObserver(store: store, account: $0.id) } : []
    defer {
      for sidebar in sidebars { sidebar.stop() }
    }
    let sidebarFailure = { sidebars.lazy.compactMap(\.failure).first }
    try await waitUntil(failure: sidebarFailure) { sidebars.allSatisfy { $0.summaries != nil } }
    let inboxSummary = { sidebars.first?.summaries?.first { $0.id == inbox.id } }

    // One new header at a time, the newest of the mailbox. The list keeps it as the app's list
    // does: the first write makes its first page hold more than a page, so from then on the
    // first page reads its whole range (a page and the headers added) at each write.
    let firstAdded = layout.nextUID
    let list = setup.pages > 0 ? try await openList(store, inbox, pages: setup.pages) : nil
    let headerFailure = { sidebarFailure() ?? list?.failure }
    var commits: [Duration] = []
    var settles: [Duration] = []
    var processor = try await ProcessorTime.start()
    for _ in 0..<writeRepetitions {
      let uid = layout.nextUID
      let header = factory.header(uid: uid, date: layout.nextDate, owner: owner)
      layout.nextUID += 1
      layout.nextDate.addTimeInterval(60)
      let state = MailboxSyncState(uidValidity: 1, uidNext: layout.nextUID)
      let expected = inboxSummary().map { $0.totalCount + 1 }
      let write = try await timed {
        try await store.writeMessages([header], to: inbox.id, syncState: state)
      }
      try await waitUntil(failure: headerFailure) {
        inboxSummary()?.totalCount == expected
          && (list.map { $0.messages.first?.uid == uid } ?? true)
      }
      commits.append(write.duration)
      settles.append(write.start.duration(to: .now))
    }
    report.value(
      "\(prefix).header.\(setup.name).processor",
      try await processor.end(per: writeRepetitions), unit: "ms")
    report.timing("\(prefix).header.\(setup.name).commit", commits)
    report.timing("\(prefix).header.\(setup.name).settled", settles)
    list?.close()
    try await store.removeMessages(uidRanges: [firstAdded...(layout.nextUID - 1)], in: inbox.id)
    try await waitUntil(failure: sidebarFailure) {
      inboxSummary().map { $0.totalCount == layout.inboxCount } ?? true
    }

    // The seen flag of one message, deep in a list opened afresh (each page with one page's
    // rows), set and cleared in turn.
    let flagList = setup.pages > 0 ? try await openList(store, inbox, pages: setup.pages) : nil
    let flagFailure = { sidebarFailure() ?? flagList?.failure }
    let target: Message
    if let flagList {
      target = flagList.messages[flagList.messages.count - 100]
    } else {
      target = try #require(try await store.messages(in: inbox.id, limit: 100).messages.last)
    }
    let targetUID = try #require(target.uid)
    var seen = target.header.flags.contains(.seen)
    commits = []
    settles = []
    processor = try await ProcessorTime.start()
    for _ in 0..<writeRepetitions {
      let change = FlagChange(uids: [targetUID], operation: seen ? .remove : .add, flags: .seen)
      seen.toggle()
      let expected = inboxSummary().map { $0.unreadCount + (seen ? -1 : 1) }
      let write = try await timed { try await store.applyFlagChanges([change], in: inbox.id) }
      let nowSeen = seen
      try await waitUntil(failure: flagFailure) {
        inboxSummary()?.unreadCount == expected
          && (flagList.map { $0.message(target.id)?.header.flags.contains(.seen) == nowSeen }
            ?? true)
      }
      commits.append(write.duration)
      settles.append(write.start.duration(to: .now))
    }
    report.value(
      "\(prefix).flag.\(setup.name).processor",
      try await processor.end(per: writeRepetitions), unit: "ms")
    report.timing("\(prefix).flag.\(setup.name).commit", commits)
    report.timing("\(prefix).flag.\(setup.name).settled", settles)
    flagList?.close()

    // Batches of 1,000 new headers, each with a list opened afresh, so that the first page,
    // which grows with the new mail above it, starts each batch with one page's rows.
    commits = []
    settles = []
    // The most times a batch made the first page's query start again.
    var restarts = 0
    for _ in 0..<batchRepetitions {
      let batchList = setup.pages > 0 ? try await openList(store, inbox, pages: setup.pages) : nil
      let batchFailure = { sidebarFailure() ?? batchList?.failure }
      let loaded = batchList?.messages.count ?? 0
      let first = layout.nextUID
      var batches: [[MessageHeader]] = []
      for start in stride(from: 0, to: batchSize, by: syncBatch) {
        batches.append(
          (start..<min(start + syncBatch, batchSize)).map { offset in
            factory.header(
              uid: first + UInt32(offset),
              date: layout.nextDate.addingTimeInterval(Double(offset) * 60), owner: owner)
          })
      }
      layout.nextUID += UInt32(batchSize)
      layout.nextDate.addTimeInterval(Double(batchSize) * 60)
      let last = layout.nextUID - 1
      let states = batches.indices.map {
        MailboxSyncState(uidValidity: 1, uidNext: first + UInt32(($0 + 1) * syncBatch))
      }
      let expected = inboxSummary().map { $0.totalCount + batchSize }
      let writes = Array(zip(batches, states))
      let write = try await timed {
        for (headers, state) in writes {
          try await store.writeMessages(headers, to: inbox.id, syncState: state)
        }
      }
      try await waitUntil(failure: batchFailure) {
        inboxSummary()?.totalCount == expected
          && (batchList.map {
            $0.messages.first?.uid == last && $0.messages.count == loaded + batchSize
          } ?? true)
      }
      commits.append(write.duration)
      settles.append(write.start.duration(to: .now))
      if let batchList { restarts = max(restarts, batchList.queryStarts[0] - 1) }
      batchList?.close()
      try await store.removeMessages(uidRanges: [first...last], in: inbox.id)
      try await waitUntil(failure: sidebarFailure) {
        inboxSummary().map { $0.totalCount == layout.inboxCount } ?? true
      }
    }
    let name = "\(prefix).batch_\(batchSize).\(setup.name)"
    report.timing("\(name).commit", commits)
    report.timing("\(name).settled", settles)
    report.value("\(name).rate", Double(batchSize) / median(settles).seconds, unit: "per_s")
    if setup.pages > 0 {
      report.value("\(name).first_page_restarts", Double(restarts), unit: "count")
    }
  }

  // MARK: - Bodies stored while the list is open

  /// The background download of bodies with `setup` open: bodies recorded as stored one per
  /// write, newest first, as the download takes the inbox, so first those of the messages the
  /// list has loaded. First ``writeRepetitions`` bodies one at a time, each timed until the list
  /// shows it; then ``bodyBurst`` bodies in a row, as the download stores them, timed until the
  /// list shows every loaded one of them. Besides the process's processor time per body, the
  /// main actor's (``MainThreadTime``: the list taking the pages' rows, the sidebars taking their
  /// values, and the measurement's own waiting), and how many times the list rebuilt its
  /// messages from every page and updated one page's rows in place. Each part starts with no
  /// body stored and a list opened afresh, and the bodies are recorded as not stored again
  /// afterwards (only the records: no file is written).
  static func measureBodies(
    _ store: MailDatabase, _ layout: Layout, _ setup: Setup, into report: inout MeasurementReport
  ) async throws {
    let inbox = layout.inbox
    let sidebars =
      setup.sidebars ? layout.accounts.map { SidebarObserver(store: store, account: $0.id) } : []
    defer {
      for sidebar in sidebars { sidebar.stop() }
    }
    let sidebarFailure = { sidebars.lazy.compactMap(\.failure).first }
    try await waitUntil(failure: sidebarFailure) { sidebars.allSatisfy { $0.summaries != nil } }
    let newest = try await store.messages(in: inbox.id, limit: bodyBurst).messages.map(\.id)
    try #require(newest.count == bodyBurst)
    let downloadedAt = Date()
    @Sendable func storeBody(_ id: MessageID) async throws {
      let stored = try await store.recordBodyStored(
        id, size: 2_000, downloadedAt: downloadedAt, openedAt: nil)
      #expect(stored)
    }

    // One body at a time, each shown before the next is stored.
    var list = try await openList(store, inbox, pages: setup.pages)
    var failure = { sidebarFailure() ?? list.failure }
    try #require(
      list.messages.prefix(writeRepetitions).map(\.id) == Array(newest.prefix(writeRepetitions)))
    var commits: [Duration] = []
    var settles: [Duration] = []
    var rebuilds = list.rebuilds
    var pageUpdates = list.pageUpdates
    var processor = try await ProcessorTime.start()
    var mainActor = MainThreadTime.start()
    for index in 0..<writeRepetitions {
      let id = newest[index]
      let write = try await timed { try await storeBody(id) }
      try await waitUntil(failure: failure) { list.messages[index].bodyState == .downloaded }
      commits.append(write.duration)
      settles.append(write.start.duration(to: .now))
    }
    let name = "write.body.\(setup.name)"
    report.value(
      "\(name).processor", try await processor.end(per: writeRepetitions), unit: "ms")
    report.value("\(name).main_actor", mainActor.end(per: writeRepetitions), unit: "ms")
    report.value(
      "\(name).rebuilds", Double(list.rebuilds - rebuilds) / Double(writeRepetitions),
      unit: "count")
    report.value(
      "\(name).page_updates",
      Double(list.pageUpdates - pageUpdates) / Double(writeRepetitions), unit: "count")
    report.timing("\(name).commit", commits)
    report.timing("\(name).settled", settles)
    list.close()
    try await store.forgetStoredBodies(Array(newest.prefix(writeRepetitions)))

    // Bodies in a row, the list following as the main actor gets to it.
    commits = []
    settles = []
    var totals: [Duration] = []
    var burstRebuilds: [Double] = []
    var burstPageUpdates: [Double] = []
    var processorTimes: [Double] = []
    var mainActorTimes: [Double] = []
    for _ in 0..<burstRepetitions {
      list = try await openList(store, inbox, pages: setup.pages)
      failure = { sidebarFailure() ?? list.failure }
      let loaded = min(bodyBurst, list.messages.count)
      try #require(list.messages.prefix(loaded).map(\.id) == Array(newest.prefix(loaded)))
      rebuilds = list.rebuilds
      pageUpdates = list.pageUpdates
      processor = try await ProcessorTime.start()
      mainActor = MainThreadTime.start()
      let burst = try await timed {
        var commits: [Duration] = []
        for id in newest {
          let start = ContinuousClock.now
          try await storeBody(id)
          commits.append(start.duration(to: .now))
        }
        return commits
      }
      // Once shown stored, a loaded message stays so: each is looked at once.
      var shown = 0
      try await waitUntil(failure: failure) {
        let messages = list.messages
        while shown < loaded, messages[shown].bodyState == .downloaded { shown += 1 }
        return shown == loaded
      }
      settles.append(burst.start.duration(to: .now))
      totals.append(burst.duration)
      commits += burst.value
      burstRebuilds.append(Double(list.rebuilds - rebuilds))
      burstPageUpdates.append(Double(list.pageUpdates - pageUpdates))
      processorTimes.append(try await processor.end(per: bodyBurst))
      mainActorTimes.append(mainActor.end(per: bodyBurst))
      list.close()
      try await store.forgetStoredBodies(newest)
    }
    let burstName = "write.bodies_\(bodyBurst).\(setup.name)"
    report.timing("\(burstName).commit", commits)
    report.timing("\(burstName).writes", totals)
    report.timing("\(burstName).settled", settles)
    report.value(
      "\(burstName).rate", Double(bodyBurst) / median(settles).seconds, unit: "per_s")
    report.value("\(burstName).processor", median(processorTimes), unit: "ms")
    report.value("\(burstName).main_actor", median(mainActorTimes), unit: "ms")
    report.value("\(burstName).rebuilds", median(burstRebuilds), unit: "count")
    report.value("\(burstName).page_updates", median(burstPageUpdates), unit: "count")
  }

  /// The charsets the app's lists decode with: the system's on Apple platforms, as the app
  /// passes them (`MailAppScene`), none elsewhere.
  static var additionalCharsets: (any CharsetDecoder)? {
    #if canImport(Darwin)
      SystemCharsetDecoder()
    #else
      nil
    #endif
  }

  /// A list of the mailbox with `pages` pages loaded, as the view loads them by scrolling.
  static func openList(_ store: MailDatabase, _ mailbox: Mailbox, pages: Int) async throws
    -> MessageList
  {
    let list = MessageList(
      database: store, mailbox: mailbox, additionalCharsets: additionalCharsets)
    let failure = { list.failure }
    try await waitUntil(failure: failure) { !list.isLoading }
    while list.messages.count < pages * pageSize, list.hasMore, list.failure == nil {
      list.loadMore()
      try await waitUntil(failure: failure) { !list.isLoadingMore }
    }
    try #require(list.failure == nil)
    // Fewer when a small store's inbox holds fewer.
    try #require(list.messages.count == pages * pageSize || !list.hasMore)
    return list
  }

  // MARK: - Helpers

  /// Runs `body` once not counted, then ``readRepetitions`` times, timing each.
  static func repeated(_ body: @escaping @Sendable () async throws -> Void) async throws
    -> [Duration]
  {
    var times: [Duration] = []
    for repetition in 0...readRepetitions {
      let duration = try await timed(body).duration
      if repetition > 0 { times.append(duration) }
    }
    return times
  }

  /// Runs `body` away from the main actor and times it there, so that work queued on the main
  /// actor (the list taking new rows) does not count.
  @concurrent nonisolated static func timed<Value: Sendable>(
    _ body: @Sendable () async throws -> Value
  ) async throws -> (value: Value, start: ContinuousClock.Instant, duration: Duration) {
    let start = ContinuousClock.now
    let value = try await body()
    return (value, start, start.duration(to: .now))
  }

  /// How long ``waitUntil(failure:_:)`` waits for its condition before it gives up: far above
  /// any measured time, so that only a hang reaches it.
  static let waitLimit: Duration = .seconds(120)

  /// The awaited state never came: an observation failed, or nothing changed for too long.
  struct WaitFailed: Error {
    var reason: String
  }

  /// Returns once `condition` holds, waiting for a change of the observable state it reads
  /// (the list's messages, a sidebar's summaries). Throws, with a recorded issue, as soon as
  /// `failure` names one (a list or a sidebar could not read the store), and after
  /// ``waitLimit`` without the condition holding. The limit is a separate task's timer, which
  /// ends the wait only on a hang; the wait itself is for the observed state to change.
  static func waitUntil(failure: () -> String?, _ condition: () -> Bool) async throws {
    if failure() == nil, condition() { return }
    let waiter = Waiter()
    let watchdog = Task {
      try? await Task.sleep(for: waitLimit)
      if !Task.isCancelled { waiter.expire() }
    }
    defer { watchdog.cancel() }
    while true {
      if let failure = failure() {
        Issue.record("the store's observations failed: \(failure)")
        throw WaitFailed(reason: failure)
      }
      if condition() { return }
      let reason =
        waiter.isExpired
        ? "the awaited state did not come within \(waitLimit)"
        : Task.isCancelled ? "cancelled while waiting for the store's observations" : nil
      if let reason {
        Issue.record("\(reason)")
        throw WaitFailed(reason: reason)
      }
      await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
          waiter.set(continuation)
          withObservationTracking {
            _ = failure()
            _ = condition()
          } onChange: {
            waiter.resume()
          }
          if Task.isCancelled { waiter.resume() }
        }
      } onCancel: {
        waiter.resume()
      }
    }
  }

  /// The lower median.
  static func median<Value: Comparable>(_ values: [Value]) -> Value {
    let sorted = values.sorted()
    return sorted[(sorted.count - 1) / 2]
  }

  static func fileSize(_ path: String) -> Int {
    let attributes = try? FileManager.default.attributesOfItem(atPath: path)
    return (attributes?[.size] as? NSNumber)?.intValue ?? 0
  }

  static var peakResidentMegabytes: Double { Double(peakResidentBytes()) / 1_048_576 }

  static func peakResidentBytes() -> Int {
    var usage = rusage()
    #if canImport(Darwin)
      getrusage(RUSAGE_SELF, &usage)
      return Int(usage.ru_maxrss)
    #else
      // Glibc imports RUSAGE_SELF as an enum value; getrusage takes its raw value.
      getrusage(__rusage_who_t(RUSAGE_SELF.rawValue), &usage)
      return Int(usage.ru_maxrss) * 1_024
    #endif
  }
}

/// The processor time of the whole process (user and system, all threads) over some writes,
/// with half a second's pause before and after them, so that the work of earlier writes is
/// done before it starts and the work the writes leave (fetches of observations whose values
/// did not change what the waits look at) is in it.
struct ProcessorTime {
  static let pause: Duration = .milliseconds(500)
  private var start: Double

  static func start() async throws -> ProcessorTime {
    try await Task.sleep(for: pause)
    return ProcessorTime(start: seconds)
  }

  /// Milliseconds of processor time per write, for `count` writes.
  func end(per count: Int) async throws -> Double {
    try await Task.sleep(for: Self.pause)
    return (Self.seconds - start) * 1_000 / Double(count)
  }

  static var seconds: Double {
    var usage = rusage()
    #if canImport(Darwin)
      getrusage(RUSAGE_SELF, &usage)
    #else
      getrusage(__rusage_who_t(RUSAGE_SELF.rawValue), &usage)
    #endif
    func value(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
    return value(usage.ru_utime) + value(usage.ru_stime)
  }
}

/// The processor time of the main thread, which runs the main actor, from ``start()`` on: how
/// long the main actor was busy (whatever ran on it, the measurement's own waiting included).
/// Read on the main actor, so on the main thread.
@MainActor
struct MainThreadTime {
  private var start: Double

  static func start() -> MainThreadTime {
    MainThreadTime(start: seconds)
  }

  /// Milliseconds of the main thread's processor time per write, for `count` writes.
  func end(per count: Int) -> Double {
    (Self.seconds - start) * 1_000 / Double(count)
  }

  static var seconds: Double {
    #if canImport(Darwin)
      Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9
    #else
      var time = timespec()
      clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
      return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    #endif
  }
}

/// A sidebar's observation of one account's mailboxes, received on the main actor as the app
/// model receives it.
@MainActor
@Observable
private final class SidebarObserver {
  private(set) var summaries: [MailboxSummary]?
  /// Why the observation ended, if it failed.
  private(set) var failure: String?
  @ObservationIgnored private var task: Task<Void, Never>?

  init(store: MailDatabase, account: AccountID) {
    let values = store.observeMailboxes(of: account)
    task = Task { [weak self] in
      do {
        for try await summaries in values {
          self?.summaries = summaries
        }
      } catch is CancellationError {
      } catch {
        self?.failure = "the sidebar's observation failed: \(error)"
      }
    }
  }

  func stop() {
    task?.cancel()
  }
}

/// The continuation of one wait, resumed once, by whichever of its resumers comes first, and
/// whether the wait's limit has passed (which also resumes the continuations set after it).
private final class Waiter: Sendable {
  private struct State {
    var continuation: CheckedContinuation<Void, Never>?
    var isExpired = false
  }

  private let state = Mutex(State())

  var isExpired: Bool { state.withLock { $0.isExpired } }

  func set(_ continuation: CheckedContinuation<Void, Never>) {
    let expired = state.withLock { state in
      if !state.isExpired { state.continuation = continuation }
      return state.isExpired
    }
    if expired { continuation.resume() }
  }

  func resume() {
    state.withLock { $0.continuation.take() }?.resume()
  }

  func expire() {
    state.withLock { state in
      state.isExpired = true
      return state.continuation.take()
    }?.resume()
  }
}

/// The measured numbers: timings as median and 95th percentile in milliseconds, and single
/// values.
struct MeasurementReport {
  struct Row {
    var name: String
    var value: Double
    var p95: Double?
    var unit: String
    var samples: Int?
  }

  /// What every name starts with (`store.c100000`).
  let prefix: String
  private(set) var rows: [Row] = []

  mutating func timing(_ name: String, _ times: [Duration]) {
    let sorted = times.sorted()
    guard !sorted.isEmpty else { return }
    let p95 = sorted[Int((Double(sorted.count) * 0.95).rounded(.up)) - 1]
    rows.append(
      Row(
        name: "\(prefix).\(name)", value: sorted[(sorted.count - 1) / 2].milliseconds,
        p95: p95.milliseconds,
        unit: "ms", samples: sorted.count))
  }

  mutating func value(_ name: String, _ value: Double, unit: String) {
    rows.append(Row(name: "\(prefix).\(name)", value: value, unit: unit))
  }

  /// One line per row: name, median (or value), p95, unit, samples.
  func table(title: String) -> String {
    let width = rows.map(\.name.count).max() ?? 0
    func cell(_ text: String, _ width: Int) -> String {
      String(repeating: " ", count: max(width - text.count, 0)) + text
    }
    var lines = [
      title,
      "name".padding(toLength: width, withPad: " ", startingAt: 0) + cell("median/value", 14)
        + cell("p95", 11) + "  unit   n",
    ]
    for row in rows {
      lines.append(
        row.name.padding(toLength: width, withPad: " ", startingAt: 0)
          + cell(Self.format(row.value), 14) + cell(row.p95.map(Self.format) ?? "", 11) + "  "
          + row.unit.padding(toLength: 6, withPad: " ", startingAt: 0)
          + cell(row.samples.map(String.init) ?? "", 4))
    }
    return lines.joined(separator: "\n")
  }

  /// The JSON lines: a timing gives `.median` and `.p95`, a value its name as is.
  var jsonLines: [String] {
    rows.flatMap { row -> [String] in
      guard let p95 = row.p95 else { return [Self.json(row.name, row.value, row.unit)] }
      return [
        Self.json("\(row.name).median", row.value, row.unit),
        Self.json("\(row.name).p95", p95, row.unit),
      ]
    }
  }

  /// The output file could not be created.
  struct OutputFailed: Error {
    var path: String
  }

  func append(toFile path: String) throws {
    let data = Data(jsonLines.map { $0 + "\n" }.joined().utf8)
    // `createFile` is not `@discardableResult` in swift-corelibs-foundation.
    if !FileManager.default.fileExists(atPath: path),
      !FileManager.default.createFile(atPath: path, contents: nil)
    {
      throw OutputFailed(path: path)
    }
    let handle = try FileHandle(forWritingTo: URL(filePath: path))
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: data)
  }

  static func json(_ name: String, _ value: Double, _ unit: String) -> String {
    "{\"name\":\"\(name)\",\"value\":\(format(value)),\"unit\":\"\(unit)\"}"
  }

  /// A number with three decimals, or none for a large one or a count.
  static func format(_ value: Double) -> String {
    value >= 10_000 || value == value.rounded()
      ? String(Int(value.rounded()))
      : String(format: "%.3f", value)
  }
}

extension Duration {
  fileprivate var seconds: Double {
    Double(components.seconds) + Double(components.attoseconds) / 1e18
  }

  fileprivate var milliseconds: Double { seconds * 1_000 }
}

/// A seeded random generator (SplitMix64), so that every run builds the same store.
private struct SeededGenerator: RandomNumberGenerator {
  private var state: UInt64

  init(seed: UInt64) {
    state = seed
  }

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var value = state
    value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
    value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
    return value ^ (value >> 31)
  }
}

/// Headers shaped like real mail: a few hundred senders, subjects of varying length (some
/// replies and forwards, some not in English, a few very long), one to three recipients and
/// sometimes copies, threads' references, most old mail read and some recent mail unread, a few
/// flagged or answered, and a body structure as sync stores it.
private struct HeaderFactory {
  /// The newest received date of the generated mail; dates go back six years from it.
  static let end = Date(timeIntervalSince1970: 1_796_000_000)
  static let span: TimeInterval = 6 * 365 * 86_400

  static let words = [
    "quarterly", "report", "meeting", "invoice", "update", "project", "review", "draft",
    "schedule", "notes", "budget", "release", "plan", "question", "feedback", "agenda", "team",
    "contract", "proposal", "summary", "weekly", "launch", "design", "issue", "travel", "order",
    "confirmation", "payment", "reminder", "invitation", "newsletter", "results", "follow-up",
  ]
  static let otherLanguages = [
    "Отчёт за квартал", "Grüße aus München", "会議の議事録", "Réunion de l'équipe",
    "Ενημέρωση έργου", "Zamówienie nr", "Informe semanal",
  ]
  static let names = [
    "Anna", "Ben", "Chloé", "Dmitri", "Eva", "Felix", "Grace", "Hiro", "Ines", "Jonas", "Kira",
    "Liam", "Maria", "Noah", "Olga", "Pavel", "Quinn", "Rosa", "Sven", "Tara",
  ]
  static let surnames = [
    "Smith", "Müller", "Ivanova", "Tanaka", "García", "Rossi", "Nowak", "Dubois", "Kowalski",
    "Novak", "Jensen", "Silva", "Kim", "Okafor", "Larsen", "Petrov", "Haddad", "Moreau",
  ]
  static let domains = ["example.com", "example.org", "mail.example.net", "lists.example.io"]

  private var random: SeededGenerator
  private let senders: [EmailAddress]

  init(seed: UInt64) {
    var random = SeededGenerator(seed: seed)
    senders = (0..<400).map { index in
      let name = Self.names[Int.random(in: 0..<Self.names.count, using: &random)]
      let surname = Self.surnames[Int.random(in: 0..<Self.surnames.count, using: &random)]
      let domain = Self.domains[index % Self.domains.count]
      return EmailAddress(
        name: index % 7 == 0 ? nil : "\(name) \(surname)",
        address: "\(name.lowercased()).\(index)@\(domain)")
    }
    self.random = random
  }

  /// The received date of the `index`th of `count` messages of a mailbox, oldest first, spread
  /// over six years with up to half an hour of disorder.
  static func date(of index: Int, in count: Int) -> Date {
    let jitter = Double((index &* 7_919) % 3_600) - 1_800
    return end.addingTimeInterval(-span + span * Double(index) / Double(count) + jitter)
  }

  private mutating func chance(_ percent: Int) -> Bool {
    Int.random(in: 0..<100, using: &random) < percent
  }

  private mutating func sender() -> EmailAddress {
    senders[Int.random(in: 0..<senders.count, using: &random)]
  }

  private mutating func subject() -> String {
    var subject: String
    if chance(10) {
      subject =
        Self.otherLanguages[Int.random(in: 0..<Self.otherLanguages.count, using: &random)]
        + " \(Int.random(in: 1...9_999, using: &random))"
    } else {
      subject = (0..<Int.random(in: 2...10, using: &random)).map { _ in
        Self.words[Int.random(in: 0..<Self.words.count, using: &random)]
      }.joined(separator: " ")
    }
    if chance(1) { subject = Array(repeating: subject, count: 12).joined(separator: " ") }
    if chance(20) { return "Re: " + subject }
    if chance(4) { return "Fwd: " + subject }
    return subject
  }

  mutating func header(uid: UInt32, date: Date, owner: EmailAddress) -> MessageHeader {
    let recent = Self.end.timeIntervalSince(date) < 30 * 86_400
    var flags: MessageFlags = []
    if chance(recent ? 60 : 98) { flags.insert(.seen) }
    if chance(2) { flags.insert(.flagged) }
    if chance(8) { flags.insert(.answered) }
    let references =
      chance(25)
      ? (0..<Int.random(in: 1...6, using: &random)).map { _ in
        "<\(Int.random(in: 1...1_000_000, using: &random))@example.org>"
      } : []
    let recipients = Int.random(in: 0...2, using: &random)
    let copies = chance(20) ? Int.random(in: 1...3, using: &random) : 0
    let structureBytes = Int.random(in: 150...450, using: &random)
    return MessageHeader(
      uid: uid,
      messageIDHeader: "<\(uid).\(random.next() % 1_000_000_007)@example.com>",
      inReplyTo: references.last,
      references: references,
      subject: subject(),
      from: [sender()],
      to: [owner] + (0..<recipients).map { _ in sender() },
      cc: (0..<copies).map { _ in sender() },
      sentDate: date.addingTimeInterval(-Double(Int.random(in: 0...300, using: &random))),
      receivedDate: date,
      size: Int64.random(in: 2_000...250_000, using: &random),
      flags: flags,
      keywords: chance(3) ? ["$Forwarded"] : [],
      bodyStructure: Data(
        (0..<structureBytes).map { _ in UInt8.random(in: 32...126, using: &random) })
    )
  }
}
