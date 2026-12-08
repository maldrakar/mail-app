import Foundation
import MailContent
import MailModel
import MailProviderTestSupport
import MailStore
import MailTrace
import Testing

@testable import MailAppModel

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
    _ world: World, pages: Int, tracer: RecordingTracer,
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

    let updates = tracer.intervals(of: .listUpdate)
    #expect(updates.map(\.beginValue) == [1])
    #expect(updates.map(\.endValue) == [1])
    #expect(tracer.records(of: .listRebuild).isEmpty)
    #expect(tracer.records(of: .listPage).isEmpty, "no query was restarted")
    #expect(tracer.openIntervals.isEmpty)
  }

  @Test func aNewHeaderGivesListRebuild() async throws {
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
    #expect(tracer.records(of: .listUpdate).isEmpty)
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
}

/// Knows no charset: decoding stored headers with it changes nothing, but runs.
private struct NoCharsets: CharsetDecoder {
  func decode(_ bytes: [UInt8], charset: String) -> String? { nil }
}
