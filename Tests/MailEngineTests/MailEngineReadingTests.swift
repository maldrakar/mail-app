import Foundation
import MailContent
import MailCredentials
import MailModel
import MailProviderTestSupport
import MailStore
import MailSync
import Testing

@testable import MailEngine

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// Reading a message (0021): parsed, sanitised for the remote-image opt-in (0009), attachments
/// opened and saved. Each engine here has a database connection of its own on one data
/// directory, as the app and the command-line client would; the engines that read never start.
@Suite(.timeLimit(.minutes(1)))
struct MailEngineReadingTests {
  private static let day: TimeInterval = 86_400

  /// The attachment's bytes: every byte value, many times.
  static let attachmentBytes = Data((0..<5_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
  static let attachmentText =
    "Caf\u{E9} = 100% \u{2713}\r\n" + String(repeating: "line ", count: 40) + "end."

  /// A newsletter: text and HTML, the HTML with a remote image.
  static let newsletter = wire(
    """
    From: News <News@Example.COM>
    To: alice@example.test
    Subject: Newsletter
    MIME-Version: 1.0
    Content-Type: multipart/alternative; boundary=alt

    --alt
    Content-Type: text/plain; charset=utf-8

    Plain version.
    --alt
    Content-Type: text/html; charset=utf-8

    <p>Hello <b>reader</b> <img src="https://img.example/pixel.png" alt="pixel"></p>
    --alt--
    """)

  /// A message with a binary attachment (base64) and a text one (quoted-printable).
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
    Content-Type: text/plain; charset=utf-8; name=notes.txt
    Content-Transfer-Encoding: quoted-printable
    Content-Disposition: attachment; filename=notes.txt

    \(quotedPrintable(attachmentText))
    --mix--
    """)

  /// HTML with a remote image, from two senders.
  static let twoSenders = wire(
    """
    From: news@example.com, other@example.com
    Subject: Two senders
    Content-Type: text/html; charset=utf-8

    <p>Hi <img src="https://img.example/pixel.png"></p>
    """)

  /// A multipart message without its boundary.
  static let malformed = wire(
    """
    From: bob@example.test
    Subject: Broken
    Content-Type: multipart/mixed

    --x
    Content-Type: text/plain

    Still readable.
    --x--
    """)

  /// HTML with two related images: one it shows, one only its source seems to name.
  static let relatedImages = wire(
    """
    From: carol@example.test
    Subject: Pictures
    Content-Type: multipart/related; boundary=rel

    --rel
    Content-Type: text/html; charset=utf-8

    <p><img src="cid:&lt;shown@x&gt;"><img srcset="cid:unshown@x 1x"></p>
    --rel
    Content-Type: image/png; name=shown.png
    Content-ID: <shown@x>

    PNG
    --rel
    Content-Type: image/png; name=unshown.png
    Content-ID: <unshown@x>

    PNG
    --rel--
    """)

  /// The fixtures as they are on the server, UIDs from 1 in this order.
  static let fixtures = [newsletter, withAttachments, twoSenders, malformed, relatedImages]

  static func wire(_ text: String) -> Data {
    Data((text.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n").utf8)
  }

  /// `text` (CRLF line breaks, no white space at their ends) in quoted-printable, lines at most
  /// 76 characters.
  static func quotedPrintable(_ text: String) -> String {
    var output = ""
    var line = ""
    for byte in text.utf8 {
      let piece: String
      if byte == 0x0D {
        continue
      } else if byte == 0x0A {
        output += line + "\n"
        line = ""
        continue
      } else if byte == 0x3D || byte >= 0x7F || (byte < 0x20 && byte != 0x09) {
        piece = String(format: "=%02X", byte)
      } else {
        piece = String(UnicodeScalar(byte))
      }
      if line.count + piece.count > 75 {
        output += line + "=\n"
        line = ""
      }
      line += piece
    }
    return output + line
  }

  /// One data directory with one fake account on it.
  private struct Directory {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "MailEngineReading-\(UUID().uuidString)", isDirectory: true)
    let credentials = InMemoryCredentialStore()
    let clock = ManualSyncClock()
    let accounts = FakeAccounts()
    let server = FakeMailServer()
    let account = Account(
      displayName: "alice", emailAddress: "alice@example.test", providerKind: .genericIMAP,
      incoming: ServerSettings(
        host: "imap.example.test", port: 993, security: .tls, username: "alice"),
      outgoing: ServerSettings(
        host: "smtp.example.test", port: 465, security: .tls, username: "alice"))

    var database: URL { url.appendingPathComponent("mail.sqlite") }

    /// A new engine on the directory, with a database connection of its own.
    func engine() throws -> MailEngine {
      MailEngine(
        database: try MailDatabase.open(at: database), credentialStore: credentials,
        providerFactory: accounts.factory(credentials), clock: clock, random: { 0 },
        policy: SyncPolicy(batchSize: 10), reportBug: { Issue.record("bug: \($0)") },
        bodiesDirectory: url)
    }

    /// Puts the fixtures on the server, received `age` days ago and unread, and syncs them once
    /// with an engine that then stops. Bodies older than the retention period stay on the server.
    func syncFixtures(age: Double) async throws {
      for fixture in MailEngineReadingTests.fixtures {
        server.append(
          MessageHeader(
            uid: 1, receivedDate: clock.now - age * MailEngineReadingTests.day,
            size: Int64(fixture.count)),
          body: fixture, to: "INBOX")
      }
      accounts.add(account.id, server: server, password: "pw")
      let syncing = try engine()
      try await syncing.addAccount(account, secret: .password("pw"))
      try await syncing.start()
      await Self.waitForBodies(syncing, account.id)
      await syncing.stop()
    }

    static func waitForBodies(_ engine: MailEngine, _ id: AccountID) async {
      for await status in engine.statusUpdates()
      where (status.accounts[id]?.bodies.completedRuns ?? 0) >= 1 { return }
    }

    func messageID(uid: UInt32, in database: MailDatabase) async throws -> MessageID {
      let inbox = try #require(
        try await database.mailboxes(of: account.id).first { $0.mailbox.path == "INBOX" })
      let page = try await database.messages(in: inbox.id, limit: 100)
      return try #require(page.messages.first { $0.header.uid == uid }).id
    }

    var fetchedBodies: [UInt32] {
      server.calls.compactMap {
        if case .fetchBody(_, let uid) = $0 { uid } else { nil }
      }
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
  }

  private static func html(_ opened: OpenedMessage) throws -> SanitizedHTML {
    guard case .html(let html) = opened.display else {
      Issue.record("not HTML: \(opened.display)")
      throw CancellationError()
    }
    return html
  }

  @Test func aStoredMessageIsReadWithoutTheNetwork() async throws {
    let directory = Directory()
    defer { directory.remove() }
    try await directory.syncFixtures(age: 1)
    let calls = directory.server.calls.count

    let engine = try directory.engine()
    let id = try await directory.messageID(uid: 1, in: engine.database)
    #expect(try await engine.database.message(id)?.bodyState == .downloaded)
    let opened = try await engine.readMessage(id)
    #expect(directory.server.calls.count == calls)
    #expect(opened.id == id)
    #expect(opened.accountID == directory.account.id)
    #expect(opened.content.subject == "Newsletter")
    #expect(opened.content.plainText == "Plain version.")
    let html = try Self.html(opened)
    #expect(html.html.contains("<p>Hello <b>reader</b>"))
    #expect(html.problems.isEmpty)
    #expect(opened.attachments.isEmpty)
  }

  /// An image is listed as an attachment unless the sanitised HTML shows it, whatever the
  /// remote-image choice; the web view's lookup finds both.
  @Test func onlyImagesTheSanitisedHTMLShowsAreLeftOutOfTheAttachments() async throws {
    let directory = Directory()
    defer { directory.remove() }
    try await directory.syncFixtures(age: 1)
    let engine = try directory.engine()
    let id = try await directory.messageID(uid: 5, in: engine.database)
    for choice in [RemoteImageChoice.blocked, .allowed] {
      let opened = try await engine.readMessage(id, remoteImages: choice)
      #expect(opened.inlineParts.map(\.fileName) == ["shown.png"])
      #expect(opened.attachments.map(\.fileName) == ["unshown.png"])
      #expect(opened.content.part(contentID: "<shown@x>")?.fileName == "shown.png")
      #expect(opened.content.part(contentID: "unshown@x")?.fileName == "unshown.png")
    }
  }

  @Test func aMissingBodyIsFetchedOnDemandAndThenRead() async throws {
    let directory = Directory()
    defer { directory.remove() }
    try await directory.syncFixtures(age: 400)
    #expect(directory.fetchedBodies.isEmpty, "outside the retention period")

    let engine = try directory.engine()
    let id = try await directory.messageID(uid: 1, in: engine.database)
    #expect(try await engine.database.message(id)?.bodyState != .downloaded)
    let opened = try await engine.readMessage(id)
    #expect(directory.fetchedBodies == [1])
    #expect(opened.content.subject == "Newsletter")
    #expect(try Self.html(opened).html.contains("<p>Hello <b>reader</b>"))
    #expect(try await engine.database.message(id)?.bodyState == .downloaded)

    // Read again, from the store.
    _ = try await engine.readMessage(id)
    #expect(directory.fetchedBodies == [1])
  }

  @Test func remoteImagesAreBlockedUnlessTheSenderIsOptedIn() async throws {
    let directory = Directory()
    defer { directory.remove() }
    try await directory.syncFixtures(age: 1)
    let engine = try directory.engine()
    let id = try await directory.messageID(uid: 1, in: engine.database)

    let blocked = try await engine.readMessage(id)
    let sender = try #require(blocked.sender)
    #expect(sender.address == "News@example.com")
    #expect(!blocked.senderAllowsRemoteImages)
    #expect(blocked.remoteImages == .blocked)
    #expect(try Self.html(blocked).blockedRemoteImages == 1)
    #expect(try !Self.html(blocked).html.contains("img.example"))

    try await engine.setRemoteImagesAllowed(true, for: sender)
    let allowed = try await engine.readMessage(id)
    #expect(allowed.senderAllowsRemoteImages)
    #expect(allowed.remoteImages == .allowed)
    #expect(try Self.html(allowed).blockedRemoteImages == 0)
    #expect(try Self.html(allowed).html.contains("https://img.example/pixel.png"))
    // Blocked for one reading, whatever the setting.
    let override = try await engine.readMessage(id, remoteImages: .blocked)
    #expect(override.remoteImages == .blocked)
    #expect(try !Self.html(override).html.contains("img.example"))
    #expect(override.senderAllowsRemoteImages)

    // The opt-in is in the store: a new engine with a new connection sees it.
    let reopened = try directory.engine()
    #expect(try await reopened.remoteImageSenders() == [sender])
    #expect(try await reopened.remoteImagesAllowed(from: sender))
    #expect(try await reopened.readMessage(id).remoteImages == .allowed)
    // The same address in another case of its domain is the same sender.
    #expect(
      try await reopened.remoteImagesAllowed(from: #require(SenderAddress("News@EXAMPLE.com"))))
  }

  @Test func anOptInIsRemoved() async throws {
    let directory = Directory()
    defer { directory.remove() }
    try await directory.syncFixtures(age: 1)
    let engine = try directory.engine()
    let id = try await directory.messageID(uid: 1, in: engine.database)
    let sender = try #require(try await engine.readMessage(id).sender)
    try await engine.setRemoteImagesAllowed(true, for: sender)
    #expect(try await engine.readMessage(id).remoteImages == .allowed)

    try await engine.setRemoteImagesAllowed(false, for: sender)
    #expect(try await engine.remoteImageSenders().isEmpty)
    let opened = try await engine.readMessage(id)
    #expect(opened.remoteImages == .blocked)
    #expect(!opened.senderAllowsRemoteImages)
    #expect(try await directory.engine().readMessage(id).remoteImages == .blocked)

    // Allowed for one reading, the setting stays as it is.
    #expect(try await engine.readMessage(id, remoteImages: .allowed).remoteImages == .allowed)
    #expect(try await engine.remoteImageSenders().isEmpty)
  }

  @Test func aMessageWithSeveralSendersHasNoOptIn() async throws {
    let directory = Directory()
    defer { directory.remove() }
    try await directory.syncFixtures(age: 1)
    let engine = try directory.engine()
    for address in ["news@example.com", "other@example.com"] {
      try await engine.setRemoteImagesAllowed(true, for: #require(SenderAddress(address)))
    }
    let id = try await directory.messageID(uid: 3, in: engine.database)
    let opened = try await engine.readMessage(id)
    #expect(opened.content.from.count == 2)
    #expect(opened.sender == nil)
    #expect(opened.remoteImages == .blocked)
    #expect(try Self.html(opened).blockedRemoteImages == 1)
  }

  @Test func anAttachmentIsSavedByteExactOwnerOnlyAndNeverOverAnotherFile() async throws {
    let directory = Directory()
    defer { directory.remove() }
    try await directory.syncFixtures(age: 1)
    let engine = try directory.engine()
    let id = try await directory.messageID(uid: 2, in: engine.database)
    let opened = try await engine.readMessage(id)
    #expect(opened.display == .plain("Two files."))
    #expect(opened.attachments.map(\.fileName) == ["data.bin", "notes.txt"])
    let binary = opened.attachments[0]
    let text = opened.attachments[1]

    let saved = directory.url.appendingPathComponent("data.bin")
    try await engine.saveAttachment(binary, to: saved)
    #expect(try Data(contentsOf: saved) == Self.attachmentBytes)
    #expect(Self.mode(saved) == 0o600)

    // Something there already: left alone.
    await #expect(throws: AttachmentSaveError(.alreadyExists, code: EEXIST)) {
      try await engine.saveAttachment(text, to: saved)
    }
    #expect(try Data(contentsOf: saved) == Self.attachmentBytes)

    // A symbolic link, even one that points nowhere, is not followed.
    let target = directory.url.appendingPathComponent("target.txt")
    let link = directory.url.appendingPathComponent("link.txt")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    await #expect(throws: AttachmentSaveError(.alreadyExists, code: EEXIST)) {
      try await engine.saveAttachment(text, to: link)
    }
    #expect(!FileManager.default.fileExists(atPath: target.path))

    let notes = directory.url.appendingPathComponent("notes.txt")
    try await engine.saveAttachment(text, to: notes)
    #expect(try String(contentsOf: notes, encoding: .utf8) == Self.attachmentText)
    #expect(Self.mode(notes) == 0o600)

    // A folder that does not exist: nothing is left behind.
    let missing = directory.url.appendingPathComponent("missing/data.bin")
    await #expect(throws: AttachmentSaveError(.failed, code: ENOENT)) {
      try await engine.saveAttachment(binary, to: missing)
    }
  }

  @Test func anAttachmentIsReadAsAStream() async throws {
    let directory = Directory()
    defer { directory.remove() }
    try await directory.syncFixtures(age: 1)
    let engine = try directory.engine()
    let id = try await directory.messageID(uid: 2, in: engine.database)
    let opened = try await engine.readMessage(id)

    let pieces = Array(engine.openAttachment(opened.attachments[0], maximumChunkSize: 1_000))
    #expect(pieces.count >= 5)
    #expect(pieces.allSatisfy { $0.count <= 1_000 })
    #expect(pieces.reduce(Data(), +) == Self.attachmentBytes)
    let text = Array(engine.openAttachment(opened.attachments[1], maximumChunkSize: 10))
    #expect(text.count > 1)
    #expect(String(decoding: text.reduce(Data(), +), as: UTF8.self) == Self.attachmentText)

    // The stream outlives the stored file.
    try FileManager.default.removeItem(at: opened.body.fileURL)
    #expect(
      Array(engine.openAttachment(opened.attachments[0])).reduce(Data(), +)
        == Self.attachmentBytes)
  }

  /// Malformed or oversized content is still read (0021): what can be read is shown, the rest
  /// as text, and the problems say what went wrong.
  @Test func malformedOrOversizedMessagesAreStillRead() async throws {
    let directory = Directory()
    defer { directory.remove() }
    try await directory.syncFixtures(age: 1)
    let engine = try directory.engine()

    let broken = try await engine.readMessage(directory.messageID(uid: 4, in: engine.database))
    #expect(broken.content.problems.contains(.missingBoundary))
    #expect(broken.content.subject == "Broken")
    guard case .plain(let text) = broken.display else {
      Issue.record("not text: \(broken.display)")
      return
    }
    #expect(text.contains("Still readable."))

    let newsletter = try await directory.messageID(uid: 1, in: engine.database)
    let tooMany = try await engine.readMessage(
      newsletter,
      options: MessageReadingOptions(sanitizerLimits: HTMLSanitizer.Limits(maximumNodes: 3)))
    #expect(try Self.html(tooMany).problems == [.tooManyNodes])
    #expect(try Self.html(tooMany).html.contains("Plain version."))
    #expect(try !Self.html(tooMany).html.contains("img"))

    let tooLarge = try await engine.readMessage(
      newsletter,
      options: MessageReadingOptions(sanitizerLimits: HTMLSanitizer.Limits(maximumInputBytes: 10)))
    #expect(try Self.html(tooLarge).problems == [.inputTooLarge])
    // The text, cut to the limit too.
    #expect(try Self.html(tooLarge).html.contains(">Plain vers</div>"))

    let tooDeep = try await engine.readMessage(
      newsletter,
      options: MessageReadingOptions(parserLimits: MessageParser.Limits(maximumDepth: 0)))
    #expect(tooDeep.content.problems.contains(.depthLimitReached))
    #expect(tooDeep.display == .empty)
    #expect(tooDeep.attachments.count == 1)
  }

  @Test func aMessageNotStoredIsNotFound() async throws {
    let directory = Directory()
    defer { directory.remove() }
    try await directory.syncFixtures(age: 1)
    let engine = try directory.engine()
    await #expect(throws: BodyFetchError(.messageNotFound)) {
      try await engine.readMessage(MessageID(rawValue: 9_999))
    }
  }

  /// An engine that does not sync reads, stored bodies and fetched ones, while another engine
  /// holds the data directory's lock and syncs.
  @Test func readingWorksWhileAnotherEngineSyncs() async throws {
    let directory = Directory()
    defer { directory.remove() }
    try await directory.syncFixtures(age: 400)
    let syncing = try directory.engine()
    try await syncing.start()
    let reading = try directory.engine()
    await #expect(throws: DataDirectoryLockError.busy(directory: directory.url)) {
      try await reading.start()
    }
    let id = try await directory.messageID(uid: 2, in: reading.database)
    let opened = try await reading.readMessage(id)
    #expect(opened.attachments.count == 2)
    #expect(directory.fetchedBodies.contains(2))
    #expect(try await reading.readMessage(id).content.subject == "Files")
    await syncing.stop()
  }

  /// Reading marks nothing read, here or on the server: bodies are fetched with a peek.
  @Test func readingChangesNoFlag() async throws {
    let directory = Directory()
    defer { directory.remove() }
    // Message 1 is stored; the message appended after the fixtures is fetched when read.
    try await directory.syncFixtures(age: 1)
    let downloaded = directory.fetchedBodies
    let old = Data("Subject: Old\r\nContent-Type: text/plain\r\n\r\nOld.\r\n".utf8)
    directory.server.append(
      MessageHeader(
        uid: 1, receivedDate: directory.clock.now - 400 * Self.day, size: Int64(old.count)),
      body: old, to: "INBOX")
    let syncing = try directory.engine()
    try await syncing.start()
    for await status in syncing.statusUpdates()
    where (status.accounts[directory.account.id]?.finishedPasses ?? 0) >= 1 { break }
    await syncing.stop()

    let engine = try directory.engine()
    let appended = UInt32(Self.fixtures.count + 1)
    for uid: UInt32 in [1, appended] {
      let id = try await directory.messageID(uid: uid, in: engine.database)
      _ = try await engine.readMessage(id)
      #expect(try await engine.database.message(id)?.header.flags == [])
      #expect(directory.server.header(uid: uid, in: "INBOX")?.flags == [])
    }
    #expect(directory.fetchedBodies == downloaded + [appended])
    #expect(!directory.server.calls.contains { if case .changeFlags = $0 { true } else { false } })
  }

  private static func mode(_ url: URL) -> mode_t? {
    var status = stat()
    guard stat(url.path, &status) == 0 else { return nil }
    return status.st_mode & 0o777
  }
}
