import Foundation
import Synchronization
import Testing

/// The built command-line client, run as a subprocess against the local test server, as a
/// person or a script would run it. Run by `scripts/integration.sh`, which builds the
/// executable and exports `MAIL_APP_CLI` with its path; skipped without it and the
/// `MAIL_TEST_*` variables.
///
/// The client keeps its secrets in a test credential file (selected by
/// `MAIL_APP_INSECURE_TEST_CREDENTIALS_FILE`, honoured only by debug and test builds), never
/// in the user's Keychain.
@Suite(
  .serialized, .timeLimit(.minutes(5)),
  .enabled(if: CLITestServer.current != nil, "needs MAIL_APP_CLI and the MAIL_TEST_* environment"))
struct CLIServerTests {
  private var server: CLITestServer { CLITestServer.current! }

  @Test func twoAccountsSyncListAndVerifyThenFollowServerChanges() async throws {
    let client = try CLIClient(server)
    defer { client.cleanUp() }
    let marker = UUID().uuidString.prefix(8)
    try server.deliver(to: "INBOX", of: server.alice, subject: "Привет из теста \(marker)")
    try server.deliver(to: "INBOX", of: server.bob, subject: "bob \(marker)")

    for user in [server.alice, server.bob] {
      let added = try client.run(
        [
          "account", "add", "--email", "\(user.name)@example.test", "--host", server.host,
          "--port", String(server.plainPort), "--security", "none", "--username", user.name,
          "--password-stdin", "--json",
        ], stdin: user.password + "\n")
      #expect(added.status == 0, "\(added.errors)")
      #expect(!added.output.contains(user.password) && !added.errors.contains(user.password))
    }

    let sync = try client.run(["sync", "--json"])
    #expect(sync.status == 0, "\(sync.output)\(sync.errors)")
    let summary = try #require(try jsonLines(sync.output).last)
    #expect(summary["type"] as? String == "summary")
    #expect(summary["result"] as? String == "ok")

    let mailboxes = try json(try client.run(["mailboxes", "--json"]).output)
    let groups = try #require(mailboxes["accounts"] as? [[String: Any]])
    #expect(groups.count == 2)
    for group in groups {
      let list = try #require(group["mailboxes"] as? [[String: Any]])
      let inbox = try #require(list.first { $0["path"] as? String == "INBOX" })
      #expect(inbox["role"] as? String == "inbox")
      let email = try #require((group["account"] as? [String: Any])?["email"] as? String)
      let user = email.hasPrefix(server.alice.name) ? server.alice : server.bob
      #expect(inbox["messages"] as? Int == (try server.messageCount("INBOX", of: user)))
    }

    let unified = try json(try client.run(["messages", "--limit", "1000", "--json"]).output)
    let subjects = (unified["messages"] as? [[String: Any]] ?? []).compactMap {
      $0["subject"] as? String
    }
    #expect(subjects.contains("Привет из теста \(marker)"))
    #expect(subjects.contains("bob \(marker)"))
    let human = try client.run(["messages", "--limit", "5"])
    #expect(human.status == 0)
    #expect(human.output.hasPrefix("ID  DATE"))

    try expectVerified(client)

    // The server changes: new mail, a flag, an expunge.
    for index in 1...2 {
      try server.deliver(to: "INBOX", of: server.alice, subject: "new \(index) \(marker)")
    }
    let bobUID = try #require(try server.uids("INBOX", of: server.bob).last)
    let aliceFirst = try #require(try server.uids("INBOX", of: server.alice).first)
    try server.doveadm([
      "flags", "add", "-u", server.bob.name, "\\Flagged", "mailbox", "INBOX", "uid", String(bobUID),
    ])
    try server.doveadm([
      "expunge", "-u", server.alice.name, "mailbox", "INBOX", "uid", String(aliceFirst),
    ])
    let stale = try client.run(["verify", "--account", "alice@example.test"])
    #expect(stale.status == 3, "\(stale.output)")
    #expect(stale.output.contains("mismatch"))

    let again = try client.run(["sync"])
    #expect(again.status == 0, "\(again.output)\(again.errors)")
    try expectVerified(client)
    let bobInbox = try json(
      try client.run(["messages", "--account", "bob@example.test", "--limit", "1000", "--json"])
        .output)
    let flagged = (bobInbox["messages"] as? [[String: Any]] ?? []).first {
      $0["uid"] as? Int == Int(bobUID)
    }
    #expect((flagged?["flags"] as? [String])?.contains("flagged") == true)

    // The secret is in the credential file only.
    let bytes = try client.dataBytes()
    #expect(bytes.range(of: Data(server.alice.password.utf8)) == nil)
    #expect(bytes.range(of: Data(server.bob.password.utf8)) == nil)
  }

  @Test func wrongPasswordAndUnreachableServerAreClassified() throws {
    let client = try CLIClient(server)
    defer { client.cleanUp() }
    let wrong = try client.run(
      [
        "account", "add", "--email", "alice@example.test", "--host", server.host, "--port",
        String(server.plainPort), "--security", "none", "--username", server.alice.name,
        "--password-stdin", "--json",
      ], stdin: "not-the-password-42\n")
    #expect(wrong.status == 2)
    let error = try #require(try lastJSONLine(wrong.errors)["error"] as? [String: Any])
    #expect(error["code"] as? String == "authenticationRejected")
    #expect(!wrong.errors.contains("not-the-password-42"))
    #expect(!wrong.output.contains("not-the-password-42"))
    let human = try client.run(
      [
        "account", "add", "--email", "alice@example.test", "--host", server.host, "--port",
        String(server.plainPort), "--security", "none", "--username", server.alice.name,
        "--password-stdin",
      ], stdin: "not-the-password-42\n")
    #expect(human.status == 2)
    #expect(human.errors.contains("rejected the user name or password"))

    // Nothing listens on port 1 of localhost.
    let unreachable = try client.run(
      [
        "account", "add", "--email", "alice@example.test", "--host", "127.0.0.1", "--port", "1",
        "--security", "none", "--password-stdin", "--json",
      ], stdin: server.alice.password + "\n")
    #expect(unreachable.status == 1)
    let networkError = try #require(try lastJSONLine(unreachable.errors)["error"] as? [String: Any])
    #expect(networkError["code"] as? String == "network")

    let accounts = try json(try client.run(["account", "list", "--json"]).output)
    #expect((accounts["accounts"] as? [Any])?.isEmpty == true)
  }

  @Test func interruptingWatchStopsCleanlyAndTheNextSyncResumes() async throws {
    let client = try CLIClient(server)
    defer { client.cleanUp() }
    let bulk = "CLIBulk-\(UUID().uuidString.prefix(8))"
    try server.writeMessages(to: bulk, of: server.bob, count: 6_000)
    let added = try client.run(
      [
        "account", "add", "--email", "bob@example.test", "--host", server.host, "--port",
        String(server.plainPort), "--security", "none", "--username", server.bob.name,
        "--password-stdin",
      ], stdin: server.bob.password + "\n")
    try #require(added.status == 0, "\(added.errors)")

    // SIGINT while the first pass runs (as soon as the first mailbox is done).
    let watch = try client.start(["sync", "--watch", "--json"])
    try await watch.waitForOutput("\"type\":\"mailbox\"")
    watch.process.interrupt()
    let watched = await watch.finish()
    #expect(watched.status == 0, "\(watched.output)\(watched.errors)")
    #expect(watched.output.hasSuffix("{\"type\":\"stopped\"}\n"))

    // SIGTERM during a one-pass sync: interrupted (130), or done if it was faster.
    let once = try client.start(["sync", "--json"])
    try await once.waitForOutput("\"type\":\"mailbox\"")
    once.process.terminate()
    let terminated = await once.finish()
    #expect([0, 130].contains(terminated.status), "\(terminated.output)\(terminated.errors)")

    let resumed = try client.run(["sync"])
    #expect(resumed.status == 0, "\(resumed.output)\(resumed.errors)")
    try expectVerified(client)
    let status = try json(try client.run(["status", "--json"]).output)
    #expect(
      ((status["accounts"] as? [[String: Any]])?.first)?["state"] as? String == "synced")
  }

  /// Bodies: `sync --bodies` stores those of the retention period, `show` writes them exactly
  /// (8-bit, CRLF), fetches older ones on demand, and works while `sync --watch` runs.
  @Test func bodiesAreDownloadedShownAndFetchedOnDemand() async throws {
    let client = try CLIClient(server)
    defer { client.cleanUp() }
    let mailbox = "CLIBodies-\(UUID().uuidString.prefix(8))"
    let now = Date()
    let recent = server.eightBitMessage("recent \(mailbox)")
    let old = server.eightBitMessage("old \(mailbox)")
    let older = server.eightBitMessage("older \(mailbox)")
    try server.writeRaw(
      [
        (recent, now - 86_400), (old, now - 400 * 86_400), (older, now - 500 * 86_400),
      ], to: mailbox, of: server.alice)
    let added = try client.run(
      [
        "account", "add", "--email", "alice@example.test", "--host", server.host, "--port",
        String(server.plainPort), "--security", "none", "--username", server.alice.name,
        "--password-stdin",
      ], stdin: server.alice.password + "\n")
    try #require(added.status == 0, "\(added.errors)")

    let sync = try client.run(["sync", "--bodies", "--json"])
    #expect(sync.status == 0, "\(sync.output)\(sync.errors)")
    let summary = try #require(try jsonLines(sync.output).last)
    let bodies = try #require(
      ((summary["accounts"] as? [[String: Any]])?.first)?["bodies"] as? [String: Any])
    #expect(bodies["result"] as? String == "completed", "\(summary)")
    #expect(bodies["queued"] as? Int == 0)
    #expect((bodies["downloaded"] as? Int ?? 0) >= 1)

    let listed = try json(
      try client.run([
        "messages", "--account", "alice@example.test", "--mailbox", mailbox, "--json",
      ]).output)
    var ids: [String: String] = [:]
    for message in listed["messages"] as? [[String: Any]] ?? [] {
      if let subject = message["subject"] as? String, let id = message["id"] as? String {
        ids[subject] = id
      }
    }
    let recentID = try #require(ids["recent \(mailbox)"])
    let oldID = try #require(ids["old \(mailbox)"])
    let olderID = try #require(ids["older \(mailbox)"])

    // Stored by the download: exact bytes, not fetched now.
    let shown = try client.run(["show", "--raw", recentID])
    #expect(shown.status == 0, "\(shown.errors)")
    #expect(shown.outputBytes == recent, "the stored body is the fixture, byte for byte")
    let stored = try json(try client.run(["show", "--raw", recentID, "--json"]).output)
    #expect(stored["fetched"] as? Bool == false)

    // Outside the retention period: fetched on demand, then stored.
    let fetched = try client.run(["show", "--raw", oldID])
    #expect(fetched.status == 0, "\(fetched.errors)")
    #expect(fetched.outputBytes == old)
    #expect(fetched.errors.contains("Fetching the message from"))
    let again = try json(try client.run(["show", "--raw", oldID, "--json"]).output)
    #expect(again["fetched"] as? Bool == false)

    // While another process syncs.
    let watch = try client.start(["sync", "--watch", "--json"])
    try await watch.waitForOutput("\"type\":\"pass\"")
    let during = try client.run(["show", "--raw", olderID, "--json"])
    #expect(during.status == 0, "\(during.errors)")
    #expect(try json(during.output)["fetched"] as? Bool == true)
    let duringBytes = try client.run(["show", "--raw", olderID])
    #expect(duringBytes.outputBytes == older)
    let busy = try client.run(["sync"])
    #expect(busy.status == 1, "a second sync is refused while one runs")
    watch.process.interrupt()
    let watched = await watch.finish()
    #expect(watched.status == 0, "\(watched.output)\(watched.errors)")

    let status = try json(try client.run(["status", "--json"]).output)
    let counts = try #require(
      ((status["accounts"] as? [[String: Any]])?.first)?["bodies"] as? [String: Any])
    #expect((counts["downloaded"] as? Int ?? 0) >= 3)
    try expectVerified(client)
  }

  /// Reading through the engine: a multipart message stored on the server (outside the
  /// retention period, so fetched on demand) is shown as text, its attachment listed and saved
  /// byte for byte.
  @Test func aMultipartMessageIsReadAndItsAttachmentSaved() throws {
    let client = try CLIClient(server)
    defer { client.cleanUp() }
    let mailbox = "CLIReading-\(UUID().uuidString.prefix(8))"
    let subject = "multipart \(mailbox)"
    let attachment = Data((0..<5000).map { UInt8(($0 * 7) % 256) })
    let raw = Data(
      ("From: Sender <sender@example.test>\r\nTo: Alice <alice@example.test>\r\n"
        + "Subject: \(subject)\r\nDate: Mon, 01 Jan 2024 10:00:00 +0000\r\nMIME-Version: 1.0\r\n"
        + "Content-Type: multipart/mixed; boundary=\"b1\"\r\n\r\n"
        + "--b1\r\nContent-Type: text/plain; charset=utf-8\r\n"
        + "Content-Transfer-Encoding: quoted-printable\r\n\r\n"
        + "Caf=C3=A9 au lait.\r\nSecond line.\r\n"
        + "--b1\r\nContent-Type: application/pdf\r\n"
        + "Content-Disposition: attachment; filename=\"../report.pdf\"\r\n"
        + "Content-Transfer-Encoding: base64\r\n\r\n"
        + attachment.base64EncodedString(options: [
          .lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed,
        ])
        + "\r\n--b1--\r\n").utf8)
    try server.writeRaw([(raw, Date() - 400 * 86_400)], to: mailbox, of: server.alice)
    let added = try client.run(
      [
        "account", "add", "--email", "alice@example.test", "--host", server.host, "--port",
        String(server.plainPort), "--security", "none", "--username", server.alice.name,
        "--password-stdin",
      ], stdin: server.alice.password + "\n")
    try #require(added.status == 0, "\(added.errors)")
    let sync = try client.run(["sync"])
    try #require(sync.status == 0, "\(sync.output)\(sync.errors)")
    let id = try #require(try messageIDs(client, mailbox: mailbox)[subject])

    let shown = try client.run(["show", id])
    #expect(shown.status == 0, "\(shown.errors)")
    #expect(shown.output.contains("Subject: \(subject)\n"))
    #expect(shown.output.contains("\n\nCafé au lait.\nSecond line.\n"), "\(shown.output)")
    #expect(shown.output.contains("  1. report.pdf (application/pdf, "))
    #expect(shown.errors.contains("Fetching the message from"))

    let listed = try json(try client.run(["attachment", "list", id, "--json"]).output)
    let attachments = try #require(listed["attachments"] as? [[String: Any]])
    #expect(attachments.count == 1)
    #expect(attachments.first?["index"] as? Int == 1)
    #expect(attachments.first?["name"] as? String == "../report.pdf")
    #expect(attachments.first?["saveAs"] as? String == "report.pdf")
    #expect(attachments.first?["type"] as? String == "application/pdf")
    #expect(listed["fetched"] as? Bool == false, "stored by the first show")

    let directory = client.directory.appendingPathComponent("saved", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let saved = try client.run(["attachment", "save", id, "1", "--directory", directory.path])
    #expect(saved.status == 0, "\(saved.errors)")
    let file = directory.appendingPathComponent("report.pdf")
    #expect(try Data(contentsOf: file) == attachment, "the attachment, byte for byte")
    #expect(
      (try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int)
        == 0o600)
    let again = try client.run(["attachment", "save", id, "--all", "--directory", directory.path])
    #expect(again.status == 1, "an existing file is not replaced")
    #expect(try Data(contentsOf: file) == attachment)

    // Reading changed no flag on the server.
    try #require(try client.run(["sync"]).status == 0)
    let messages = try json(
      try client.run([
        "messages", "--account", "alice@example.test", "--mailbox", mailbox, "--json",
      ]).output)
    let message = try #require((messages["messages"] as? [[String: Any]])?.first)
    #expect((message["flags"] as? [String]).map { !$0.contains("seen") } == true, "\(message)")
  }

  /// Two processes on one data directory: a one-pass `sync` that stores many batches of
  /// headers, while `show` runs again and again (each run records the opened body in the
  /// database) and fetches bodies on demand. Their writes take turns (SQLite's busy timeout):
  /// the sync and every show succeed, and what is stored is consistent.
  @Test func showAndAOnePassSyncShareTheDatabase() async throws {
    let client = try CLIClient(server)
    defer { client.cleanUp() }
    let prefix = "CLIShare-\(UUID().uuidString.prefix(8))"
    let now = Date()
    let recent = server.eightBitMessage("recent \(prefix)")
    let olds = (1...3).map { server.eightBitMessage("old \($0) \(prefix)") }
    try server.writeRaw(
      [(recent, now - 86_400)] + olds.map { ($0, now - 400 * 86_400) }, to: prefix,
      of: server.alice)
    let added = try client.run(
      [
        "account", "add", "--email", "alice@example.test", "--host", server.host, "--port",
        String(server.plainPort), "--security", "none", "--username", server.alice.name,
        "--password-stdin",
      ], stdin: server.alice.password + "\n")
    try #require(added.status == 0, "\(added.errors)")
    let first = try client.run(["sync", "--bodies"])
    try #require(first.status == 0, "\(first.output)\(first.errors)")
    let ids = try messageIDs(client, mailbox: prefix)
    let recentID = try #require(ids["recent \(prefix)"])
    let oldIDs = try (1...3).map { try #require(ids["old \($0) \(prefix)"]) }

    // Many new mailboxes: the next pass stores at least one batch for each.
    for index in 0..<250 {
      try server.writeMessages(to: "\(prefix)-\(index)", of: server.alice, count: 1)
    }
    let sync = try client.start(["sync"])
    let tally = ShowTally()
    await withTaskGroup(of: Void.self) { group in
      for _ in 0..<4 {
        group.addTask {
          while sync.process.isRunning {
            guard let result = try? client.run(["show", "--raw", recentID]) else { continue }
            tally.runs.withLock { $0 += 1 }
            if result.status != 0 || result.outputBytes != recent {
              tally.failures.withLock {
                $0.append("show \(recentID): \(result.status) \(result.errors)")
              }
            }
          }
        }
      }
      // Bodies not stored yet: fetched and recorded while the sync writes.
      group.addTask {
        for (id, expected) in zip(oldIDs, olds) {
          guard let result = try? client.run(["show", "--raw", id]) else { continue }
          if result.status != 0 || result.outputBytes != expected {
            tally.failures.withLock { $0.append("show \(id): \(result.status) \(result.errors)") }
          }
        }
      }
    }
    let synced = await sync.finish()
    #expect(synced.status == 0, "\(synced.output)\(synced.errors)")
    #expect(!synced.output.contains("Could not reach"))
    #expect(tally.failures.withLock { $0 } == [])
    #expect(tally.runs.withLock { $0 } > 0, "show ran while the sync did")

    // The rows match the server, and every stored body's row and file agree.
    try expectVerified(client)
    for (id, expected) in zip([recentID] + oldIDs, [recent] + olds) {
      let document = try json(try client.run(["show", "--raw", id, "--json"]).output)
      #expect(document["fetched"] as? Bool == false, "\(id) is stored")
      let file = try #require(document["file"] as? String)
      #expect(try Data(contentsOf: URL(fileURLWithPath: file)) == expected)
    }
    let status = try json(try client.run(["status", "--json"]).output)
    let counts = try #require(
      ((status["accounts"] as? [[String: Any]])?.first)?["bodies"] as? [String: Any])
    #expect((counts["downloaded"] as? Int ?? 0) >= 4)
    let files = try client.storedBodyFiles()
    #expect(counts["downloaded"] as? Int == files, "\(counts)")
  }

  /// `show` streams a large stored message through a small buffer: its peak memory does not
  /// grow with the message (measured with /usr/bin/time, macOS only).
  @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/time")))
  func showOfALargeMessageKeepsMemorySmall() async throws {
    #if os(macOS)
      let client = try CLIClient(server)
      defer { client.cleanUp() }
      let mailbox = "CLILarge-\(UUID().uuidString.prefix(8))"
      let now = Date()
      let small = server.eightBitMessage("small \(mailbox)")
      var large = Data("Subject: large \(mailbox)\r\nMessage-ID: <large@example.test>\r\n\r\n".utf8)
      let line = Data((String(repeating: "0123456789", count: 7) + "\r\n").utf8)
      large.reserveCapacity(50_000_100)
      while large.count < 50_000_000 { large.append(line) }
      try server.writeRaw(
        [(small, now - 3_600), (large, now - 7_200)], to: mailbox, of: server.alice)
      let added = try client.run(
        [
          "account", "add", "--email", "alice@example.test", "--host", server.host, "--port",
          String(server.plainPort), "--security", "none", "--username", server.alice.name,
          "--password-stdin",
        ], stdin: server.alice.password + "\n")
      try #require(added.status == 0, "\(added.errors)")
      try #require(try client.run(["sync"]).status == 0)
      let ids = try messageIDs(client, mailbox: mailbox)
      let smallID = try #require(ids["small \(mailbox)"])
      let largeID = try #require(ids["large \(mailbox)"])
      // Stored (fetched on demand if the download left it), exactly.
      let fetched = try client.run(["show", "--raw", largeID])
      try #require(fetched.status == 0, "\(fetched.errors)")
      #expect(fetched.outputBytes == large)
      try #require(try client.run(["show", "--raw", smallID]).status == 0)

      let baseline = try client.peakMemory(["show", "--raw", smallID])
      let shown = try client.peakMemory(["show", "--raw", largeID])
      let written = try client.peakMemory([
        "show", "--raw", largeID, "--output",
        client.directory.appendingPathComponent("large.eml").path,
      ])
      print("MEMORY show: small \(baseline) bytes, large \(shown) bytes, --output \(written) bytes")
      #expect(shown < baseline + 16_000_000, "show of 50 MB: \(shown) bytes, baseline \(baseline)")
      #expect(written < baseline + 16_000_000, "--output: \(written) bytes, baseline \(baseline)")
      #expect(
        try Data(contentsOf: client.directory.appendingPathComponent("large.eml")) == large)
    #endif
  }

  /// The ids of the messages in `mailbox` of alice, by subject.
  private func messageIDs(_ client: CLIClient, mailbox: String) throws -> [String: String] {
    let listed = try json(
      try client.run([
        "messages", "--account", "alice@example.test", "--mailbox", mailbox, "--json",
      ]).output)
    var ids: [String: String] = [:]
    for message in listed["messages"] as? [[String: Any]] ?? [] {
      if let subject = message["subject"] as? String, let id = message["id"] as? String {
        ids[subject] = id
      }
    }
    return ids
  }

  private func expectVerified(
    _ client: CLIClient, sourceLocation: SourceLocation = #_sourceLocation
  )
    throws
  {
    let verify = try client.run(["verify", "--deep", "--json"])
    #expect(verify.status == 0, "\(verify.output)\(verify.errors)", sourceLocation: sourceLocation)
    let document = try json(verify.output)
    #expect(document["result"] as? String == "match", sourceLocation: sourceLocation)
    for account in document["accounts"] as? [[String: Any]] ?? [] {
      for mailbox in account["mailboxes"] as? [[String: Any]] ?? [] {
        #expect(
          mailbox["result"] as? String == "match", "\(mailbox)", sourceLocation: sourceLocation)
      }
    }
  }
}

// MARK: - Running the client

/// The client in a data directory and credential file of its own.
struct CLIClient {
  struct Result {
    var status: Int32
    var output: String
    var errors: String
    /// Standard output's bytes, exactly as written.
    var outputBytes = Data()
  }

  let executable: String
  let directory: URL

  init(_ server: CLITestServer) throws {
    executable = server.executable
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "mail-cli-integration-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }

  func cleanUp() {
    try? FileManager.default.removeItem(at: directory)
  }

  private var dataDirectory: String { directory.appendingPathComponent("data").path }

  private func makeProcess(_ arguments: [String]) -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments + ["--data-dir", dataDirectory]
    var environment = ProcessInfo.processInfo.environment
    environment["MAIL_APP_INSECURE_TEST_CREDENTIALS_FILE"] =
      directory.appendingPathComponent("credentials.json").path
    environment["NO_COLOR"] = "1"
    process.environment = environment
    return process
  }

  /// Runs the client to completion.
  func run(_ arguments: [String], stdin: String = "") throws -> Result {
    let process = makeProcess(arguments)
    let input = Pipe()
    let output = Pipe()
    let errors = Pipe()
    process.standardInput = input
    process.standardOutput = output
    process.standardError = errors
    let collectedErrors = Collected()
    errors.fileHandleForReading.readabilityHandler = { handle in
      collectedErrors.append(handle.availableData)
    }
    try process.run()
    input.fileHandleForWriting.write(Data(stdin.utf8))
    try input.fileHandleForWriting.close()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    errors.fileHandleForReading.readabilityHandler = nil
    collectedErrors.append(errors.fileHandleForReading.readDataToEndOfFile())
    return Result(
      status: process.terminationStatus, output: String(decoding: data, as: UTF8.self),
      errors: collectedErrors.text, outputBytes: data)
  }

  /// Starts the client and returns while it runs.
  func start(_ arguments: [String]) throws -> Running {
    let process = makeProcess(arguments)
    let output = Pipe()
    let errors = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = errors
    let running = Running(process: process)
    output.fileHandleForReading.readabilityHandler = { running.output.append($0.availableData) }
    errors.fileHandleForReading.readabilityHandler = { running.errors.append($0.availableData) }
    try process.run()
    return running
  }

  /// The number of body files the store keeps in the data directory: every regular file but
  /// its marker (`.mail-bodies-store`). Temporary files (`.tmp`, a write in progress or one
  /// abandoned) are counted too, so a test sees one that was left behind.
  func storedBodyFiles() throws -> Int {
    var count = 0
    let files = FileManager.default.enumerator(
      at: URL(fileURLWithPath: dataDirectory).appendingPathComponent("MailBodies.noindex"),
      includingPropertiesForKeys: [.isRegularFileKey])
    while let file = files?.nextObject() as? URL {
      if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
        file.lastPathComponent != ".mail-bodies-store"
      {
        count += 1
      }
    }
    return count
  }

  /// The peak memory (maximum resident set size, in bytes) of the client run with `arguments`,
  /// its standard output discarded, as `/usr/bin/time -l` reports it (macOS).
  func peakMemory(_ arguments: [String]) throws -> Int {
    let process = makeProcess(arguments)
    let executable = process.executableURL!.path
    process.executableURL = URL(fileURLWithPath: "/usr/bin/time")
    process.arguments = ["-l", executable] + (process.arguments ?? [])
    let errors = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = errors
    try process.run()
    let data = errors.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let text = String(decoding: data, as: UTF8.self)
    guard process.terminationStatus == 0,
      let line = text.split(separator: "\n").first(where: {
        $0.contains("maximum resident set size")
      }),
      let value = line.split(separator: " ").first.flatMap({ Int($0) })
    else { throw FixtureError("no peak memory for \(arguments): \(text)") }
    return value
  }

  /// Every byte of the data directory's files (the database and the stored bodies).
  func dataBytes() throws -> Data {
    var data = Data()
    let files = FileManager.default.enumerator(
      at: URL(fileURLWithPath: dataDirectory), includingPropertiesForKeys: [.isRegularFileKey])
    while let file = files?.nextObject() as? URL {
      guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
        continue
      }
      data += try Data(contentsOf: file)
    }
    return data
  }

  // Process is not Sendable; it is only started, signalled and read.
  final class Running: @unchecked Sendable {
    let process: Process
    let output = Collected()
    let errors = Collected()

    init(process: Process) {
      self.process = process
    }

    func waitForOutput(_ needle: String) async throws {
      for _ in 0..<600 {
        if output.text.contains(needle) { return }
        if !process.isRunning { break }
        try await Task.sleep(for: .milliseconds(100))
      }
      Issue.record("no \(needle) in \(output.text) \(errors.text)")
    }

    func finish() async -> Result {
      while process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
      // Let the readability handlers drain.
      try? await Task.sleep(for: .milliseconds(200))
      return Result(status: process.terminationStatus, output: output.text, errors: errors.text)
    }
  }
}

/// What concurrent `show` runs found.
final class ShowTally: Sendable {
  let runs = Mutex(0)
  let failures = Mutex<[String]>([])
}

/// Bytes collected from a pipe.
final class Collected: Sendable {
  private let data = Mutex(Data())

  func append(_ more: Data) {
    data.withLock { $0.append(more) }
  }

  var text: String { data.withLock { String(decoding: $0, as: UTF8.self) } }
}

func json(_ text: String) throws -> [String: Any] {
  let object = try JSONSerialization.jsonObject(with: Data(text.utf8))
  return try #require(object as? [String: Any])
}

func jsonLines(_ text: String) throws -> [[String: Any]] {
  try text.split(separator: "\n").map { try json(String($0)) }
}

/// The JSON error document on standard error. It follows the test credential store's warning,
/// which this build prints on every run.
func lastJSONLine(_ text: String) throws -> [String: Any] {
  try json(String(try #require(text.split(separator: "\n").last)))
}

// MARK: - The test server

/// The test server started by `scripts/integration.sh`, and the client it built.
struct CLITestServer: Sendable {
  struct User: Sendable {
    var name: String
    var password: String
    var maildir: String
  }

  var executable: String
  var directory: String
  var host: String
  var plainPort: Int
  var alice: User
  var bob: User

  static let current: CLITestServer? = {
    let environment = ProcessInfo.processInfo.environment
    guard let executable = environment["MAIL_APP_CLI"],
      FileManager.default.isExecutableFile(atPath: executable),
      let directory = environment["MAIL_TEST_SERVER_DIR"],
      let host = environment["MAIL_TEST_IMAP_HOST"],
      let plainPort = environment["MAIL_TEST_IMAP_PORT"].flatMap(Int.init),
      let user1 = environment["MAIL_TEST_USER1"],
      let password1 = environment["MAIL_TEST_PASSWORD1"],
      let maildir1 = environment["MAIL_TEST_MAILDIR1"],
      let user2 = environment["MAIL_TEST_USER2"],
      let password2 = environment["MAIL_TEST_PASSWORD2"],
      let maildir2 = environment["MAIL_TEST_MAILDIR2"]
    else { return nil }
    return CLITestServer(
      executable: executable, directory: directory, host: host, plainPort: plainPort,
      alice: User(name: user1, password: password1, maildir: maildir1),
      bob: User(name: user2, password: password2, maildir: maildir2))
  }()

  /// Delivers one message to `mailbox` of `user` through the server.
  func deliver(to mailbox: String, of user: User, subject: String) throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(
      "cli-\(UUID().uuidString).eml")
    let encoded = "=?UTF-8?B?\(Data(subject.utf8).base64EncodedString())?="
    let text =
      "From: Sender <sender@example.test>\r\nTo: \(user.name)@example.test\r\n"
      + "Subject: \(encoded)\r\nDate: Tue, 01 Dec 2026 12:00:00 +0000\r\n"
      + "Message-ID: <cli-\(UUID().uuidString)@example.test>\r\n"
      + "MIME-Version: 1.0\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nHello.\r\n"
    try Data(text.utf8).write(to: path)
    defer { try? FileManager.default.removeItem(at: path) }
    try doveadm(["save", "-u", user.name, "-m", mailbox, path.path])
  }

  /// Writes `count` small messages straight into a new Maildir++ folder of `user`, before the
  /// server first opens it.
  func writeMessages(to mailbox: String, of user: User, count: Int) throws {
    let folder = URL(fileURLWithPath: user.maildir).appendingPathComponent(".\(mailbox)")
    for sub in ["cur", "new", "tmp"] {
      try FileManager.default.createDirectory(
        at: folder.appendingPathComponent(sub), withIntermediateDirectories: true)
    }
    let base = 1_780_000_000
    for index in 1...count {
      let text =
        "From: Bulk <bulk@example.test>\r\nTo: \(user.name)@example.test\r\n"
        + "Subject: bulk \(index)\r\nDate: Thu, 28 May 2026 12:00:00 +0000\r\n"
        + "Message-ID: <bulk-\(index)-\(UUID().uuidString)@example.test>\r\n\r\nBody \(index).\r\n"
      let data = Data(text.utf8)
      let name =
        "\(base + index).M\(index)P\(ProcessInfo.processInfo.processIdentifier).cli,S=\(data.count):2,"
      try data.write(to: folder.appendingPathComponent("cur/\(name)"))
    }
  }

  /// A raw message with 8-bit (ISO-8859-1) text and CRLF line endings.
  func eightBitMessage(_ subject: String) -> Data {
    Data(
      ("From: Sender <sender@example.test>\r\nTo: alice@example.test\r\nSubject: \(subject)\r\n"
        + "Date: Tue, 01 Dec 2026 12:00:00 +0000\r\n"
        + "Message-ID: <cli-body-\(UUID().uuidString)@example.test>\r\nMIME-Version: 1.0\r\n"
        + "Content-Type: text/plain; charset=ISO-8859-1\r\nContent-Transfer-Encoding: 8bit\r\n"
        + "\r\nCaf").utf8) + Data([0xE9, 0x20, 0xE0, 0x20, 0xFF, 0x0D, 0x0A])
      + Data("Fin.\r\n".utf8)
  }

  /// Writes raw messages straight into a new Maildir++ folder of `user`, before the server
  /// first opens it, each received (its file's time) at the given date.
  func writeRaw(_ messages: [(Data, Date)], to mailbox: String, of user: User) throws {
    let folder = URL(fileURLWithPath: user.maildir).appendingPathComponent(".\(mailbox)")
    for sub in ["cur", "new", "tmp"] {
      try FileManager.default.createDirectory(
        at: folder.appendingPathComponent(sub), withIntermediateDirectories: true)
    }
    for (index, (data, received)) in messages.enumerated() {
      let name =
        "\(1_790_000_000 + index).M\(index)P\(ProcessInfo.processInfo.processIdentifier).cli,"
        + "S=\(data.count):2,"
      let file = folder.appendingPathComponent("cur/\(name)")
      try data.write(to: file)
      try FileManager.default.setAttributes([.modificationDate: received], ofItemAtPath: file.path)
    }
  }

  /// The number of messages in `mailbox` of `user`.
  func messageCount(_ mailbox: String, of user: User) throws -> Int {
    let output = try doveadm([
      "-f", "flow", "mailbox", "status", "-u", user.name, "messages", mailbox,
    ])
    guard
      let value = output.split(separator: "=").last.flatMap({
        Int($0.trimmingCharacters(in: .whitespacesAndNewlines))
      })
    else { throw FixtureError("no count in \(output)") }
    return value
  }

  /// The UIDs in `mailbox` of `user`, ascending.
  func uids(_ mailbox: String, of user: User) throws -> [UInt32] {
    let output = try doveadm([
      "-f", "flow", "fetch", "-u", user.name, "uid", "mailbox", mailbox, "all",
    ])
    let uids = output.split(separator: "\n").compactMap { line in
      line.split(separator: "=").last.flatMap { UInt32($0.trimmingCharacters(in: .whitespaces)) }
    }
    return uids.sorted()
  }

  @discardableResult
  func doveadm(_ arguments: [String]) throws -> String {
    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("scripts/mail-test-server.sh").path
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = [script, "doveadm", directory] + arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let text = String(decoding: data, as: UTF8.self)
    guard process.terminationStatus == 0 else {
      throw FixtureError("doveadm \(arguments.joined(separator: " ")) failed: \(text)")
    }
    return text
  }
}

struct FixtureError: Error, CustomStringConvertible {
  var description: String
  init(_ description: String) { self.description = description }
}
