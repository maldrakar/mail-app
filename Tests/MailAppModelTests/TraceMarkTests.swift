import Dispatch
import Foundation
import GRDB
import MailContent
import MailModel
import MailProviderTestSupport
import MailTrace
import Synchronization
import Testing

@testable import MailAppModel
@testable import MailStore

/// The marks of the app's model, recorded by a ``MailTrace/RecordingTracer``: the message
/// list's pages, updates and rebuilds; opening the store, reading the accounts, the sidebar;
/// opening a message, with the engine's marks inside it. Every interval a path begins ends on
/// that path, failures and replaced work included. Order and values only: no time is read.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct TraceMarkTests {
  typealias World = MessageListUpdateTests.World

  private let servers = Servers()
  private static let host = "imap.example.test"
  private static let day: TimeInterval = 86_400

  static func header(_ uid: UInt32, minute: Double) -> MessageHeader {
    MessageListUpdateTests.header(uid, minute: minute)
  }

  /// A list of `mailbox` with `pages` pages of five loaded, once every fetch has run.
  private func openList(
    _ world: World, pages: Int, tracer: any Tracer,
    additionalCharsets: (any CharsetDecoder)? = nil
  ) async -> MessageList {
    let list = MessageList(
      database: world.store, mailbox: world.inbox, pageSize: 5,
      additionalCharsets: additionalCharsets, tracer: tracer)
    await until { !list.isLoading }
    for _ in 1..<pages {
      list.loadMore()
      await until { !list.isLoadingMore }
    }
    await world.settle()
    return list
  }

  // MARK: The message list

  @Test func aPageLoadGivesListPageWithItsIndex() async throws {
    let tracer = RecordingTracer(now: { .zero })
    let world = try await World.make()
    try await world.write((1...12).map { Self.header($0, minute: Double($0)) }, to: world.inbox)

    let list = await openList(world, pages: 2, tracer: tracer)

    #expect(list.messages.count == 10)
    let pages = tracer.intervals(of: .listPage)
    #expect(pages.map(\.beginValue) == [0, 1])
    #expect(pages.map(\.endValue) == [0, 1])
    // Each page's interval ends once its rows are shown: after the list was joined again.
    let records = tracer.records
    for page in pages {
      let end = try #require(
        records.firstIndex { $0.kind == .end && $0.point == .listPage && $0.id == page.id })
      #expect(records[..<end].last?.point == .listRebuild)
    }
    #expect(tracer.records(of: .listDecode).isEmpty, "nothing to decode without charsets")
    #expect(tracer.openIntervals.isEmpty)
  }

  @Test func aStoredBodyGivesListUpdateNotListRebuild() async throws {
    let tracer = RecordingTracer(now: { .zero })
    let world = try await World.make()
    try await world.write((1...20).map { Self.header($0, minute: Double($0)) }, to: world.inbox)
    let list = await openList(world, pages: 3, tracer: tracer)
    #expect(tracer.openIntervals.isEmpty)
    tracer.removeAll()

    let thirteen = try #require(list.messages.first { $0.uid == 13 })
    #expect(
      try await world.store.recordBodyStored(
        thirteen.id, size: 1_000, downloadedAt: Date(), openedAt: nil))
    await until { list.message(thirteen.id)?.bodyState == .downloaded }
    await world.settle()

    // Begun with the page's rows, which it compares; ended with the one row replaced.
    let updates = tracer.intervals(of: .listUpdate)
    #expect(updates.map(\.beginValue) == [5])
    #expect(updates.map(\.endValue) == [1])
    #expect(tracer.records(of: .listRebuild).isEmpty)
    #expect(tracer.records(of: .listPage).isEmpty, "no query was restarted")
    #expect(tracer.openIntervals.isEmpty)
  }

  /// The comparison that chooses a rebuild is inside `list.update`, which ends, with no row
  /// replaced in place, just before `list.rebuild` begins.
  @Test func aNewHeaderGivesListRebuildAfterTheComparison() async throws {
    let tracer = RecordingTracer(now: { .zero })
    let world = try await World.make()
    try await world.write((1...20).map { Self.header($0, minute: Double($0)) }, to: world.inbox)
    let list = await openList(world, pages: 3, tracer: tracer)
    tracer.removeAll()

    // New mail at the top: the first page grows, which joins the list again.
    try await world.write([Self.header(21, minute: 100)], to: world.inbox)
    await until { list.messages.count == 16 }
    await world.settle()

    let rebuilds = tracer.intervals(of: .listRebuild)
    #expect(!rebuilds.isEmpty)
    #expect(rebuilds.last?.endValue == 16)
    let updates = tracer.intervals(of: .listUpdate)
    #expect(updates.count == rebuilds.count)
    #expect(updates.allSatisfy { $0.endValue == 0 })
    let marks = tracer.records.filter { $0.point == .listUpdate || $0.point == .listRebuild }
    let one = ["begin list.update", "end list.update", "begin list.rebuild", "end list.rebuild"]
    #expect(
      marks.map { "\($0.kind) \($0.point.name)" }
        == Array(repeating: one, count: rebuilds.count).flatMap { $0 })
    #expect(tracer.openIntervals.isEmpty)
  }

  @Test func storedHeadersDecodedGiveListDecodeWithTheRows() async throws {
    let tracer = RecordingTracer(now: { .zero })
    let world = try await World.make()
    try await world.write((1...7).map { Self.header($0, minute: Double($0)) }, to: world.inbox)

    _ = await openList(world, pages: 1, tracer: tracer, additionalCharsets: NoCharsets())

    let decodes = tracer.intervals(of: .listDecode)
    #expect(decodes.map(\.beginValue) == [5])
    #expect(decodes.map(\.endValue) == [5])
    #expect(tracer.intervals(of: .listPage).count == 1)
    #expect(tracer.openIntervals.isEmpty)
  }

  @Test func aListClosedBeforeItsPageArrivesEndsThePagesInterval() async throws {
    let tracer = RecordingTracer(now: { .zero })
    let world = try await World.make()
    try await world.write((1...7).map { Self.header($0, minute: Double($0)) }, to: world.inbox)

    let list = MessageList(database: world.store, mailbox: world.inbox, tracer: tracer)
    #expect(tracer.openIntervals.map(\.point) == [.listPage])
    list.close()

    #expect(tracer.intervals(of: .listPage).map(\.endValue) == [0])
    #expect(tracer.openIntervals.isEmpty)
    #expect(list.messages.isEmpty)
  }

  /// Every `list.page` interval begun was ended exactly once, and none is open.
  private func expectEveryPageIntervalEndedOnce(
    _ tracer: RecordingTracer, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    let records = tracer.records(of: .listPage)
    let begun = records.filter { $0.kind == .begin }.map(\.id)
    let ended = records.filter { $0.kind == .end }.map(\.id)
    #expect(ended.sorted() == begun.sorted(), sourceLocation: sourceLocation)
    #expect(
      tracer.openIntervals.isEmpty, "open: \(tracer.openIntervals)",
      sourceLocation: sourceLocation)
  }

  /// New mail above a loaded page makes it ask for its whole range: the restarted query has an
  /// interval of its own, ended by its first value.
  @Test func aRangeReadRestartedEndsEachListPageOnce() async throws {
    let tracer = RecordingTracer(now: { .zero })
    let world = try await World.make()
    try await world.write((1...12).map { Self.header($0, minute: Double($0)) }, to: world.inbox)
    let list = await openList(world, pages: 1, tracer: tracer)
    #expect(list.queryStarts == [1])

    try await world.write([Self.header(13, minute: 100)], to: world.inbox)
    await until { list.messages.count == 6 }
    await world.settle()

    #expect(list.queryStarts == [2])
    #expect(tracer.intervals(of: .listPage).map(\.beginValue) == [0, 0])
    #expect(tracer.intervals(of: .listPage).map(\.endValue) == [0, 0])
    expectEveryPageIntervalEndedOnce(tracer)
  }

  /// A read that fails ends the open interval; the retry has one of its own.
  @Test func aRetryAfterAFailedReadEndsEachListPageOnce() async throws {
    let tracer = RecordingTracer(now: { .zero })
    let world = try await World.make()
    try await world.write((1...7).map { Self.header($0, minute: Double($0)) }, to: world.inbox)
    try await world.store.writer.write { db in
      try db.execute(sql: "ALTER TABLE message RENAME TO message_away")
    }

    let list = MessageList(database: world.store, mailbox: world.inbox, tracer: tracer)
    await until { list.failure != nil }
    #expect(tracer.intervals(of: .listPage).map(\.endValue) == [0])
    expectEveryPageIntervalEndedOnce(tracer)

    try await world.store.writer.write { db in
      try db.execute(sql: "ALTER TABLE message_away RENAME TO message")
    }
    list.retry()
    #expect(tracer.openIntervals.map(\.point) == [.listPage])
    await until { list.messages.count == 7 }
    await world.settle()

    #expect(list.failure == nil)
    #expect(list.queryStarts == [2])
    #expect(tracer.intervals(of: .listPage).map(\.endValue) == [0, 0])
    expectEveryPageIntervalEndedOnce(tracer)
  }

  /// A value of a page's query that comes back from decoding after the query was replaced
  /// (here by a retry) is of a stale generation: it is not shown and ends no interval, and the
  /// replacing query's interval ends at its own first value.
  @Test func anAnswerOfAStaleGenerationEndsNoListPage() async throws {
    let holding = HoldingTracer()
    defer { holding.release() }
    let tracer = holding.recording
    let world = try await World.make()
    try await world.write((1...12).map { Self.header($0, minute: Double($0)) }, to: world.inbox)
    let list = await openList(
      world, pages: 2, tracer: holding, additionalCharsets: NoCharsets())
    let first = try #require(list.messages.first)
    let sixth = list.messages[5]
    #expect(tracer.openIntervals.isEmpty)

    // The first page's next value is held in its decoding, off the main actor.
    holding.arm()
    #expect(
      try await world.store.recordBodyStored(
        first.id, size: 1_000, downloadedAt: Date(), openedAt: nil))
    await holding.held()

    // Meanwhile every page's query fails, so the list closes; the store is mended, and the
    // retry starts a new query for each page.
    try await world.store.writer.write { db in
      try db.execute(sql: "ALTER TABLE message RENAME TO message_away")
      try db.execute(sql: "UPDATE mailbox SET accountId = accountId")
    }
    await until { list.failure != nil }
    try await world.store.writer.write { db in
      try db.execute(sql: "ALTER TABLE message_away RENAME TO message")
    }
    #expect(
      try await world.store.recordBodyStored(
        sixth.id, size: 1_000, downloadedAt: Date(), openedAt: nil))
    list.retry()
    // Open: the held decoding, and the retry's two pages.
    #expect(tracer.openIntervals.map(\.point) == [.listDecode, .listPage, .listPage])
    let retried = tracer.openIntervals.filter { $0.point == .listPage }

    // The held value goes on: a value of the first page's replaced query.
    holding.release()
    await holding.decodeEnded()
    await until {
      list.message(first.id)?.bodyState == .downloaded
        && list.message(sixth.id)?.bodyState == .downloaded
    }
    await world.settle()

    #expect(list.failure == nil)
    #expect(list.queryStarts == [2, 2])
    let records = tracer.records
    let heldEnd = try #require(
      records.firstIndex {
        $0.kind == .end && $0.point == .listDecode && $0.id == holding.heldID
      })
    let retriedBegins = records.indices.filter {
      records[$0].kind == .begin
        && retried.contains(TraceInterval(point: records[$0].point, id: records[$0].id))
    }
    #expect(retriedBegins.count == 2)
    #expect(retriedBegins.allSatisfy { $0 < heldEnd }, "the held value came back after the retry")
    // The first page's new interval ended at a value of its own query, decoded after the retry,
    // not at the held one.
    let firstPageEnd = try #require(
      records.firstIndex { $0.kind == .end && $0.point == .listPage && $0.id == retried[0].id })
    let decodedBefore = records[..<firstPageEnd].last { $0.kind == .end && $0.point == .listDecode }
    #expect(decodedBefore.map { $0.id != holding.heldID } == true)
    #expect(tracer.intervals(of: .listPage).map(\.endValue) == [0, 1, 0, 1])
    expectEveryPageIntervalEndedOnce(tracer)
  }

  // MARK: Opening the app, and reading

  /// The messages on the server, UIDs from 1 in this order; the last one is older than the
  /// retention period, so its body stays on the server until it is opened.
  static let fixtures: [(subject: String, age: Double, body: Data)] = [
    ("Newsletter", 1, ReadingTests.newsletter("Newsletter")),
    ("Newsletter 2", 1, ReadingTests.newsletter("Newsletter 2")),
    ("Plain", 1, plain),
    ("Nothing", 1, nothing),
    ("Old", 400, ReadingTests.old),
  ]

  static let plain = ReadingTests.wire(
    """
    From: carol@example.test
    Subject: Plain
    Content-Type: text/plain; charset=utf-8

    Some text.
    """)

  /// A message whose only part is an attachment: no body to show.
  static let nothing = ReadingTests.wire(
    """
    From: carol@example.test
    Subject: Nothing
    MIME-Version: 1.0
    Content-Type: application/octet-stream; name=data.bin
    Content-Transfer-Encoding: base64
    Content-Disposition: attachment; filename=data.bin

    AAECAw==
    """)

  /// A synced model on its own data directory, the inbox selected.
  @MainActor private struct Fixture {
    let directory: TemporaryDirectory
    let model: AppModel
    let list: MessageList

    var reader: MessageReader { model.reader }

    func id(_ subject: String) throws -> MessageID {
      try #require(list.messages.first { $0.header.subject == subject }).id
    }

    /// Stops sync and shows no mailbox, then removes the data directory.
    func close() async {
      await model.stopSync()
      model.selectMailbox(nil)
      directory.remove()
    }
  }

  private func synced(_ tracer: RecordingTracer) async throws -> Fixture {
    let directory = TemporaryDirectory()
    let server = servers.add(Self.host, password: "secret")
    for fixture in Self.fixtures {
      server.append(
        MessageHeader(
          uid: 1, subject: fixture.subject,
          receivedDate: servers.clock.now.addingTimeInterval(-fixture.age * Self.day),
          size: Int64(fixture.body.count)),
        body: fixture.body, to: "INBOX")
    }
    var environment = servers.environment(.directory(directory.url))
    environment.tracer = tracer
    let model = AppModel(environment: environment)
    await model.open()
    let form = model.makeAddAccountForm()
    form.emailAddress = "alice@example.test"
    form.host = Self.host
    form.password = "secret"
    await form.submit()
    guard case .added(let account) = form.state else {
      directory.remove()
      Issue.record("not added: \(form.state)")
      throw CancellationError()
    }
    await model.startSync()
    // The recent bodies are downloaded after the first pass; the old one stays on the server.
    await until { (model.syncStatus.accounts[account.id]?.bodies.completedRuns ?? 0) >= 1 }
    await until { model.mailboxes[account.id]?.first?.totalCount == Self.fixtures.count }
    let inbox = try #require(model.mailboxes[account.id]?.first)
    model.selectMailbox(inbox.id)
    let list = try #require(model.messageList)
    await until { !list.isLoading }
    return Fixture(directory: directory, model: model, list: list)
  }

  /// Returns once no read is under way.
  private func settled(_ reader: MessageReader) async {
    await until { reader.readsUnderWay == 0 }
  }

  static let readingPoints: Set<TracePoint> = [
    .messageOpen, .messageRead, .bodyFetch, .messageParse, .htmlSanitize, .documentBuild,
  ]

  /// The reading marks recorded, as kind and point, in order.
  static func readingMarks(_ tracer: RecordingTracer) -> [String] {
    tracer.records.filter { readingPoints.contains($0.point) }.map {
      "\($0.kind) \($0.point.name)"
    }
  }

  @Test func openingTheAppMarksTheStoreTheAccountsAndTheSidebar() async throws {
    let tracer = RecordingTracer(now: { .zero })
    let fixture = try await synced(tracer)

    #expect(tracer.intervals(of: .storeOpen).count == 1)
    let reads = tracer.intervals(of: .accountsRead)
    // At the open (none yet), then after the account was added.
    #expect(reads.map(\.endValue) == [0, 1])
    #expect(tracer.records(of: .sidebarShown).count == 1)
    #expect(tracer.records(of: .sidebarShown).first?.kind == .event)
    #expect(tracer.intervals(of: .syncPass).count >= 1)
    #expect(tracer.intervals(of: .listPage).map(\.beginValue) == [0])

    await fixture.close()
    #expect(tracer.openIntervals.isEmpty, "open: \(tracer.openIntervals)")
  }

  @Test func openingAMessageMarksItsReadInOrder() async throws {
    let tracer = RecordingTracer(now: { .zero })
    let fixture = try await synced(tracer)
    let reader = fixture.reader
    let id = try fixture.id("Newsletter")
    tracer.removeAll()

    fixture.model.selectMessage(id)
    await settled(reader)
    #expect(reader.message?.id == id)
    #expect(
      Self.readingMarks(tracer) == [
        "begin message.open", "begin message.read", "begin body.fetch", "end body.fetch",
        "begin message.parse", "end message.parse", "begin html.sanitize", "end html.sanitize",
        "begin document.build", "end document.build", "end message.read",
      ])
    let body = try #require(tracer.intervals(of: .bodyFetch).first)
    #expect(body.endValue == Self.fixtures[0].body.count)
    #expect(tracer.intervals(of: .messageParse).first?.beginValue == body.endValue)
    #expect((tracer.intervals(of: .htmlSanitize).first?.beginValue ?? 0) > 0)
    let document = try #require(reader.message?.document)
    #expect(tracer.intervals(of: .documentBuild).first?.endValue == document.utf8.count)

    // The web view has shown it: the open ends, rendered.
    #expect(tracer.openIntervals.map(\.point) == [.messageOpen])
    reader.rendered(id)
    #expect(tracer.intervals(of: .messageOpen).map(\.endValue) == [0])
    // Rendered again (a reload): nothing more.
    reader.rendered(id)
    #expect(tracer.records(of: .messageOpen).count == 2)

    // Plain text: no sanitising.
    tracer.removeAll()
    let plain = try fixture.id("Plain")
    fixture.model.selectMessage(plain)
    await settled(reader)
    reader.rendered(plain)
    #expect(
      Self.readingMarks(tracer) == [
        "begin message.open", "begin message.read", "begin body.fetch", "end body.fetch",
        "begin message.parse", "end message.parse", "begin document.build",
        "end document.build", "end message.read", "end message.open",
      ])

    await fixture.close()
    #expect(tracer.openIntervals.isEmpty, "open: \(tracer.openIntervals)")
  }

  @Test func anOpenReplacedFailedOrEmptyEndsWithWhy() async throws {
    let tracer = RecordingTracer(now: { .zero })
    let fixture = try await synced(tracer)
    let reader = fixture.reader
    let first = try fixture.id("Newsletter")
    let second = try fixture.id("Newsletter 2")
    tracer.removeAll()

    // Replaced by another message before it was rendered.
    fixture.model.selectMessage(first)
    fixture.model.selectMessage(second)
    await settled(reader)
    #expect(tracer.intervals(of: .messageOpen).map(\.endValue) == [2])
    // The first one's document is no longer shown: its rendering ends nothing.
    reader.rendered(first)
    #expect(tracer.intervals(of: .messageOpen).count == 1)
    reader.rendered(second)
    #expect(tracer.intervals(of: .messageOpen).map(\.endValue) == [2, 0])

    // Loaded again with its images (the same message, kept shown meanwhile): a new open,
    // which the document still shown does not end.
    tracer.removeAll()
    reader.loadRemoteImagesOnce()
    reader.rendered(second)
    #expect(tracer.intervals(of: .messageOpen).isEmpty)
    await settled(reader)
    reader.rendered(second)
    #expect(tracer.intervals(of: .messageOpen).map(\.endValue) == [0])

    // No body to show: it ends once read.
    tracer.removeAll()
    let nothing = try fixture.id("Nothing")
    fixture.model.selectMessage(nothing)
    await settled(reader)
    #expect(reader.message?.id == nothing)
    #expect(reader.message?.document == nil)
    #expect(tracer.intervals(of: .messageOpen).map(\.endValue) == [1])

    // A read that fails (its body is not stored, and no server answers).
    await fixture.model.stopSync()
    servers.setAnswering(false, at: Self.host)
    tracer.removeAll()
    let old = try fixture.id("Old")
    fixture.model.selectMessage(old)
    await until { reader.readsUnderWay == 0 && fixture.model.actionsUnderWay == 0 }
    guard case .failed = reader.state else {
      Issue.record("not failed: \(reader.state)")
      await fixture.close()
      return
    }
    #expect(tracer.intervals(of: .messageOpen).map(\.endValue) == [1])
    #expect(tracer.intervals(of: .bodyFetch).map(\.endValue) == [0])
    #expect(tracer.records(of: .documentBuild).isEmpty)
    #expect(tracer.openIntervals.isEmpty, "open: \(tracer.openIntervals)")

    // Shown, then nothing selected: replaced.
    tracer.removeAll()
    fixture.model.selectMessage(first)
    await settled(reader)
    fixture.model.selectMessage(nil)
    #expect(tracer.intervals(of: .messageOpen).map(\.endValue) == [2])

    await fixture.close()
    #expect(tracer.openIntervals.isEmpty, "open: \(tracer.openIntervals)")
  }

  @Test func aReaderWithoutAnEngineEndsTheOpenAsFailed() {
    let tracer = RecordingTracer(now: { .zero })
    let reader = MessageReader(copies: AttachmentCopies(root: nil), tracer: tracer)

    reader.show(MessageID(rawValue: 1))

    #expect(tracer.intervals(of: .messageOpen).map(\.endValue) == [1])
    #expect(tracer.openIntervals.isEmpty)
  }

  /// The reading view keeps its web view when a read gives the document it shows (the same
  /// message and remote-image choice, ``DocumentIdentity``): no rendering follows, so the read
  /// ends its open itself, before any next read.
  @Test func aDocumentReadAgainAsItIsShownEndsItsOpenAsAlreadyShown() async throws {
    let tracer = RecordingTracer(now: { .zero })
    let fixture = try await synced(tracer)
    let reader = fixture.reader
    let id = try fixture.id("Newsletter")
    fixture.model.selectMessage(id)
    await settled(reader)
    reader.rendered(id)
    // Its images loaded once: another document, which a new web view renders.
    reader.loadRemoteImagesOnce()
    await settled(reader)
    #expect(reader.message?.remoteImagesLoaded == true)
    #expect(tracer.openIntervals.map(\.point) == [.messageOpen])
    reader.rendered(id)
    #expect(tracer.intervals(of: .messageOpen).map(\.endValue) == [0, 0])
    tracer.removeAll()

    // Then always from its sender: read again, with its images loaded as shown.
    await reader.alwaysLoadRemoteImages()
    await settled(reader)
    #expect(reader.message?.remoteImagesLoaded == true)
    #expect(tracer.intervals(of: .messageOpen).map(\.endValue) == [3])
    #expect(tracer.openIntervals.isEmpty, "open: \(tracer.openIntervals)")
    // A late rendering of the document shown ends nothing more.
    reader.rendered(id)
    #expect(tracer.records(of: .messageOpen).count == 2)

    await fixture.close()
    #expect(tracer.records(of: .messageOpen).count == 2)
    #expect(tracer.openIntervals.isEmpty, "open: \(tracer.openIntervals)")
  }

  /// A document the reading view cannot show (its content rules failed to compile, or the web
  /// view failed to load it) ends its open as failed, once it is read; never before.
  @Test func aDocumentNotShownEndsItsOpenAsFailed() async throws {
    let tracer = RecordingTracer(now: { .zero })
    let fixture = try await synced(tracer)
    let reader = fixture.reader
    let id = try fixture.id("Newsletter")
    let other = try fixture.id("Newsletter 2")
    tracer.removeAll()

    fixture.model.selectMessage(id)
    // Still being read: not ended (the document shown, if any, is not this read's).
    reader.documentNotShown(id)
    #expect(tracer.intervals(of: .messageOpen).isEmpty)
    await settled(reader)
    // Another message's document ends nothing.
    reader.documentNotShown(other)
    #expect(tracer.intervals(of: .messageOpen).isEmpty)
    reader.documentNotShown(id)
    #expect(tracer.intervals(of: .messageOpen).map(\.endValue) == [1])
    reader.documentNotShown(id)
    reader.rendered(id)
    #expect(tracer.records(of: .messageOpen).count == 2)

    // The next read is not ended as replaced by its predecessor's end.
    fixture.model.selectMessage(other)
    await settled(reader)
    reader.rendered(other)
    #expect(tracer.intervals(of: .messageOpen).map(\.endValue) == [1, 0])

    await fixture.close()
    #expect(tracer.openIntervals.isEmpty, "open: \(tracer.openIntervals)")
  }

  // MARK: The launch

  /// With accounts, the launch ends when every account has its mailboxes, right at
  /// `sidebar.shown`; the measurement mode's environment selects the first account's inbox then
  /// (the first added, of two), and does not sync.
  @Test func aLaunchWithAccountsEndsAtTheSidebar() async throws {
    let tracer = RecordingTracer(now: { .zero })
    let fixture = try await synced(tracer)
    let other = "imap.other.test"
    let otherServer = servers.add(other, password: "secret")
    otherServer.append(
      MessageHeader(uid: 1, subject: "Other", receivedDate: servers.clock.now, size: 3),
      body: ReadingTests.wire("Subject: Other\n\nHi."), to: "INBOX")
    let form = fixture.model.makeAddAccountForm()
    form.emailAddress = "bob@example.test"
    form.host = other
    form.password = "secret"
    await form.submit()
    guard case .added(let bob) = form.state else {
      Issue.record("not added: \(form.state)")
      await fixture.close()
      return
    }
    await until { fixture.model.mailboxes[bob.id]?.isEmpty == false }
    let accounts = fixture.model.accounts
    #expect(accounts.count == 2)
    await fixture.model.stopSync()
    tracer.removeAll()

    var environment = servers.environment(.directory(fixture.directory.url))
    environment.tracer = tracer
    environment.selectsFirstInbox = true
    let model = AppModel(environment: environment, launch: tracer.begin(.launch))
    await model.open()
    await until { model.messageList.map { !$0.isLoading } ?? false }

    #expect(tracer.intervals(of: .launch).map(\.endValue) == [0])
    let records = tracer.records
    let end = try #require(records.firstIndex { $0.point == .launch && $0.kind == .end })
    #expect(records[end - 1].point == .sidebarShown)
    let selected = try #require(model.messageList?.mailbox)
    #expect(selected.accountID == accounts.first?.id)
    #expect(selected.role == .inbox)
    #expect(model.selectedMailboxID == selected.id)
    #expect(model.syncState == .notStarted)
    // The milestones the model gives (the window and the first row are the views').
    #expect(
      Set(MeasurementLaunch.milestones(records).keys) == [.storeOpen, .sidebar, .firstPage])

    model.selectMailbox(nil)
    await fixture.close()
    #expect(tracer.records(of: .launch).count == 2)
  }

  /// Without the measurement mode, nothing is selected at launch.
  @Test func aLaunchSelectsNoMailboxForUsers() async throws {
    let tracer = RecordingTracer(now: { .zero })
    let fixture = try await synced(tracer)
    await fixture.model.stopSync()

    var environment = servers.environment(.directory(fixture.directory.url))
    environment.tracer = tracer
    let model = AppModel(environment: environment)
    await model.open()
    await until { !model.mailboxes.isEmpty }
    #expect(model.selectedMailboxID == nil)
    #expect(model.messageList == nil)

    await fixture.close()
  }

  /// A first launch, with no account: it ends once the store is open with none (the sidebar
  /// offers to add one); adding one later ends nothing more.
  @Test func aLaunchWithNoAccountEndsWhenTheStoreOpensEmpty() async {
    let tracer = RecordingTracer(now: { .zero })
    _ = servers.add(Self.host, password: "secret")
    var environment = servers.environment()
    environment.tracer = tracer
    let model = AppModel(environment: environment, launch: tracer.begin(.launch))

    await model.open()

    #expect(model.storeState == .open)
    #expect(model.accounts.isEmpty)
    #expect(tracer.intervals(of: .launch).map(\.endValue) == [1])
    #expect(tracer.records(of: .sidebarShown).isEmpty)
    #expect(tracer.openIntervals.isEmpty, "open: \(tracer.openIntervals)")

    let form = model.makeAddAccountForm()
    form.emailAddress = "alice@example.test"
    form.host = Self.host
    form.password = "secret"
    await form.submit()
    await until { !model.mailboxes.isEmpty }
    #expect(tracer.records(of: .sidebarShown).count == 1)
    #expect(tracer.records(of: .launch).count == 2)
  }

  @Test func aLaunchWhoseStoreCannotBeOpenedEndsAsFailed() async {
    let tracer = RecordingTracer(now: { .zero })
    var environment = servers.environment(.unavailable(reason: "no store here"))
    environment.tracer = tracer
    let model = AppModel(environment: environment, launch: tracer.begin(.launch))

    await model.open()
    await model.open()

    guard case .failed = model.storeState else {
      Issue.record("not failed: \(model.storeState)")
      return
    }
    #expect(tracer.intervals(of: .launch).map(\.endValue) == [2])
    #expect(tracer.records(of: .launch).count == 2)
  }

  @Test func aModelGoneBeforeItsLaunchEndedEndsIt() {
    let tracer = RecordingTracer(now: { .zero })
    var environment = servers.environment()
    environment.tracer = tracer
    do {
      let model = AppModel(environment: environment, launch: tracer.begin(.launch))
      #expect(model.storeState == .closed)
    }
    #expect(tracer.intervals(of: .launch).map(\.endValue) == [3])
    // A model given no launch interval ends none.
    tracer.removeAll()
    do {
      let model = AppModel(environment: environment)
      #expect(model.storeState == .closed)
    }
    #expect(tracer.records.isEmpty)
  }
}

/// Knows no charset: decoding stored headers with it changes nothing, but runs.
private struct NoCharsets: CharsetDecoder {
  func decode(_ bytes: [UInt8], charset: String) -> String? { nil }
}

/// A recording tracer that, once armed, holds the next `list.decode` at its begin, on the
/// thread that decodes (off the main actor), until ``release()``: so that a test can act while
/// a page's value is on its way to the list. Only that thread waits, and only for that one mark.
private final class HoldingTracer: Tracer {
  private struct State {
    var armed = false
    var released = false
    var heldID: UInt64?
    var decodeEnded = false
  }

  let recording = RecordingTracer(now: { .zero })
  private let state = Mutex(State())
  private let going = DispatchSemaphore(value: 0)
  private let heldSignal = AsyncStream.makeStream(of: Void.self)
  private let endedSignal = AsyncStream.makeStream(of: Void.self)

  /// The interval of the `list.decode` held.
  var heldID: UInt64? { state.withLock { $0.heldID } }

  /// Holds the next `list.decode`.
  func arm() { state.withLock { $0.armed = true } }

  /// Returns once a `list.decode` is held.
  func held() async {
    for await _ in heldSignal.stream { break }
  }

  /// Lets the held `list.decode` go on; does nothing the second time.
  func release() {
    let first = state.withLock { state in
      defer { state.released = true }
      return !state.released
    }
    if first { going.signal() }
  }

  /// Returns once the held `list.decode` has ended.
  func decodeEnded() async {
    if state.withLock({ $0.decodeEnded }) { return }
    for await _ in endedSignal.stream { break }
  }

  func begin(_ point: TracePoint, value: Int) -> TraceInterval {
    let interval = recording.begin(point, value: value)
    guard point == .listDecode else { return interval }
    let hold = state.withLock { state in
      guard state.armed else { return false }
      state.armed = false
      state.heldID = interval.id
      return true
    }
    if hold {
      heldSignal.continuation.yield()
      going.wait()
    }
    return interval
  }

  func end(_ interval: TraceInterval, value: Int) {
    recording.end(interval, value: value)
    let held = state.withLock { state in
      guard interval.point == .listDecode, interval.id == state.heldID else { return false }
      state.decodeEnded = true
      return true
    }
    if held { endedSignal.continuation.yield() }
  }

  func event(_ point: TracePoint, value: Int) {
    recording.event(point, value: value)
  }
}
