import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import MailSync
import Synchronization
import Testing

@testable import MailAppModel

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// The reading view's model: a selected message read through the engine, fetched on demand
/// when its body is not stored, its remote images as the user set for its sender (0009), its
/// attachments opened from temporary copies or saved. On a store in a temporary data directory
/// (bodies are files next to the database) and a fake server, with sync on a clock only the
/// test moves.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ReadingTests {
  private let servers = Servers()
  private static let host = "imap.example.test"
  private static let day: TimeInterval = 86_400

  static let attachmentBytes = Data((0..<3_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })

  /// The messages on the server, UIDs from 1 in this order; the last one is older than the
  /// retention period, so its body stays on the server until it is opened.
  static let fixtures: [(subject: String, age: Double, body: Data)] = [
    ("Newsletter", 1, newsletter("Newsletter")),
    ("Newsletter 2", 1, newsletter("Newsletter 2")),
    ("Files", 1, withAttachments),
    ("Two senders", 1, twoSenders),
    ("Old", 400, old),
  ]

  static func newsletter(_ subject: String) -> Data {
    wire(
      """
      From: News <News@Example.COM>
      To: alice@example.test
      Subject: \(subject)
      MIME-Version: 1.0
      Content-Type: text/html; charset=utf-8

      <p>Hello <b>reader</b> <img src="https://img.example/pixel.png" alt="pixel"></p>
      """)
  }

  static let withAttachments = wire(
    """
    From: bob@example.test
    Subject: Files
    MIME-Version: 1.0
    Content-Type: multipart/mixed; boundary=mix

    --mix
    Content-Type: text/plain; charset=utf-8

    Two files.
    --mix
    Content-Type: application/octet-stream; name=data.bin
    Content-Transfer-Encoding: base64
    Content-Disposition: attachment; filename=data.bin

    \(attachmentBytes.base64EncodedString(options: .lineLength76Characters))
    --mix
    Content-Type: application/x-sh; name=".install.command"
    Content-Disposition: attachment; filename=".install.command"

    echo hi
    --mix--
    """)

  static let twoSenders = wire(
    """
    From: news@example.com, other@example.com
    Subject: Two senders
    Content-Type: text/html; charset=utf-8

    <p>Hi <img src="https://img.example/pixel.png"></p>
    """)

  static let old = wire(
    """
    From: carol@example.test
    Subject: Old
    Content-Type: text/plain; charset=utf-8

    An old <message> & its text.
    """)

  static func wire(_ text: String) -> Data {
    Data((text.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n").utf8)
  }

  /// A synced model on its own data directory, the inbox selected.
  @MainActor private struct Fixture {
    let directory: TemporaryDirectory
    let model: AppModel
    let server: FakeMailServer
    let list: MessageList

    var reader: MessageReader { model.reader }
    var openedAttachments: URL {
      directory.url.appendingPathComponent("Opened Attachments.noindex", isDirectory: true)
    }

    func id(_ subject: String) throws -> MessageID {
      try #require(list.messages.first { $0.header.subject == subject }).id
    }

    var fetchedBodies: [UInt32] {
      server.calls.compactMap { if case .fetchBody(_, let uid) = $0 { uid } else { nil } }
    }
  }

  private func synced() async throws -> Fixture {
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
    environment.openedAttachmentsDirectory = directory.url.appendingPathComponent(
      "Opened Attachments.noindex", isDirectory: true)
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
    return Fixture(directory: directory, model: model, server: server, list: list)
  }

  /// Returns once no read is under way, with the loaded message.
  private func settled(_ reader: MessageReader) async throws -> ReadingMessage {
    await until { reader.readsUnderWay == 0 }
    return try #require(reader.message, "not loaded: \(reader.state)")
  }

  // MARK: Reading

  @Test func aStoredMessageIsShownWithoutFetchingItsBody() async throws {
    let fixture = try await synced()
    defer { fixture.directory.remove() }
    let reader = fixture.reader
    let id = try fixture.id("Newsletter")
    let fetched = fixture.fetchedBodies

    fixture.model.selectMessage(id)
    #expect(fixture.list.selection == id)
    guard case .loading(id, _) = reader.state else {
      Issue.record("not loading: \(reader.state)")
      return
    }
    let message = try await settled(reader)
    #expect(message.id == id)
    #expect(message.subject == "Newsletter")
    #expect(message.from.count == 1)
    #expect(message.from.first?.contains("News@Example.COM") == true)
    #expect(message.to == ["alice@example.test"])
    #expect(message.isHTML)
    let document = try #require(message.document)
    #expect(document.contains("<b>reader</b>"))
    #expect(document.contains(ReadingDocument.head(remoteImages: false)))
    #expect(message.attachments.isEmpty)
    #expect(fixture.fetchedBodies == fetched, "read from the store")
    // Opening it marked it read (`ActionTests` covers how).

    // Selecting the same message again keeps it; selecting none, or another mailbox, empties
    // the view.
    fixture.model.selectMessage(id)
    #expect(reader.readsUnderWay == 0)
    fixture.model.selectMessage(nil)
    guard case .empty = reader.state else {
      Issue.record("not empty: \(reader.state)")
      return
    }
    fixture.model.selectMessage(id)
    _ = try await settled(reader)
    fixture.model.selectMailbox(nil)
    guard case .empty = reader.state else {
      Issue.record("not empty: \(reader.state)")
      return
    }
  }

  @Test func aMessageNotStoredIsFetchedWhenOpened() async throws {
    let fixture = try await synced()
    defer { fixture.directory.remove() }
    #expect(fixture.fetchedBodies.sorted() == [1, 2, 3, 4], "the old body stays on the server")
    let id = try fixture.id("Old")

    fixture.model.selectMessage(id)
    let message = try await settled(fixture.reader)
    #expect(fixture.fetchedBodies.filter { $0 == 5 }.count == 1)
    #expect(!message.isHTML)
    let document = try #require(message.document)
    #expect(document.contains("An old &lt;message&gt; &amp; its text."))
    #expect(document.contains(ReadingDocument.head(remoteImages: false)))
  }

  @Test func aMessageNotStoredFailsOfflineAndCanBeTriedAgain() async throws {
    let fixture = try await synced()
    defer { fixture.directory.remove() }
    await fixture.model.stopSync()
    let id = try fixture.id("Old")
    servers.setAnswering(false, at: Self.host)

    // Opening the message also marks it read, and with sync stopped that action sends the
    // change itself, on a session of its own, while the body is being fetched: either may sign
    // in first, and both fail offline.
    fixture.model.selectMessage(id)
    await until { fixture.reader.readsUnderWay == 0 && fixture.model.actionsUnderWay == 0 }
    guard case .failed(id, let failure) = fixture.reader.state else {
      Issue.record("not failed: \(fixture.reader.state)")
      return
    }
    #expect(failure.kind == .notAvailableOffline)
    #expect(!fixture.fetchedBodies.contains(5))

    servers.setAnswering(true, at: Self.host)
    fixture.reader.retry()
    let message = try await settled(fixture.reader)
    #expect(message.id == id)
    #expect(fixture.fetchedBodies.contains(5))
  }

  /// How a read that another one replaced is started, before the other message is selected.
  enum StaleRead: CaseIterable {
    /// Selecting the message.
    case select
    /// Trying again after its read failed.
    case retry
    /// Loading its remote images once.
    case loadImagesOnce
  }

  @Test(arguments: StaleRead.allCases, [false, true])
  func aReadThatAnotherReplacedIsDropped(started: StaleRead, fails: Bool) async throws {
    let fixture = try await synced()
    defer { fixture.directory.remove() }
    await fixture.model.stopSync()
    let reader = fixture.reader
    let engine = try #require(reader.engine)
    let first = try fixture.id("Newsletter")
    let second = try fixture.id("Files")
    // The first read runs to its end however it is cancelled, as a fetch that does not notice
    // cancellation would, and its result (or failure) waits until after the second message
    // is shown.
    let held = Held(fails: fails)
    switch started {
    case .select:
      reader.engine = held.reading(engine)
      fixture.model.selectMessage(first)
    case .retry:
      reader.engine = Held(fails: true, open: true).reading(engine)
      fixture.model.selectMessage(first)
      await until { reader.readsUnderWay == 0 }
      reader.engine = held.reading(engine)
      reader.retry()
    case .loadImagesOnce:
      fixture.model.selectMessage(first)
      _ = try await settled(reader)
      reader.engine = held.reading(engine)
      reader.loadRemoteImagesOnce()
    }
    await held.gate.waitForArrivals(1)
    reader.engine = engine

    fixture.model.selectMessage(second)
    await until { reader.readsUnderWay == 1 }
    #expect(reader.message?.id == second)

    held.gate.open()
    await until { reader.readsUnderWay == 0 }
    #expect(reader.message?.id == second, "not dropped: \(reader.state)")
    #expect(reader.messageID == second)
  }

  @Test func progressOfAReadThatAnotherReplacedIsDropped() async throws {
    let fixture = try await synced()
    defer { fixture.directory.remove() }
    await fixture.model.stopSync()
    let reader = fixture.reader
    let engine = try #require(reader.engine)
    let first = try fixture.id("Newsletter")
    let second = try fixture.id("Files")

    let firstRead = Held(fails: false)
    reader.engine = firstRead.reading(engine)
    fixture.model.selectMessage(first)
    await firstRead.gate.waitForArrivals(1)
    // The second read is held too, so the view still shows its progress when the first one's
    // progress arrives.
    let secondRead = Held(fails: false)
    reader.engine = secondRead.reading(engine)
    fixture.model.selectMessage(second)
    await secondRead.gate.waitForArrivals(1)

    firstRead.report(BodyProgress(receivedBytes: 1_000, expectedBytes: 2_000))
    await until { reader.progressReports == 1 }
    guard case .loading(second, nil) = reader.state else {
      Issue.record("not loading the second message without progress: \(reader.state)")
      firstRead.gate.open()
      secondRead.gate.open()
      return
    }
    // The second read's own progress is shown.
    secondRead.report(BodyProgress(receivedBytes: 5, expectedBytes: 10))
    await until { reader.progressReports == 2 }
    guard case .loading(second, .some(let progress)) = reader.state else {
      Issue.record("no progress: \(reader.state)")
      firstRead.gate.open()
      secondRead.gate.open()
      return
    }
    #expect(progress.receivedBytes == 5)

    firstRead.gate.open()
    secondRead.gate.open()
    let message = try await settled(reader)
    #expect(message.id == second)
  }

  @Test(arguments: [true, false], [false, true])
  func aSenderSettingThatEndsAfterAnotherMessageIsShownLeavesItAlone(
    allowing: Bool, fails: Bool
  ) async throws {
    let fixture = try await synced()
    defer { fixture.directory.remove() }
    await fixture.model.stopSync()
    let reader = fixture.reader
    let engine = try #require(reader.engine)
    let first = try fixture.id("Newsletter")
    let second = try fixture.id("Files")
    fixture.model.selectMessage(first)
    _ = try await settled(reader)
    if !allowing {
      await reader.alwaysLoadRemoteImages()
      _ = try await settled(reader)
      #expect(reader.message?.offersSenderOptOut == true)
    }

    let held = Held(fails: fails)
    reader.engine = held.setting(engine)
    let change = Task {
      if allowing {
        await reader.alwaysLoadRemoteImages()
      } else {
        await reader.stopLoadingRemoteImages()
      }
    }
    await held.gate.waitForArrivals(1)
    reader.engine = engine
    fixture.model.selectMessage(second)
    _ = try await settled(reader)

    held.gate.open()
    await change.value
    #expect(reader.settingChangesEnded == (allowing ? 1 : 2))
    // Neither a read of the first message again nor the failure.
    #expect(reader.readsUnderWay == 0)
    #expect(reader.message?.id == second, "\(reader.state)")
    #expect(reader.settingFailure == nil)
  }

  // MARK: Remote images

  @Test func blockedImagesOfferTheSenderOptIn() async throws {
    let fixture = try await synced()
    defer { fixture.directory.remove() }
    fixture.model.selectMessage(try fixture.id("Newsletter"))
    let message = try await settled(fixture.reader)

    #expect(message.imagesBlocked)
    #expect(message.blockedRemoteImages == 1)
    #expect(!message.remoteImagesLoaded)
    #expect(message.sender?.address == "News@example.com")
    #expect(message.offersSenderOptIn)
    #expect(!message.offersSenderOptOut)
    let document = try #require(message.document)
    #expect(!document.contains("img.example"))
    #expect(document.contains(ReadingDocument.contentSecurityPolicy(remoteImages: false)))
  }

  @Test func theSenderOptInLoadsImagesOfThatSenderFromNowOn() async throws {
    let fixture = try await synced()
    defer { fixture.directory.remove() }
    let reader = fixture.reader
    let first = try fixture.id("Newsletter")
    fixture.model.selectMessage(first)
    _ = try await settled(reader)

    await reader.alwaysLoadRemoteImages()
    var message = try await settled(reader)
    #expect(reader.settingFailure == nil)
    #expect(message.id == first)
    #expect(message.remoteImagesLoaded)
    #expect(message.senderAllowsRemoteImages)
    #expect(!message.imagesBlocked)
    #expect(!message.offersSenderOptIn)
    #expect(message.offersSenderOptOut)
    var document = try #require(message.document)
    #expect(document.contains("https://img.example/pixel.png"))
    #expect(document.contains(ReadingDocument.contentSecurityPolicy(remoteImages: true)))

    // The next message of that sender has them at once.
    fixture.model.selectMessage(try fixture.id("Newsletter 2"))
    message = try await settled(reader)
    #expect(message.subject == "Newsletter 2")
    #expect(message.remoteImagesLoaded)
    #expect(message.offersSenderOptOut)

    // And stopping it blocks them again, for every message of the sender.
    await reader.stopLoadingRemoteImages()
    message = try await settled(reader)
    #expect(message.imagesBlocked)
    #expect(!message.senderAllowsRemoteImages)
    fixture.model.selectMessage(first)
    message = try await settled(reader)
    #expect(message.imagesBlocked)
    document = try #require(message.document)
    #expect(!document.contains("img.example"))
  }

  @Test func loadingImagesOnceLeavesTheSenderSettingAlone() async throws {
    let fixture = try await synced()
    defer { fixture.directory.remove() }
    let reader = fixture.reader
    let first = try fixture.id("Newsletter")
    fixture.model.selectMessage(first)
    _ = try await settled(reader)

    reader.loadRemoteImagesOnce()
    // The message stays shown while it is read again.
    #expect(reader.message?.id == first)
    var message = try await settled(reader)
    #expect(message.remoteImagesLoaded)
    #expect(!message.senderAllowsRemoteImages)
    #expect(!message.offersSenderOptOut)
    let document = try #require(message.document)
    #expect(document.contains("https://img.example/pixel.png"))

    fixture.model.selectMessage(try fixture.id("Newsletter 2"))
    message = try await settled(reader)
    #expect(message.imagesBlocked)
    fixture.model.selectMessage(first)
    message = try await settled(reader)
    #expect(message.imagesBlocked, "once was for that time only")
  }

  @Test func aMessageWithoutASingleSenderOffersNoOptIn() async throws {
    let fixture = try await synced()
    defer { fixture.directory.remove() }
    let reader = fixture.reader
    fixture.model.selectMessage(try fixture.id("Two senders"))
    var message = try await settled(reader)
    #expect(message.imagesBlocked)
    #expect(message.sender == nil)
    #expect(!message.offersSenderOptIn)
    #expect(message.from.count == 2)

    await reader.alwaysLoadRemoteImages()
    #expect(reader.readsUnderWay == 0)
    message = try await settled(reader)
    #expect(message.imagesBlocked)

    // Loading once still works.
    reader.loadRemoteImagesOnce()
    message = try await settled(reader)
    #expect(message.remoteImagesLoaded)
  }

  // MARK: Attachments

  @Test func attachmentsAreListedCopiedOwnerOnlyAndSaved() async throws {
    let fixture = try await synced()
    defer { fixture.directory.remove() }
    let reader = fixture.reader
    fixture.model.selectMessage(try fixture.id("Files"))
    let message = try await settled(reader)

    #expect(message.attachments.map(\.name) == ["data.bin", "install.command"])
    #expect(
      message.attachments.map(\.mediaType) == ["application/octet-stream", "application/x-sh"])
    #expect(message.attachments.map(\.id) == [0, 1])
    #expect(message.attachments[0].opensInDefaultApp)
    #expect(!message.attachments[1].opensInDefaultApp, "a shell command is not opened")
    let data = message.attachments[0]

    // A temporary copy: owner-only, in a folder of its own inside the app's folder for them.
    let copy = try await reader.temporaryCopy(of: data)
    #expect(try Data(contentsOf: copy) == Self.attachmentBytes)
    #expect(copy.lastPathComponent == "data.bin")
    let folder = copy.deletingLastPathComponent()
    #expect(
      folder.deletingLastPathComponent().standardizedFileURL.path
        == fixture.openedAttachments.standardizedFileURL.path)
    #expect(try permissions(atPath: copy.path) == 0o600)
    #expect(try permissions(atPath: folder.path) == 0o700)
    #expect(try permissions(atPath: fixture.openedAttachments.path) == 0o700)
    let second = try await reader.temporaryCopy(of: data)
    #expect(second != copy)
    // Another copy of the app's folder: gone with the leftovers, kept by a removal of this
    // model's own copies.
    let theirs = fixture.openedAttachments.appendingPathComponent("theirs", isDirectory: true)
    try FileManager.default.createDirectory(at: theirs, withIntermediateDirectories: false)
    reader.copies.removeLeftovers()
    #expect(!FileManager.default.fileExists(atPath: theirs.path))
    #expect(try Data(contentsOf: copy) == Self.attachmentBytes)
    #expect(try Data(contentsOf: second) == Self.attachmentBytes)
    try FileManager.default.createDirectory(at: theirs, withIntermediateDirectories: false)
    reader.copies.removeOwn()
    #expect(!FileManager.default.fileExists(atPath: copy.path))
    #expect(!FileManager.default.fileExists(atPath: second.path))
    #expect(FileManager.default.fileExists(atPath: theirs.path))
    // Sync runs, so the model holds the lock: everything goes when the app quits.
    #expect(fixture.model.syncState == .running)
    fixture.model.removeOpenedAttachmentCopies()
    #expect(!FileManager.default.fileExists(atPath: fixture.openedAttachments.path))

    // Saved where the user chose.
    let saved = fixture.directory.url.appendingPathComponent("saved.bin")
    #expect(ConfirmedItem(at: saved) == .nothing)
    try await reader.save(data, to: saved, replacing: .nothing)
    #expect(try Data(contentsOf: saved) == Self.attachmentBytes)
    #expect(try permissions(atPath: saved.path) == 0o600)

    // Never over a file the user did not choose to replace: one that appeared after the save
    // was confirmed.
    let other = fixture.directory.url.appendingPathComponent("other.bin")
    try Data("theirs".utf8).write(to: other)
    await #expect(throws: AttachmentFailure.self) {
      try await reader.save(data, to: other, replacing: .nothing)
    }
    #expect(try Data(contentsOf: other) == Data("theirs".utf8))

    // The file chosen to be replaced is: noted twice, untouched in between, it is the same.
    let chosen = ConfirmedItem(at: other)
    guard case .file = chosen else {
      Issue.record("not a file: \(chosen)")
      return
    }
    #expect(ConfirmedItem(at: other) == chosen)
    try await reader.save(data, to: other, replacing: chosen)
    #expect(try Data(contentsOf: other) == Self.attachmentBytes)

    // But not when another file took its place meanwhile: one created after the chosen one
    // was removed. Linux may give it the freed inode number at once, and its change time may
    // fall in the same tick of the file system's clock; it differs in size here (5 bytes
    // against 3,000), so it is told apart whatever the inode and the clock do.
    let replaced = ConfirmedItem(at: other)
    try FileManager.default.removeItem(at: other)
    try Data("newer".utf8).write(to: other)
    #expect(ConfirmedItem(at: other) != replaced)
    await #expect(throws: AttachmentFailure.self) {
      try await reader.save(data, to: other, replacing: replaced)
    }
    #expect(try Data(contentsOf: other) == Data("newer".utf8))

    // Nor when a file made beside it was renamed over it: another inode by construction (both
    // existed at once), and of the same size.
    let overwritten = ConfirmedItem(at: other)
    let beside = fixture.directory.url.appendingPathComponent("beside.bin")
    try Data("later".utf8).write(to: beside)
    #expect(rename(beside.path, other.path) == 0)
    #expect(ConfirmedItem(at: other) != overwritten)
    await #expect(throws: AttachmentFailure.self) {
      try await reader.save(data, to: other, replacing: overwritten)
    }
    #expect(try Data(contentsOf: other) == Data("later".utf8))

    // A folder or a link confirmed in the panel is refused, saying so, and left as it is.
    let chosenFolder = fixture.directory.url.appendingPathComponent(
      "folder.bin", isDirectory: true)
    try FileManager.default.createDirectory(at: chosenFolder, withIntermediateDirectories: false)
    let link = fixture.directory.url.appendingPathComponent("link.bin")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
    for item in [chosenFolder, link] {
      #expect(ConfirmedItem(at: item) == .notAFile)
      let failure = await #expect(throws: AttachmentFailure.self) {
        try await reader.save(data, to: item, replacing: ConfirmedItem(at: item))
      }
      #expect(failure?.message.contains("is a folder or a link") == true)
    }
    #expect(try Data(contentsOf: other) == Data("later".utf8))
    #expect(
      try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == other.path)
    var isFolder: ObjCBool = false
    #expect(FileManager.default.fileExists(atPath: chosenFolder.path, isDirectory: &isFolder))
    #expect(isFolder.boolValue)
  }

  /// The folder of opened copies is shared by every copy of the app: what an earlier run left
  /// is removed only once this model holds the store's lock, and only then does quitting remove
  /// every copy. The folder under its former name goes with the leftovers.
  @Test func copiesLeftByAnEarlierRunAreRemovedOnceTheLockIsHeld() async throws {
    let directory = TemporaryDirectory()
    defer { directory.remove() }
    let opened = directory.url.appendingPathComponent(
      "Opened Attachments.noindex", isDirectory: true)
    let former = directory.url.appendingPathComponent(
      AttachmentCopies.formerFolderName, isDirectory: true)
    let left = opened.appendingPathComponent("left", isDirectory: true)
    for folder in [left, former] {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try Data("left".utf8).write(to: folder.appendingPathComponent("left.pdf"))
    }
    let exists = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }

    // Another copy of the app syncs the store: what is there may be its own, in use.
    let lock = try DataDirectoryLock(directory: directory.url)
    var environment = servers.environment(.directory(directory.url), syncing: true)
    environment.openedAttachmentsDirectory = opened
    let model = AppModel(environment: environment)
    await model.open()
    #expect(model.storeState == .open)
    guard case .busy = model.syncState else {
      Issue.record("unexpected sync state \(model.syncState)")
      return
    }
    #expect(exists(left) && exists(former))
    model.removeOpenedAttachmentCopies()
    #expect(exists(left) && exists(former), "quitting without the lock leaves them")

    // Once the other copy stopped, this one takes the lock and removes them.
    lock.release()
    await model.startSync()
    #expect(model.syncState == .running)
    #expect(exists(opened) && !exists(left) && !exists(former))
    try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
    model.removeOpenedAttachmentCopies()
    #expect(!exists(opened), "quitting with the lock removes every copy")
    await model.stopSync()
  }

  // MARK: Pieces

  /// The names are the command-line client's (the core's cleaner, whose cases are in
  /// `MailContentTests`), with an extension added for a few types when there is none.
  @Test func attachmentNamesAreMadeSafe() {
    func safe(_ name: String?, _ type: String = "x/y", index: Int = 1) -> String {
      AttachmentNames.safeFileName(name, index: index, mediaType: type)
    }
    #expect(safe("report.pdf", "application/pdf") == "report.pdf")
    #expect(safe("../../etc/passwd", "text/plain") == "passwd.txt")
    #expect(safe("a/../../b.pdf") == "b.pdf")
    #expect(safe("a\\b:c") == "b_c")
    #expect(safe(".hidden") == "hidden")
    #expect(safe("..", index: 2) == "attachment-2")
    #expect(safe(nil, "image/png", index: 3) == "attachment-3.png")
    #expect(safe(nil, "image/heic") == "attachment-1.heic")
    #expect(safe("invoice", "application/pdf") == "invoice.pdf")
    // Controls, bidirectional overrides and other invisible characters cannot hide or reorder
    // the extension, so they cannot make a program look like a document either.
    #expect(safe("photo\u{202E}gpj.app") == "photogpj.app")
    #expect(safe("a\u{0}b\u{7}c\n d.txt") == "abc d.txt")
    #expect(safe("report.pdf\u{3164}") == "report.pdf")
    #expect(safe("x.command\u{FE0F}") == "x.command")
    #expect(AttachmentNames.runsOrInstalls(safe("x.command\u{FE0F}")))
    let long = safe(String(repeating: "é", count: 300) + ".pdf", "application/pdf")
    #expect(long.utf8.count <= 200)
    #expect(long.hasSuffix("é.pdf"))
    // One long grapheme cluster is cut between its scalars, never to a hidden name.
    let cluster = safe("a" + String(repeating: "\u{0301}", count: 300) + ".pdf")
    #expect(cluster.unicodeScalars.first == "a" && cluster.hasSuffix(".pdf"))
    #expect(cluster.utf8.count <= 200)
  }

  @Test func typesThatRunProgramsAreNotOpened() {
    for name in [
      "Setup.app", "run.command", "x.SH", "install.pkg", "disk.dmg", "profile.mobileconfig",
      "go.webloc", "tool.jar", "script.scpt", "README",
      // Code their app runs: macros, Java Web Start; provisioning; bookmarks.
      "a.docm", "a.dotm", "a.xlsm", "a.xltm", "a.xlsb", "a.xlam", "a.pptm", "a.potm", "a.ppsm",
      "a.ppam", "a.sldm", "start.jnlp", "app.mobileprovision", "site.webbookmark",
      // Web documents, which a browser opens from the disk with their scripts.
      "page.html", "page.HTM", "a.xhtml", "a.shtml", "a.xht", "logo.svg", "logo.svgz",
      "saved.webarchive", "saved.mht", "saved.mhtml", "data.xml", "style.xsl", "style.xslt",
    ] {
      #expect(AttachmentNames.runsOrInstalls(name), "\(name)")
    }
    for name in [
      "report.pdf", "photo.jpg", "notes.txt", "invite.ics", "letter.docx", "sheet.xlsx",
      "deck.pptx",
    ] {
      #expect(!AttachmentNames.runsOrInstalls(name), "\(name)")
    }
  }

  @Test func plainTextIsCutAtABoundaryUnderItsLimit() {
    #expect(ReadingDocument.truncated("short", toBytes: 10) == nil)
    #expect(ReadingDocument.truncated("exactly10!", toBytes: 10) == nil)
    #expect(ReadingDocument.truncated("eleven char", toBytes: 10) == "eleven cha")
    // "é" is two bytes: never cut in the middle of a character.
    let cut = ReadingDocument.truncated("aéé", toBytes: 4)
    #expect(cut == "aé")
    #expect(ReadingDocument.truncated("ééé", toBytes: 1) == "")
    for limit in 0..<12 {
      let text = "a\u{1F600}b\u{00E9}\u{0301}c"
      let cut = ReadingDocument.truncated(text, toBytes: limit) ?? text
      #expect(cut.utf8.count <= limit || cut == text)
      #expect(text.utf8.starts(with: cut.utf8))
    }
    #expect(ReadingDocument.plainTextLimit == 10_000_000)
  }

  @Test func headersAreBoundedForTheView() {
    #expect(ReadingMessage.bounded("short") == "short")
    let long = String(repeating: "x", count: 5_000)
    let bounded = ReadingMessage.bounded(long)
    #expect(bounded.count == 1_001)
    #expect(bounded.hasSuffix("…"))

    let address = EmailAddress(
      name: String(repeating: "n", count: 500), address: "a@" + String(repeating: "d", count: 900))
    let described = ReadingMessage.describe(address)
    #expect(described.count <= 200 + 1 + 400 + 1 + 3)
    #expect(ReadingMessage.describe(EmailAddress(name: "Ann", address: "a@b")) == "Ann <a@b>")

    let many = (0..<120).map { EmailAddress(address: "p\($0)@example.test") }
    let listed = ReadingMessage.addresses(many)
    #expect(listed.count == ReadingMessage.maximumAddresses + 1)
    #expect(listed.last == "and 70 more")
    #expect(ReadingMessage.addresses(Array(many.prefix(3))).count == 3)
  }

  /// A list row's line, read only as far as it shows, is the line cleaning the whole header and
  /// cutting it gives, whatever stands at the cut: combining marks, emoji sequences, flags,
  /// long runs of hidden characters.
  @Test func aRowsLineIsTheWholeHeaderCleanedAndCut() {
    let samples = [
      "", "short", String(repeating: "word ", count: 1_000), String(repeating: "x", count: 5_000),
      String(repeating: "e\u{301}", count: 1_500),
      String(repeating: "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", count: 600),
      String(repeating: "\u{1F1EB}\u{1F1F7}", count: 700),
      String(repeating: "\u{1F44B}\u{1F3FD}", count: 700),
      String(repeating: "x", count: 999) + "e\u{301}\u{302}\u{303}tail",
      String(repeating: "x", count: 1_000) + "\u{301}\u{302}tail",
      String(repeating: "\u{202E}\u{200B} \n", count: 3_000) + "visible",
      String(repeating: "a\u{0}\u{2028}", count: 3_000),
      String(repeating: "\u{915}\u{94D}", count: 1_200) + "\u{915}",
    ]
    for text in samples {
      for limit in [0, 1, 200, 400, 1_000, 1_001, 1_999, 2_000] {
        let expected = ReadingMessage.bounded(ReadingMessage.displayText(text), to: limit)
        #expect(
          ReadingMessage.displayLine(text, limit: limit) == expected,
          "\(text.prefix(20).debugDescription), limit \(limit)")
      }
    }
  }

  /// The list's rows clean and bound the sender and the subject as the reading view does: a
  /// bidirectional override cannot reorder a row, and a huge subject never reaches its cell.
  @Test func listRowsAreCleanedAndBoundedAsTheReadingView() {
    func row(subject: String?, from: [EmailAddress]) -> Message {
      Message(
        id: MessageID(rawValue: 1), accountID: AccountID(), mailboxID: MailboxID(rawValue: 1),
        header: MessageHeader(
          uid: 1, subject: subject, from: from, receivedDate: Date(timeIntervalSince1970: 0)),
        bodyState: .notDownloaded)
    }
    let spoofed = row(
      subject: "Invoice \u{202E}fdp.exe\u{202C}\n  due",
      from: [EmailAddress(name: "Ann\u{202E}nnA", address: "ann@example.test")])
    #expect(MessageList.subject(of: spoofed) == "Invoice fdp.exe due")
    #expect(MessageList.sender(of: spoofed) == "Ann nnA")

    let huge = row(
      subject: String(repeating: "s", count: 100_000),
      from: [EmailAddress(name: String(repeating: "n", count: 100_000), address: "n@example.test")])
    #expect(MessageList.subject(of: huge) == String(repeating: "s", count: 1_000) + "…")
    #expect(MessageList.sender(of: huge) == String(repeating: "n", count: 200) + "…")

    let addressOnly = row(
      subject: "\u{200B} \u{2028}",
      from: [EmailAddress(name: "\u{200F}", address: "a@" + String(repeating: "d", count: 900))])
    #expect(MessageList.subject(of: addressOnly) == "(no subject)")
    #expect(MessageList.sender(of: addressOnly) == "a@" + String(repeating: "d", count: 398) + "…")
    #expect(MessageList.sender(of: row(subject: nil, from: [])) == "(no sender)")
  }

  @Test func documentsPutTheAppsHeadFirst() {
    let head = ReadingDocument.head(remoteImages: false)
    #expect(head.contains("default-src 'none'; img-src cid: data:; style-src 'unsafe-inline'"))
    #expect(head.contains("x-dns-prefetch-control"))
    #expect(
      ReadingDocument.html(
        "<html><head><title>t</title></head><body>b</body></html>", remoteImages: true)
        == "<html><head>\(ReadingDocument.head(remoteImages: true))<title>t</title></head>"
        + "<body>b</body></html>")
    #expect(
      ReadingDocument.html("<p>b</p>", remoteImages: false)
        == "<html><head>\(head)</head><body><p>b</p></body></html>")
    #expect(
      ReadingDocument.escape("<a href=\"x\">'&'</a>\u{0}")
        == "&lt;a href=&quot;x&quot;&gt;&#39;&amp;&#39;&lt;/a&gt;\u{FFFD}")
    #expect(ReadingDocument.plain("<b>").contains("<body>&lt;b&gt;</body>"))
  }

  @Test func sizesAndProgressReadAsText() {
    #expect(MessageReader.byteCount(1) == "1 byte")
    #expect(MessageReader.byteCount(999) == "999 bytes")
    #expect(MessageReader.byteCount(12_400) == "12 KB")
    #expect(MessageReader.byteCount(3_450_000) == "3.5 MB")
    #expect(MessageReader.byteCount(2_000_000_000) == "2.0 GB")
    #expect(
      MessageReader.progressText(BodyProgress(receivedBytes: 1_200_000, expectedBytes: 3_400_000))
        == "Downloading the message: 1.2 MB of 3.4 MB")
  }
}

/// A reader's engine with its reads, or its setting changes, held until the test opens
/// ``gate``: each one first runs the engine's own to its end however it is cancelled (as a
/// fetch that does not notice cancellation would), then waits at the gate, then returns the
/// engine's result, or fails when `fails`.
private final class Held: Sendable {
  struct Failure: Error {}

  let gate = Gate()
  private let fails: Bool
  private let progress = Mutex<[@Sendable (BodyProgress) -> Void]>([])

  init(fails: Bool, open: Bool = false) {
    self.fails = fails
    if !open { gate.close() }
  }

  /// Reports `value` to the reads held, as the engine would while a body downloads.
  func report(_ value: BodyProgress) {
    for report in progress.withLock({ $0 }) { report(value) }
  }

  /// `engine` with its reads held.
  func reading(_ engine: ReadingEngine) -> ReadingEngine {
    var held = engine
    held.readMessage = { id, images, progress in
      self.progress.withLock { $0.append(progress) }
      let result = await Task { try await engine.readMessage(id, images, progress) }.result
      await self.gate.pass()
      if self.fails { throw Failure() }
      return try result.get()
    }
    return held
  }

  /// `engine` with its changes of a sender's setting held.
  func setting(_ engine: ReadingEngine) -> ReadingEngine {
    var held = engine
    held.setRemoteImagesAllowed = { allowed, sender in
      let result = await Task { try await engine.setRemoteImagesAllowed(allowed, sender) }.result
      await self.gate.pass()
      if self.fails { throw Failure() }
      try result.get()
    }
    return held
  }
}
