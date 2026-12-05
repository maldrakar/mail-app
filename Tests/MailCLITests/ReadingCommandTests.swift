import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import Synchronization
import Testing

@testable import MailCLI

/// An attachment of a test message: the parameters that name it (`nil` for none), its type and
/// its content.
struct TestAttachment {
  var name: String?
  var type: String
  var content: Data
}

/// A multipart message: `text` (8-bit UTF-8, so it may hold any control character) or, when
/// `html` is given, an HTML body, then each attachment in base64.
func multipartMessage(
  subject: String = "Report", text: String? = nil, html: String? = nil,
  attachments: [TestAttachment] = []
) -> Data {
  var message =
    "From: Sender <sender@example.test>\r\nTo: Alice <alice@example.test>\r\n"
    + "Subject: \(subject)\r\nMIME-Version: 1.0\r\n"
    + "Content-Type: multipart/mixed; boundary=\"b1\"\r\n\r\n"
  if let text {
    message +=
      "--b1\r\nContent-Type: text/plain; charset=utf-8\r\n"
      + "Content-Transfer-Encoding: 8bit\r\n\r\n\(text)\r\n"
  }
  if let html {
    message +=
      "--b1\r\nContent-Type: text/html; charset=utf-8\r\n"
      + "Content-Transfer-Encoding: 8bit\r\n\r\n\(html)\r\n"
  }
  for attachment in attachments {
    message += "--b1\r\nContent-Type: \(attachment.type)\r\n"
    message +=
      "Content-Disposition: attachment\(attachment.name.map { "; \($0)" } ?? "")\r\n"
    message += "Content-Transfer-Encoding: base64\r\n\r\n"
    message += attachment.content.base64EncodedString(options: .lineLength76Characters)
    message += "\r\n"
  }
  return Data((message + "--b1--\r\n").utf8)
}

/// Every byte value, as a binary attachment.
let binaryContent = Data((0..<1000).map { UInt8($0 % 256) })

/// Whether `server` was asked to change any flag.
func changedFlags(_ server: FakeMailServer) -> Bool {
  server.calls.contains { call in
    if case .changeFlags = call { return true }
    return false
  }
}

/// The scalars of `text` a terminal would act on (every control character but LF, line and
/// paragraph separators, bidirectional overrides and isolates).
func terminalControls(_ text: String) -> [String] {
  text.unicodeScalars.filter { scalar in
    switch scalar.value {
    case 0x0A: false
    case 0x00...0x1F, 0x7F...0x9F, 0x2028, 0x2029, 0x202A...0x202E, 0x2066...0x2069: true
    default: false
    }
  }.map { String($0.value, radix: 16) }
}

/// The error code of a JSON error document.
func errorCode(_ result: Harness.Result) throws -> String? {
  (try json(result.errors)["error"] as? [String: Any])?["code"] as? String
}

/// Text with every kind of terminal control a sender could put in a body.
/// Something that happens once: ``first()`` is true only the first time.
final class Once: Sendable {
  private let happened = Mutex(false)

  func first() -> Bool {
    happened.withLock { happened in
      defer { happened = true }
      return !happened
    }
  }
}

let hostileBodyText =
  "Line one\r\n"
  + "\u{1B}[2J\u{1B}]0;pwned-title\u{07}Line two \u{9B}31mred\u{9B}0m \u{202E}rev\u{202C}\u{2066}i\u{2069}\n"
  + "\u{1B}P1;2|dcs-payload\u{1B}\\\u{9D}c1-osc-payload\u{9C}\u{90}c1-dcs-payload\u{9C}three\r"
  + "four\u{85}five\u{2028}six\u{2029}seven\u{0B}eight\u{0C}nine\u{7F}\u{00}\u{08}\u{1B}(Bten\n"
  + "\ttab\u{1B}]8;;https://evil.example.test\u{1B}\\link\u{1B}]8;;\u{1B}\\ end"

@Suite(.timeLimit(.minutes(1)))
struct ReadingCommandTests {
  /// Alice with `bodies`, synced; with `storeBodies` off, they are outside the retention period
  /// and not stored.
  private func synced(_ bodies: [Data], storeBodies: Bool = true) async throws -> (
    Harness, FakeMailServer
  ) {
    let harness = try Harness()
    let server = bodyServer(
      now: harness.clock.now, bodies.map { (days: storeBodies ? 1 : 400, body: $0) })
    try await harness.addAccount("alice@example.test", password: "a", server: server)
    let sync = await harness.run(storeBodies ? ["sync", "--bodies"] : ["sync"])
    try #require(sync.status == 0, "\(sync.errors)")
    return (harness, server)
  }

  @Test func sanitizingLinesKeepsLineBreaksAndRemovesEveryControl() {
    let shown = TextWidth.sanitizeLines(hostileBodyText)
    #expect(terminalControls(shown).isEmpty, "\(shown.debugDescription)")
    for payload in ["pwned", "dcs-payload", "c1-osc", "c1-dcs", "evil.example", "31m", "2J"] {
      #expect(!shown.contains(payload), "\(payload) in \(shown.debugDescription)")
    }
    #expect(
      shown.split(separator: "\n", omittingEmptySubsequences: false) == [
        "Line one", "Line two red revi", "three", "four", "five", "six", "seven", "eight",
        "nineten", "        tablink end",
      ], "\(shown.debugDescription)")
    // Tabs stop every 8 columns, counting wide characters as two.
    #expect(TextWidth.sanitizeLines("ab\tc\n日本\td") == "ab      c\n日本    d")
    // An unterminated control string hides only the rest of its line.
    #expect(TextWidth.sanitizeLines("a\u{1B}]0;title\nb") == "a\nb")
    #expect(TextWidth.sanitizeLines("x\u{1B}") == "x")
  }

  @Test func textOnATerminalKeepsLinesAndNothingATerminalActsOn() async throws {
    let body = multipartMessage(
      subject: "Hi \u{1B}]0;subject-title\u{07}there", text: hostileBodyText,
      attachments: [
        TestAttachment(name: "filename=\"a.pdf\"", type: "application/pdf", content: binaryContent)
      ])
    let (harness, server) = try await synced([body])
    let id = try await messageReference(harness, uid: 1)

    let result = await harness.run(["show", id], terminal: outputTerminal)
    #expect(result.status == 0, "\(result.errors)")
    #expect(terminalControls(result.output).isEmpty, "\(result.output.debugDescription)")
    #expect(terminalControls(result.errors).isEmpty)
    #expect(!result.output.contains("pwned"))
    #expect(result.output.contains("From: Sender <sender@example.test>\n"))
    #expect(result.output.contains("To: Alice <alice@example.test>\n"))
    #expect(result.output.contains("\n\nLine one\nLine two red revi\nthree\nfour\n"))
    #expect(result.output.contains("Attachments (save them with `mail-app attachment save"))
    #expect(result.output.contains("  1. a.pdf (application/pdf, "))

    // The same when piped, and in a file.
    let piped = await harness.run(["show", id, "--text"])
    #expect(piped.output == result.output)
    let file = harness.directory.appendingPathComponent("message.txt")
    let written = await harness.run(["show", id, "--output", file.path], terminal: outputTerminal)
    #expect(written.status == 0, "\(written.errors)")
    #expect(try String(contentsOf: file, encoding: .utf8) == result.output)
    #expect(permissions(try FileManager.default.attributesOfItem(atPath: file.path)) == 0o600)

    // JSON holds the text exactly, its headers and its attachments.
    let document = try json(await harness.run(["show", id, "--json"]).output)
    #expect(document["format"] as? String == "text")
    #expect((document["text"] as? String)?.contains("\u{1B}]0;pwned-title") == true)
    #expect(document["html"] == nil)
    #expect((document["subject"] as? String)?.hasSuffix("there") == true)
    #expect(
      (document["from"] as? [[String: Any]])?.first?["address"] as? String == "sender@example.test")
    let attachments = try #require(document["attachments"] as? [[String: Any]])
    #expect(attachments.count == 1)
    #expect(attachments.first?["saveAs"] as? String == "a.pdf")
    #expect(document["fetched"] as? Bool == false)

    #expect(!changedFlags(server), "reading marks nothing read")
  }

  @Test func htmlIsNeverWrittenToATerminalWithoutForce() async throws {
    let html =
      "<html><head><style>p{color:red}</style></head><body><p>Hello <b>there</b></p></body></html>"
    let (harness, server) = try await synced([multipartMessage(html: html)])
    let id = try await messageReference(harness, uid: 1)

    let refused = await harness.run(["show", id, "--html"], terminal: outputTerminal)
    #expect(refused.status == ExitStatus.usage)
    #expect(refused.outputBytes.isEmpty)
    #expect(refused.errors.contains("--force"))
    #expect(refused.errors.contains("--html | less"))

    let forced = await harness.run(["show", id, "--html", "--force"], terminal: outputTerminal)
    #expect(forced.status == 0, "\(forced.errors)")
    #expect(forced.output.contains("<b>there</b>"))
    let piped = await harness.run(["show", id, "--html"])
    #expect(piped.status == 0, "\(piped.errors)")
    #expect(piped.output == forced.output)
    let file = harness.directory.appendingPathComponent("message.html")
    let written = await harness.run(
      ["show", id, "--html", "--output", file.path], terminal: outputTerminal)
    #expect(written.status == 0, "\(written.errors)")
    #expect(written.output.hasPrefix("Wrote the HTML of message \(id) ("))
    #expect(try String(contentsOf: file, encoding: .utf8) == piped.output)
    let machine = await harness.run(["show", id, "--html", "--json"], terminal: outputTerminal)
    #expect(machine.status == 0, "\(machine.errors)")
    #expect((try json(machine.output)["html"] as? String) == piped.output)

    // Its text, by default.
    let text = await harness.run(["show", id], terminal: outputTerminal)
    #expect(text.status == 0)
    #expect(text.output.hasSuffix("\n\nHello there\n"), "\(text.output.debugDescription)")
    #expect(!changedFlags(server))
  }

  @Test func remoteImagesAreKeptOnlyWhenAsked() async throws {
    let html =
      "<p>Look<img src=\"https://tracker.example.test/p.gif\" alt=\"pixel\"></p>"
    let (harness, _) = try await synced([multipartMessage(html: html)])
    let id = try await messageReference(harness, uid: 1)

    let blocked = await harness.run(["show", id, "--html"])
    #expect(blocked.status == 0, "\(blocked.errors)")
    #expect(!blocked.output.contains("tracker.example.test"))
    #expect(blocked.errors.contains("1 remote image was removed; pass --remote-images"))
    let blockedDocument = try json(await harness.run(["show", id, "--html", "--json"]).output)
    #expect(blockedDocument["remoteImages"] as? String == "blocked")
    #expect(blockedDocument["blockedRemoteImages"] as? Int == 1)

    let allowed = await harness.run(["show", id, "--html", "--remote-images"])
    #expect(allowed.status == 0, "\(allowed.errors)")
    #expect(allowed.output.contains("https://tracker.example.test/p.gif"))
    #expect(!allowed.errors.contains("removed"))
    let allowedDocument = try json(
      await harness.run(["show", id, "--html", "--remote-images", "--json"]).output)
    #expect(allowedDocument["remoteImages"] as? String == "allowed")
    #expect(allowedDocument["blockedRemoteImages"] as? Int == 0)

    // Only for that call: the next one blocks them again.
    #expect(!(await harness.run(["show", id, "--html"]).output.contains("tracker.example.test")))
    // Raw content is not sanitised, so the flag means nothing there.
    #expect(await harness.run(["show", id, "--raw", "--remote-images"]).status == ExitStatus.usage)
  }

  @Test func anHTMLOnlyMessageIsShownAsText() async throws {
    let html = """
      <html><head><title>T</title><style>.x{color:red}</style></head><body>
      <h1>Title</h1><p>First   paragraph,
      wrapped &amp; joined.</p><ul><li>one</li><li>two</li></ul>
      <div>a<br>b</div><table><tr><td>c1</td><td>c2</td></tr></table>
      <pre>  kept
        spacing</pre><p>&#x41;&lt;&gt;&nbsp;z</p></body></html>
      """
    let (harness, _) = try await synced([multipartMessage(html: html)])
    let id = try await messageReference(harness, uid: 1)
    let document = try json(await harness.run(["show", id, "--json"]).output)
    #expect(
      document["text"] as? String == """
        Title

        First paragraph, wrapped & joined.

        - one
        - two

        a
        b

        c1 c2

          kept
          spacing

        A<> z
        """)

    // A message with only an attachment has no text.
    let (bare, _) = try await synced([
      multipartMessage(attachments: [
        TestAttachment(name: nil, type: "image/png", content: binaryContent)
      ])
    ])
    let bareID = try await messageReference(bare, uid: 1)
    let shown = await bare.run(["show", bareID])
    #expect(shown.output.contains("(This message has no text.)"))
    #expect(shown.output.contains("  1. attachment-1.png (image/png, "))
    // --html of a message without HTML is a document holding its text.
    let (plain, _) = try await synced([multipartMessage(text: "a <b> & c")])
    let plainHTML = await plain.run(["show", try await messageReference(plain, uid: 1), "--html"])
    #expect(plainHTML.output.contains("a &lt;b&gt; &amp; c"))
  }

  @Test func attachmentsAreListedAndSavedByteExact() async throws {
    let body = multipartMessage(
      text: "See attached.",
      attachments: [
        TestAttachment(
          name: "filename=\"report.pdf\"", type: "application/pdf", content: binaryContent),
        TestAttachment(
          name: "filename=\"notes.txt\"", type: "text/plain", content: Data("notes\r\n".utf8)),
      ])
    let (harness, server) = try await synced([body], storeBodies: false)
    let id = try await messageReference(harness, uid: 1)

    let listed = await harness.run(["attachment", "list", id, "--json"])
    #expect(listed.status == 0, "\(listed.errors)")
    let document = try json(listed.output)
    #expect(Set(document.keys) == ["message", "fetched", "attachments"])
    #expect(document["fetched"] as? Bool == true)
    let attachments = try #require(document["attachments"] as? [[String: Any]])
    #expect(attachments.count == 2)
    #expect(Set(attachments[0].keys) == ["index", "name", "saveAs", "type", "size"])
    #expect(attachments[0]["index"] as? Int == 1)
    #expect(attachments[0]["name"] as? String == "report.pdf")
    #expect(attachments[0]["saveAs"] as? String == "report.pdf")
    #expect(attachments[0]["type"] as? String == "application/pdf")
    #expect((attachments[0]["size"] as? Int).map { abs($0 - binaryContent.count) < 8 } == true)
    #expect(attachments[1]["index"] as? Int == 2)
    #expect(attachments[1]["type"] as? String == "text/plain")

    let human = await harness.run(["attachment", "list", id], terminal: outputTerminal)
    #expect(human.status == 0, "\(human.errors)")
    #expect(human.output.contains("NAME"))
    #expect(human.output.contains("report.pdf"))
    #expect(human.output.contains("notes.txt"))

    let directory = harness.directory.appendingPathComponent("saved", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let one = await harness.run(["attachment", "save", id, "1", "--directory", directory.path])
    #expect(one.status == 0, "\(one.errors)")
    let pdf = directory.appendingPathComponent("report.pdf")
    #expect(
      one.output
        == "Saved attachment 1 (\(BodyText.size(Int64(binaryContent.count)))) to \(pdf.path).\n")
    #expect(try Data(contentsOf: pdf) == binaryContent)
    #expect(permissions(try FileManager.default.attributesOfItem(atPath: pdf.path)) == 0o600)

    let all = harness.directory.appendingPathComponent("all", isDirectory: true)
    try FileManager.default.createDirectory(at: all, withIntermediateDirectories: false)
    let saved = await harness.run([
      "attachment", "save", id, "--all", "--directory", all.path, "--json",
    ])
    #expect(saved.status == 0, "\(saved.errors)")
    let savedDocument = try json(saved.output)
    #expect(savedDocument["directory"] as? String == all.path)
    let files = try #require(savedDocument["saved"] as? [[String: Any]])
    #expect(
      files.map { $0["file"] as? String } == [
        all.appendingPathComponent("report.pdf").path, all.appendingPathComponent("notes.txt").path,
      ])
    #expect(files.map { $0["size"] as? Int } == [binaryContent.count, 7])
    #expect(try Data(contentsOf: all.appendingPathComponent("notes.txt")) == Data("notes\r\n".utf8))
    #expect(try Data(contentsOf: all.appendingPathComponent("report.pdf")) == binaryContent)
    let outOfRange = await harness.run(["attachment", "save", id, "3", "--directory", all.path])
    #expect(outOfRange.status == ExitStatus.failure)
    #expect(
      outOfRange.errors.contains("has 2 attachments; list them with `mail-app attachment list"))
    #expect(!changedFlags(server))

    // A message without attachments.
    let (bare, _) = try await synced([Data("Subject: a\r\n\r\nA\r\n".utf8)])
    let bareID = try await messageReference(bare, uid: 1)
    let none = await bare.run(["attachment", "list", bareID])
    #expect(none.status == 0)
    #expect(none.errors.contains("has no attachments"))
    let noneSaved = await bare.run(["attachment", "save", bareID, "--all", "--directory", all.path])
    #expect(noneSaved.status == 0)
    #expect(noneSaved.errors.contains("has no attachments"))
  }

  @Test func savedNamesStayInTheDirectory() async throws {
    let names: [String?] = [
      "filename=\"../../escape.txt\"", "filename=\"/etc/passwd\"",
      "filename*=utf-8''nul%00byte.txt", "filename=\".hidden\"", "filename=\"dir\\\\sub/name.txt\"",
      "filename=\"..\"", "filename=\"....\"",
      "filename=\"\(String(repeating: "x", count: 300)).pdf\"",
      "filename=\"CON.txt\"", nil, "filename=\"same.txt\"", "filename=\"SAME.txt\"",
      "filename=\"\u{202E}fdp.exe\"",
    ]
    let body = multipartMessage(
      text: "Hostile names.",
      attachments: names.enumerated().map { offset, name in
        TestAttachment(
          name: name, type: "application/pdf", content: Data("file \(offset + 1)".utf8))
      })
    let (harness, _) = try await synced([body])
    let id = try await messageReference(harness, uid: 1)
    let outer = harness.directory.appendingPathComponent("outer", isDirectory: true)
    let directory = outer.appendingPathComponent("inner", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    let result = await harness.run([
      "attachment", "save", id, "--all", "--directory", directory.path, "--json",
    ])
    #expect(result.status == 0, "\(result.errors)")
    let saved = try #require(try json(result.output)["saved"] as? [[String: Any]])
    #expect(saved.count == names.count)
    let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    #expect(entries.count == names.count, "\(entries)")
    #expect(try FileManager.default.contentsOfDirectory(atPath: outer.path) == ["inner"])
    #expect(
      !FileManager.default.fileExists(
        atPath: harness.directory.appendingPathComponent("escape.txt").path))
    for (offset, file) in saved.enumerated() {
      let path = try #require(file["file"] as? String)
      let name = try #require(file["saveAs"] as? String)
      #expect(path == directory.appendingPathComponent(name).path)
      #expect(!name.hasPrefix("."), "\(name)")
      #expect(!name.contains("/") && !name.contains("\\") && !name.contains("\u{0}"))
      #expect(name.utf8.count <= AttachmentName.maximumBytes)
      #expect(terminalControls(name).isEmpty)
      #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("file \(offset + 1)".utf8))
    }
    #expect(
      saved.map { $0["saveAs"] as? String }.prefix(7).map { $0 ?? "" } == [
        "escape.txt", "passwd", "nulbyte.txt", "hidden", "name.txt", "attachment-6.pdf",
        "attachment-7.pdf",
      ])
    #expect(saved[8]["saveAs"] as? String == "_CON.txt")
    #expect(saved[9]["saveAs"] as? String == "attachment-10.pdf")
    #expect(saved[9]["name"] == nil)
    #expect(saved[10]["saveAs"] as? String == "same.txt")
    #expect(saved[11]["saveAs"] as? String == "SAME (2).txt")
    #expect(saved[12]["saveAs"] as? String == "fdp.exe")
    #expect(saved[0]["name"] as? String == "../../escape.txt", "the sender's name, exact")
  }

  /// Each name is made safe by the core's cleaner (its cases are in `MailContentTests`), then
  /// numbered where two would share one.
  @Test func namesAreMadeSafeAndDistinct() {
    #expect(
      AttachmentName.names([
        ("../../escape.txt", "text/plain"), (nil, "application/pdf"), ("\u{E000}", "image/png"),
        ("CON.txt", "text/plain"),
      ]) == ["escape.txt", "attachment-2.pdf", "attachment-3.png", "_CON.txt"])
    #expect(
      AttachmentName.names([
        ("same.txt", "text/plain"), ("SAME.txt", "text/plain"), ("same.txt", "text/plain"),
        (nil, "text/plain"), ("attachment-4.txt", "text/plain"), ("Cafe\u{301}", "text/plain"),
        ("Café", "text/plain"),
      ]) == [
        "same.txt", "SAME (2).txt", "same (3).txt", "attachment-4.txt", "attachment-4 (2).txt",
        "Cafe\u{301}", "Café (2)",
      ])
  }

  @Test func existingFilesAreNeverReplacedWithoutForce() async throws {
    let body = multipartMessage(
      text: "Two files.",
      attachments: [
        TestAttachment(name: "filename=\"a.pdf\"", type: "application/pdf", content: binaryContent),
        TestAttachment(name: "filename=\"b.txt\"", type: "text/plain", content: Data("b".utf8)),
      ])
    let (harness, _) = try await synced([body])
    let id = try await messageReference(harness, uid: 1)
    let directory = harness.directory.appendingPathComponent("saved", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let a = directory.appendingPathComponent("a.pdf")
    let b = directory.appendingPathComponent("b.txt")
    try Data("mine".utf8).write(to: a)

    let refused = await harness.run([
      "attachment", "save", id, "1", "--directory", directory.path, "--json",
    ])
    #expect(refused.status == ExitStatus.failure)
    #expect(try errorCode(refused) == "alreadyExists")
    #expect(try Data(contentsOf: a) == Data("mine".utf8))
    // With --all, nothing is saved when one file exists.
    let all = await harness.run(["attachment", "save", id, "--all", "--directory", directory.path])
    #expect(all.status == ExitStatus.failure)
    #expect(all.errors.contains("pass --force to replace it"))
    #expect(!FileManager.default.fileExists(atPath: b.path))

    let replaced = await harness.run([
      "attachment", "save", id, "--all", "--directory", directory.path, "--force",
    ])
    #expect(replaced.status == 0, "\(replaced.errors)")
    #expect(try Data(contentsOf: a) == binaryContent)
    #expect(try Data(contentsOf: b) == Data("b".utf8))
    #expect(permissions(try FileManager.default.attributesOfItem(atPath: a.path)) == 0o600)

    // A link is replaced, never followed, with or without its target.
    let outside = harness.directory.appendingPathComponent("outside.txt")
    try Data("outside".utf8).write(to: outside)
    try FileManager.default.removeItem(at: a)
    try FileManager.default.createSymbolicLink(at: a, withDestinationURL: outside)
    let dangling = harness.directory.appendingPathComponent("dangling.txt")
    try FileManager.default.removeItem(at: b)
    try FileManager.default.createSymbolicLink(at: b, withDestinationURL: dangling)
    let linked = await harness.run([
      "attachment", "save", id, "--all", "--directory", directory.path, "--json",
    ])
    #expect(linked.status == ExitStatus.failure)
    #expect(try errorCode(linked) == "alreadyExists")
    let forced = await harness.run([
      "attachment", "save", id, "--all", "--directory", directory.path, "--force",
    ])
    #expect(forced.status == 0, "\(forced.errors)")
    #expect(try Data(contentsOf: outside) == Data("outside".utf8))
    #expect(!FileManager.default.fileExists(atPath: dangling.path))
    for file in [a, b] {
      let type =
        try FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType
      #expect(type == .typeRegular, "\(file.lastPathComponent)")
    }
    #expect(try Data(contentsOf: a) == binaryContent)
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    #expect(leftovers.sorted() == ["a.pdf", "b.txt"], "no temporary file is left")

    // A directory in the way is not replaced.
    try FileManager.default.removeItem(at: b)
    try FileManager.default.createDirectory(at: b, withIntermediateDirectories: false)
    let blocked = await harness.run([
      "attachment", "save", id, "2", "--directory", directory.path, "--force",
    ])
    #expect(blocked.status == ExitStatus.failure)
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == [
        "a.pdf", "b.txt",
      ])
  }

  @Test func theQuarantineValueHasTheSystemsFormat() throws {
    let id = try #require(UUID(uuidString: "A831AD01-9B94-4C04-870C-00B25346690B"))
    #expect(
      Quarantine.value(at: Date(timeIntervalSince1970: 1_796_449_282.7), id: id)
        == "0081;6b13a402;mail-app;A831AD01-9B94-4C04-870C-00B25346690B")
    #expect(
      Quarantine.value(at: Date(timeIntervalSince1970: 255), id: id).hasPrefix("0081;000000ff;"))
  }

  #if canImport(Darwin)
    /// The quarantine attribute of the file at `url`, if it has one.
    func quarantine(_ url: URL) -> String? {
      let size = getxattr(url.path, Quarantine.attribute, nil, 0, 0, XATTR_NOFOLLOW)
      guard size > 0 else { return nil }
      var bytes = [UInt8](repeating: 0, count: size)
      let read = getxattr(url.path, Quarantine.attribute, &bytes, size, 0, XATTR_NOFOLLOW)
      guard read == size else { return nil }
      return String(decoding: bytes, as: UTF8.self)
    }

    /// Every file written from a message carries macOS's quarantine: attachments saved, with
    /// or without replacing a file, and what `show --output` writes, in every format.
    @Test func filesWrittenFromAMessageAreQuarantined() async throws {
      let body = multipartMessage(
        html: "<p>Hello</p>",
        attachments: [
          TestAttachment(
            name: "filename=\"run.command\"", type: "application/octet-stream",
            content: Data("#!/bin/sh\n".utf8))
        ])
      let (harness, _) = try await synced([body])
      let id = try await messageReference(harness, uid: 1)
      let directory = harness.directory.appendingPathComponent("saved", isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
      let file = directory.appendingPathComponent("run.command")
      let expected = #/0081;[0-9a-f]{8};mail-app;[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}/#

      for arguments in [[], ["--force"]] {
        let saved = await harness.run(
          ["attachment", "save", id, "1", "--directory", directory.path] + arguments)
        #expect(saved.status == 0, "\(saved.errors)")
        let value = try #require(quarantine(file), "\(arguments)")
        #expect(value.wholeMatch(of: expected) != nil, "\(value)")
      }
      for format in [[], ["--html"], ["--raw"]] {
        let output = harness.directory.appendingPathComponent("shown-\(format.first ?? "text")")
        for force in [[], ["--force"]] {
          let shown = await harness.run(
            ["show", id, "--output", output.path] + format + force, terminal: outputTerminal)
          #expect(shown.status == 0, "\(shown.errors)")
          let value = try #require(quarantine(output), "\(format) \(force)")
          #expect(value.wholeMatch(of: expected) != nil, "\(value)")
        }
      }
    }
  #endif

  @Test func exitStatusesAreThoseOfShow() async throws {
    let body = multipartMessage(
      text: "One file.",
      attachments: [
        TestAttachment(name: "filename=\"a.pdf\"", type: "application/pdf", content: binaryContent)
      ])
    let (harness, server) = try await synced([body], storeBodies: false)
    let id = try await messageReference(harness, uid: 1)
    let directory = harness.directory.path
    for arguments in [
      ["attachment", "list", "abc"], ["attachment", "save", "0", "1"],
      ["attachment", "save", id], ["attachment", "save", id, "1", "--all"],
      ["attachment", "save", id, "0"], ["show", "abc"], ["show", id, "--html", "--raw"],
    ] {
      let result = await harness.run(arguments + ["--json"])
      #expect(result.status == ExitStatus.usage, "\(arguments)")
      #expect(try errorCode(result) == "usage", "\(arguments)")
    }
    for arguments in [
      ["attachment", "list", "999999"], ["attachment", "save", "999999", "1"],
      ["show", "999999"], ["show", "999999", "--html"],
      ["attachment", "save", id, "1", "--directory", directory + "/missing"],
    ] {
      let result = await harness.run(arguments + ["--json"])
      #expect(result.status == ExitStatus.failure, "\(arguments)")
      #expect(try errorCode(result) == "notFound", "\(arguments)")
    }

    // Unreachable and not stored: as for `show --raw`.
    harness.failConnections(
      to: "imap.example.test",
      with: MailProviderError(.transient, "connection refused", sessionEnded: true))
    for arguments in [["show", id], ["attachment", "list", id]] {
      let result = await harness.run(arguments + ["--json"])
      #expect(result.status == ExitStatus.failure, "\(arguments)")
      #expect(try errorCode(result) == "network", "\(arguments)")
    }
    harness.failConnections(
      to: "imap.example.test",
      with: MailProviderError(.authenticationRejected, "rejected", sessionEnded: true))
    let rejected = await harness.run(["attachment", "list", id, "--json"])
    #expect(rejected.status == ExitStatus.needsAttention)
    #expect(!changedFlags(server))
  }

  @Test func anInterruptedFetchStopsTheSave() async throws {
    let body = multipartMessage(
      text: "One file.",
      attachments: [
        TestAttachment(name: "filename=\"a.pdf\"", type: "application/pdf", content: binaryContent)
      ])
    let (harness, server) = try await synced([body], storeBodies: false)
    let id = try await messageReference(harness, uid: 1)
    server.hangNext(.fetchBody)
    // The fetch never ends; the interrupt stops it.
    let run = Task {
      await harness.run(["attachment", "save", id, "1", "--directory", harness.directory.path])
    }
    await server.waitForHangingCalls(1)
    #expect(harness.interrupt(), "the command listens while it fetches")
    let result = await run.value
    #expect(result.status == ExitStatus.interrupted, "\(result.errors)")
    #expect(
      !FileManager.default.fileExists(
        atPath: harness.directory.appendingPathComponent("a.pdf").path))
  }

  @Test func namesThatAFileSystemFoldsTogetherAreNumbered() {
    // Full case folding and compatibility forms, as APFS and HFS+ compare names.
    for (one, other) in [
      ("Straße.txt", "STRASSE.txt"), ("ﬁle.txt", "FILE.txt"), ("ﬁle.txt", "file.txt"),
      ("σοφός.txt", "ΣΟΦΌΣ.txt"), ("σοφός", "ΣΟΦΌΣ"), ("µ.txt", "μ.txt"), ("ſ.txt", "S.txt"),
      ("Cafe\u{301}.txt", "CAFÉ.txt"), ("ＡＢ.txt", "ab.txt"), ("ẞ.txt", "ß.txt"),
      ("ẞ.txt", "ss.txt"), ("STRAẞE", "strasse"),
    ] {
      #expect(AttachmentName.key(one) == AttachmentName.key(other), "\(one) and \(other)")
    }
    #expect(AttachmentName.key("a.txt") != AttachmentName.key("b.txt"))
    #expect(
      AttachmentName.names([("Straße.txt", "text/plain"), ("STRASSE.txt", "text/plain")]) == [
        "Straße.txt", "STRASSE (2).txt",
      ])
  }

  @Test func numberedNamesStayWithinTheLimit() {
    for stem in [String(repeating: "a", count: 196), String(repeating: "é", count: 98)] {
      let name = AttachmentName.names([(stem + ".pdf", "application/pdf")])[0]
      #expect(name.utf8.count == AttachmentName.maximumBytes)
      let names = AttachmentName.names(
        Array(repeating: (fileName: stem + ".pdf", mediaType: "application/pdf"), count: 12))
      #expect(Set(names).count == 12)
      for numbered in names {
        #expect(numbered.utf8.count <= AttachmentName.maximumBytes, "\(numbered)")
        #expect(numbered.hasSuffix(".pdf"))
      }
      #expect(names[11].hasSuffix(" (12).pdf"))
    }
  }

  @Test func aSaveNeverReplacesAFileItSaved() async throws {
    // Two attachments whose names lead to one file, by a rule the names' comparison does not
    // know: here the very same name.
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "mail-cli-save-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    func job(_ index: Int, _ content: String) -> AttachmentSaveCommand.SaveJob {
      AttachmentSaveCommand.SaveJob(
        info: AttachmentInfo(
          index: index, name: "a.txt", saveAs: "a.txt", type: "text/plain", size: 1)
      ) { try Data(content.utf8).write(to: $0, options: .withoutOverwriting) }
    }
    for replacing in [false, true] {
      for file in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
        try FileManager.default.removeItem(at: folder.appendingPathComponent(file))
      }
      var saved: [AttachmentSaveCommand.Saved] = []
      try await AttachmentSaveCommand.saveAll(
        [job(1, "first"), job(2, "second"), job(3, "third")], in: folder, replacing: replacing
      ) { saved.append($0) }
      #expect(saved.map(\.saveAs) == ["a.txt", "a (2).txt", "a (3).txt"], "\(replacing)")
      for (name, content) in [("a.txt", "first"), ("a (2).txt", "second"), ("a (3).txt", "third")] {
        #expect(
          try Data(contentsOf: folder.appendingPathComponent(name)) == Data(content.utf8),
          "\(name), replacing: \(replacing)")
      }
    }
  }

  @Test func namesTheVolumeFoldsTogetherAreBothSaved() async throws {
    let body = multipartMessage(
      text: "Two names, one file on a volume that ignores case.",
      attachments: [
        TestAttachment(
          name: "filename*=UTF-8''Stra%C3%9Fe.txt", type: "text/plain", content: Data("first".utf8)),
        TestAttachment(
          name: "filename=\"STRASSE.txt\"", type: "text/plain", content: Data("second".utf8)),
      ])
    let (harness, _) = try await synced([body])
    let id = try await messageReference(harness, uid: 1)
    for force in [false, true] {
      let directory = harness.directory.appendingPathComponent("saved-\(force)", isDirectory: true)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
      let result = await harness.run(
        ["attachment", "save", id, "--all", "--directory", directory.path, "--json"]
          + (force ? ["--force"] : []))
      #expect(result.status == 0, "\(result.errors)")
      let saved = try #require(try json(result.output)["saved"] as? [[String: Any]])
      #expect(saved.count == 2)
      var contents: [String] = []
      for file in saved.compactMap({ $0["file"] as? String }) {
        contents.append(
          String(decoding: try Data(contentsOf: URL(fileURLWithPath: file)), as: UTF8.self))
      }
      #expect(contents == ["first", "second"], "--force: \(force)")
      #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 2)
    }
  }

  @Test func aFailedSaveReportsWhatItSaved() async throws {
    let body = multipartMessage(
      text: "Two files.",
      attachments: [
        TestAttachment(name: "filename=\"a.pdf\"", type: "application/pdf", content: binaryContent),
        TestAttachment(name: "filename=\"b.txt\"", type: "text/plain", content: Data("b".utf8)),
      ])
    let (harness, _) = try await synced([body])
    let id = try await messageReference(harness, uid: 1)
    let directory = harness.directory.appendingPathComponent("saved", isDirectory: true)
    // A directory where the second goes: the first is saved, the second fails.
    try FileManager.default.createDirectory(
      at: directory.appendingPathComponent("b.txt"), withIntermediateDirectories: true)
    let result = await harness.run([
      "attachment", "save", id, "--all", "--force", "--directory", directory.path, "--json",
    ])
    #expect(result.status == ExitStatus.failure)
    #expect(result.output.isEmpty)
    let document = try json(result.errors)
    #expect((document["error"] as? [String: Any])?["code"] as? String == "failed")
    let saved = try #require(document["saved"] as? [[String: Any]])
    #expect(saved.count == 1)
    #expect(saved.first?["saveAs"] as? String == "a.pdf")
    #expect(saved.first?["size"] as? Int == binaryContent.count)
    #expect(
      try Data(contentsOf: directory.appendingPathComponent("a.pdf")) == binaryContent)
    // An error before anything is saved reports an empty list.
    let early = await harness.run([
      "attachment", "save", id, "9", "--directory", directory.path, "--json",
    ])
    #expect(try errorCode(early) == "notFound")
    #expect((try json(early.errors)["saved"] as? [Any])?.isEmpty == true)
  }

  @Test func anInterruptWhileWritingIsNeverLost() async throws {
    let body = multipartMessage(
      html: "<p>Hello</p>",
      attachments: [
        TestAttachment(name: "filename=\"a.pdf\"", type: "application/pdf", content: binaryContent)
      ])
    let (harness, _) = try await synced([body])
    let id = try await messageReference(harness, uid: 1)
    let file = harness.directory.appendingPathComponent("out.html")
    let commands = [
      ["show", id], ["show", id, "--html"], ["show", id, "--json"],
      ["show", id, "--html", "--output", file.path, "--force"],
      ["attachment", "list", id], ["attachment", "list", id, "--json"],
      ["attachment", "save", id, "--all", "--force", "--directory", harness.directory.path],
      [
        "attachment", "save", id, "--all", "--force", "--directory", harness.directory.path,
        "--json",
      ],
    ]
    for arguments in commands {
      // A signal while the command writes its output (to a pipe, which may be full): the
      // command still listens, so it stops or finishes, and the signal is never ignored.
      let output = CapturedOutput()
      let sent = Once()
      output.onWrite { [harness] in
        if sent.first() { harness.interrupt() }
      }
      let before = harness.droppedInterrupts
      let result = await harness.run(arguments, output: output)
      #expect(!sent.first(), "\(arguments) wrote its output")
      #expect(harness.droppedInterrupts == before, "\(arguments)")
      #expect(
        [0, ExitStatus.interrupted].contains(result.status), "\(arguments): \(result.errors)")
    }
  }

  @Test func textTheHTMLHidesIsNotShown() async throws {
    let html = """
      <p><span style="display:none">HIDDEN</span>visible</p>\
      <div style="visibility: hidden">invisibleone<span style="visibility:visible">shownone</span>\
      </div><p style="font-size:0">zerosize<span style="font-size: 12px">showntwo</span></p>\
      <div style="opacity:0">transparent<b style="opacity:1">stillgone</b></div>\
      <p style="DISPLAY: NONE !important">capitals</p><p style="font-size:0.0em">zeroem</p>\
      <div style="display:none"><p>nested</p><br>gone</div><p>end</p>
      """
    let (harness, _) = try await synced([multipartMessage(html: html)])
    let id = try await messageReference(harness, uid: 1)
    let shownHTML = await harness.run(["show", id, "--html"])
    #expect(shownHTML.output.contains("display:none") || shownHTML.output.contains("display: none"))
    let text = try #require(
      try json(await harness.run(["show", id, "--json"]).output)["text"] as? String)
    for hidden in [
      "HIDDEN", "invisibleone", "zerosize", "transparent", "stillgone", "capitals", "zeroem",
      "nested", "gone",
    ] {
      #expect(!text.contains(hidden), "\(hidden) in \(text.debugDescription)")
    }
    #expect(text == "visible\n\nshownone\n\nshowntwo\n\nend", "\(text.debugDescription)")
  }

  /// A declaration hides text only when a browser would apply it: a `;` inside quotes or
  /// parentheses does not end a declaration, and a value that is not exactly one valid token
  /// is ignored. Through `show`, after the sanitiser.
  @Test func textTheHTMLOnlySeemsToHideIsShown() async throws {
    let html = """
      <p style='font-family:"a;display:none;b"'>quoted</p>\
      <p style="font-size:0zz">unknownunit</p><p style="font-size:0x">badunit</p>\
      <p style="font-size:0 0">twosizes</p><p style="opacity:0 0">twoopacities</p>\
      <p style="font-size:0px">gonepx</p>\
      <div style="font-size:0"><p style="font-size:medium">keyword</p>\
      <p style="font-size:small">smallkeyword</p>\
      <p style="font-size:calc(1em + 2px)">calculated</p>\
      <p style="font-size:initial">initialsize</p>\
      <p style="font-size:1em">relativeem</p><p style="font-size:50%">relativepercent</p></div>\
      <div style="visibility:hidden"><p style="visibility:initial">initialvisibility</p></div>
      """
    let (harness, _) = try await synced([multipartMessage(html: html)])
    let id = try await messageReference(harness, uid: 1)
    let text = try #require(
      try json(await harness.run(["show", id, "--json"]).output)["text"] as? String)
    for shown in [
      "quoted", "unknownunit", "badunit", "twosizes", "twoopacities", "keyword", "smallkeyword",
      "calculated", "initialsize", "initialvisibility",
    ] {
      #expect(text.contains(shown), "\(shown) not in \(text.debugDescription)")
    }
    // A size relative to the parent's font is zero under a zero-sized parent, in WebKit too.
    for hidden in ["gonepx", "relativeem", "relativepercent"] {
      #expect(!text.contains(hidden), "\(hidden) in \(text.debugDescription)")
    }
  }

  /// The inline-style reading on its own, without the sanitiser in front of it.
  @Test func onlyValidDeclarationsHideText() {
    let shown = [
      #"<p style='font-family:"a;display:none;b"'>X</p>"#,
      #"<p style="font-family:&quot;a;display:none;b&quot;">X</p>"#,
      #"<p style="font-family:'a\';display:none;b'">X</p>"#,
      #"<p style="background:url(a;display:none)">X</p>"#,
      #"<p style="font-size:0zz">X</p>"#, #"<p style="font-size:0x">X</p>"#,
      #"<p style="font-size:0 0">X</p>"#, #"<p style="font-size:0e">X</p>"#,
      #"<p style="font-size:-0x">X</p>"#, #"<p style="opacity:0 0">X</p>"#,
      #"<p style="opacity:0px">X</p>"#, #"<p style="display:none none">X</p>"#,
      #"<p style="display:none important">X</p>"#, #"<p style="visibility:hidden 1">X</p>"#,
      #"<div style="visibility:hidden"><p style="visibility:visible">X</p></div>"#,
      // Under a zero-sized or invisible parent, any value that gives a size or visibility of
      // its own shows the text again.
      #"<div style="font-size:0"><p style="font-size:medium">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:xx-small">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:smaller">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:initial">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:revert">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:calc(1em + 2px)">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:max(1em, 2px)">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:var(--size)">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:12px">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:1rem">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:2vw">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:1lh">X</p></div>"#,
      #"<div style="visibility:hidden"><p style="visibility:initial">X</p></div>"#,
      #"<div style="visibility:hidden"><p style="visibility:revert">X</p></div>"#,
      #"<div style="visibility:hidden"><p style="visibility:var(--v)">X</p></div>"#,
    ]
    for html in shown {
      #expect(HTMLText.text(from: html).contains("X"), "\(html)")
    }
    let hidden = [
      #"<p style="display:none">X</p>"#, #"<p style="DISPLAY : NONE ! important">X</p>"#,
      #"<p style="color:red;display:none!IMPORTANT">X</p>"#, #"<p style="font-size:0">X</p>"#,
      #"<p style="font-size:0.0em">X</p>"#, #"<p style="font-size:0PX">X</p>"#,
      #"<p style="font-size:0%">X</p>"#, #"<p style="font-size:+.0e0rem">X</p>"#,
      #"<p style="opacity:0">X</p>"#, #"<p style="opacity:0.0">X</p>"#,
      #"<p style="opacity:0%">X</p>"#, #"<p style="opacity:-1">X</p>"#,
      #"<p style="visibility:collapse">X</p>"#,
      #"<p style="font-family:&quot;a;b&quot;;display:none">X</p>"#,
      #"<div style="visibility:hidden"><p style="visibility:bogus">X</p></div>"#,
      // Only `inherit`, `unset`, invalid values and sizes relative to a zero parent's font
      // keep the parent's state.
      #"<div style="visibility:hidden"><p style="visibility:inherit">X</p></div>"#,
      #"<div style="visibility:hidden"><p style="visibility:unset">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:inherit">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:unset">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:bogus">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:1em">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:50%">X</p></div>"#,
      #"<div style="font-size:0"><p style="font-size:2ex">X</p></div>"#,
      #"<div style="font-size:12px"><p style="font-size:0em">X</p></div>"#,
    ]
    for html in hidden {
      #expect(!HTMLText.text(from: html).contains("X"), "\(html)")
    }
  }
}
