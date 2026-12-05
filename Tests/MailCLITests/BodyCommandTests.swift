import Foundation
import GRDB
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import Testing

@testable import MailCLI

/// A raw message that is not valid UTF-8, with CRLF line endings, NUL and an escape sequence.
let eightBitBody =
  Data(
    ("From: Sender <sender@example.test>\r\nSubject: =?ISO-8859-1?Q?caf=E9?=\r\n"
      + "Content-Type: text/plain; charset=ISO-8859-1\r\nContent-Transfer-Encoding: 8bit\r\n\r\n"
      + "Caf").utf8) + Data([0xE9, 0x0D, 0x0A, 0xFF, 0xFE, 0x00, 0x1B])
  + Data("[2J\r\nend\r\n".utf8)

/// A server whose inbox holds a message received `days` days before `now` for each entry, with
/// the given body (UIDs from 1 in that order).
func bodyServer(now: Date, _ messages: [(days: Double, body: Data)]) -> FakeMailServer {
  let server = FakeMailServer()
  for (index, message) in messages.enumerated() {
    server.append(
      MessageHeader(
        uid: 1, messageIDHeader: "<body-\(index)@example.test>", subject: "Message \(index + 1)",
        from: [EmailAddress(name: "Sender", address: "sender@example.test")],
        receivedDate: now.addingTimeInterval(-message.days * 86_400),
        size: Int64(message.body.count)),
      body: message.body, to: "INBOX")
  }
  return server
}

/// The id of the message with `uid` in the inbox, from `messages --json`.
func messageReference(_ harness: Harness, uid: Int) async throws -> String {
  let document = try json(
    await harness.run(["messages", "--limit", "1000", "--json"]).output)
  let messages = try #require(document["messages"] as? [[String: Any]])
  let message = try #require(messages.first { $0["uid"] as? Int == uid })
  return try #require(message["id"] as? String)
}

/// The number of sessions opened on `server`.
func sessions(_ server: FakeMailServer) -> Int {
  server.calls.filter { $0 == .openSession }.count
}

/// A terminal on standard output.
let outputTerminal = TerminalInfo(
  outputIsTerminal: true, inputIsTerminal: false, width: 100, colors: false,
  cursorControl: true)

@Suite(.timeLimit(.minutes(1)))
struct SyncBodiesTests {
  @Test func onePassStillEndsWithTheHeadersAndCountsTheQueue() async throws {
    let harness = try Harness()
    let server = bodyServer(
      now: harness.clock.now, [(1, eightBitBody), (2, Data("Subject: b\r\n\r\nB\r\n".utf8))])
    try await harness.addAccount("alice@example.test", password: "a", server: server)
    // A body download that never ends does not hold one pass up.
    server.hangNext(.fetchBody)
    let result = await harness.run(["sync", "--json"])
    #expect(result.status == 0, "\(result.errors)")
    let lines = try jsonLines(result.output)
    #expect(!lines.contains { $0["type"] as? String == "bodies" })
    let summary = try #require(lines.last)
    #expect(summary["result"] as? String == "ok")
    let account = try #require((summary["accounts"] as? [[String: Any]])?.first)
    let bodies = try #require(account["bodies"] as? [String: Any])
    #expect(
      Set(bodies.keys) == [
        "queued", "queuedBytes", "downloaded", "downloadedBytes", "skippedLarge", "failed",
      ])
    #expect(bodies["queued"] as? Int == 2)
    #expect(bodies["queuedBytes"] as? Int == eightBitBody.count + 17)
    #expect(bodies["downloaded"] as? Int == 0)
    // Pass events carry no bodies.
    #expect(lines.first { $0["type"] as? String == "pass" }?["bodies"] == nil)

    server.hangNext(.fetchBody)
    let human = await harness.run(["sync"])
    #expect(human.status == 0, "\(human.errors)")
    #expect(human.output.contains("BODIES"))
    #expect(human.output.contains("2 queued ("))
    #expect(!human.output.contains("bodies:"))
  }

  @Test func withBodiesItWaitsForTheDownloadAndReportsIt() async throws {
    let harness = try Harness()
    let second = Data("Subject: b\r\n\r\nB\r\n".utf8)
    let server = bodyServer(
      now: harness.clock.now, [(1, eightBitBody), (2, second), (400, Data("old\r\n".utf8))])
    try await harness.addAccount("alice@example.test", password: "a", server: server)
    let result = await harness.run(["sync", "--bodies", "--json"])
    #expect(result.status == 0, "\(result.errors)")
    let lines = try jsonLines(result.output)
    let events = lines.filter { $0["type"] as? String == "bodies" }
    #expect(events.first?["downloading"] as? Bool == true)
    let last = try #require(events.last)
    #expect(
      Set(last.keys) == [
        "type", "account", "email", "downloading", "queued", "queuedBytes", "downloaded",
        "downloadedBytes", "skippedLarge", "failed", "completedRuns",
      ])
    #expect(last["downloading"] as? Bool == false)
    #expect(last["completedRuns"] as? Int == 1)
    #expect(last["downloaded"] as? Int == 2)
    #expect(last["queued"] as? Int == 0)
    #expect(last["email"] as? String == "alice@example.test")
    let summary = try #require(lines.last)
    #expect(summary["type"] as? String == "summary")
    #expect(summary["result"] as? String == "ok")
    #expect(summary["exitCode"] as? Int == 0)
    let account = try #require((summary["accounts"] as? [[String: Any]])?.first)
    #expect(account["result"] as? String == "ok")
    let bodies = try #require(account["bodies"] as? [String: Any])
    #expect(bodies["result"] as? String == "completed")
    #expect(bodies["downloaded"] as? Int == 2)
    #expect(bodies["downloadedBytes"] as? Int == eightBitBody.count + second.count)
    #expect(bodies["queued"] as? Int == 0)
    #expect(bodies["error"] == nil)
    // The message outside the retention period was not downloaded.
    #expect(!server.calls.contains(.fetchBody("INBOX", uid: 3)))

    // For people, piped: a line per event, and the summary.
    let human = await harness.run(["sync", "--bodies"])
    #expect(human.status == 0, "\(human.errors)")
    #expect(human.output.contains("alice@example.test: bodies: done, 2 stored ("))
    #expect(human.output.contains("2 stored ("))

    // Live on a terminal.
    let live = await harness.run(["sync", "--bodies"], terminal: outputTerminal)
    #expect(live.status == 0, "\(live.errors)")
    #expect(live.output.contains("2 stored ("))

    let status = try json(await harness.run(["status", "--json"]).output)
    let state = try #require((status["accounts"] as? [[String: Any]])?.first)
    let stored = try #require(state["bodies"] as? [String: Any])
    #expect(stored["downloaded"] as? Int == 2)
    #expect(stored["queued"] as? Int == 0)
  }

  @Test func largeAndRefusedBodiesAreReportedWithoutFailing() async throws {
    let harness = try Harness()
    let server = FakeMailServer()
    let now = harness.clock.now
    // The header declares more than the background download's limit (25 MB).
    server.append(
      MessageHeader(uid: 1, subject: "large", receivedDate: now - 86_400, size: 30_000_000),
      body: Data("Subject: large\r\n\r\nx\r\n".utf8), to: "INBOX")
    server.append(
      MessageHeader(uid: 1, subject: "refused", receivedDate: now - 2 * 86_400, size: 20),
      body: Data("Subject: refused\r\n\r\n".utf8), to: "INBOX")
    server.append(
      MessageHeader(uid: 1, subject: "fine", receivedDate: now - 3 * 86_400, size: 20),
      body: Data("Subject: fine\r\n\r\n".utf8), to: "INBOX")
    try await harness.addAccount("alice@example.test", password: "a", server: server)
    // Refused for good: the server will not send it.
    server.failNext(
      .fetchBody, with: MailProviderError(.messageTooLarge, "too large", sessionEnded: false))
    let result = await harness.run(["sync", "--bodies", "--json"])
    #expect(result.status == 0, "\(result.errors)")
    let summary = try #require(try jsonLines(result.output).last)
    let bodies = try #require(
      ((summary["accounts"] as? [[String: Any]])?.first)?["bodies"] as? [String: Any])
    #expect(bodies["result"] as? String == "completed")
    #expect(bodies["downloaded"] as? Int == 1)
    #expect(bodies["skippedLarge"] as? Int == 1)
    #expect(bodies["failed"] as? Int == 1)
    #expect(bodies["queued"] as? Int == 0)
  }

  @Test func bodiesLeftAfterFailuresMakeItExitWithOne() async throws {
    let harness = try Harness()
    let server = bodyServer(
      now: harness.clock.now, [(1, eightBitBody), (2, Data("Subject: b\r\n\r\nB\r\n".utf8))])
    try await harness.addAccount("alice@example.test", password: "a", server: server)
    for _ in 0..<2 {
      server.failNext(
        .fetchBody, with: MailProviderError(.transient, "connection reset", sessionEnded: true))
    }
    let result = await harness.run(["sync", "--bodies", "--json"])
    #expect(result.status == ExitStatus.failure, "\(result.output)")
    let summary = try #require(try jsonLines(result.output).last)
    #expect(summary["result"] as? String == "failed")
    #expect(summary["exitCode"] as? Int == 1)
    let account = try #require((summary["accounts"] as? [[String: Any]])?.first)
    #expect(account["result"] as? String == "ok", "the headers synced")
    let bodies = try #require(account["bodies"] as? [String: Any])
    #expect(bodies["result"] as? String == "incomplete")
    #expect(bodies["queued"] as? Int == 2)
    #expect((bodies["error"] as? [String: Any])?["code"] as? String == "network")

    // The next one downloads them.
    let again = await harness.run(["sync", "--bodies"])
    #expect(again.status == 0, "\(again.errors)")
  }

  @Test func aBodiesDirectoryThatCannotBeUsedFailsTheDownload() async throws {
    let harness = try Harness()
    let server = bodyServer(now: harness.clock.now, [(1, eightBitBody)])
    try await harness.addAccount("alice@example.test", password: "a", server: server)
    // Something else holds the store's directory name.
    try Data("not ours".utf8).write(
      to: harness.dataDirectory.appendingPathComponent("MailBodies.noindex"))
    let result = await harness.run(["sync", "--bodies", "--json"])
    #expect(result.status == ExitStatus.failure, "\(result.output)")
    let summary = try #require(try jsonLines(result.output).last)
    let bodies = try #require(
      ((summary["accounts"] as? [[String: Any]])?.first)?["bodies"] as? [String: Any])
    #expect(bodies["result"] as? String == "failed")
    #expect((bodies["error"] as? [String: Any])?["code"] as? String == "store")
    #expect(
      try Data(contentsOf: harness.dataDirectory.appendingPathComponent("MailBodies.noindex"))
        == Data("not ours".utf8))
  }

  @Test func bodiesNeedOnePassAndAHeaderFailureDoesNotWait() async throws {
    let harness = try Harness()
    try await harness.addAccount(
      "alice@example.test", password: "a",
      server: bodyServer(now: harness.clock.now, [(1, eightBitBody)]))
    harness.addServer("alice@example.test", password: "changed")
    let result = await harness.run(["sync", "--bodies", "--json"])
    #expect(result.status == ExitStatus.needsAttention)
    let summary = try #require(try jsonLines(result.output).last)
    let account = try #require((summary["accounts"] as? [[String: Any]])?.first)
    #expect(account["result"] as? String == "needsAttention")
    #expect((account["bodies"] as? [String: Any])?["result"] as? String == "notRun")

    let both = await harness.run(["sync", "--bodies", "--watch"])
    #expect(both.status == ExitStatus.usage)
  }

  @Test func aPasswordRejectedDuringTheDownloadNeedsAttention() async throws {
    let harness = try Harness()
    let server = bodyServer(
      now: harness.clock.now, [(1, eightBitBody), (2, Data("Subject: b\r\n\r\nB\r\n".utf8))])
    try await harness.addAccount("alice@example.test", password: "a", server: server)
    // The headers sync; the download's sign-in is then rejected (the password was changed).
    server.failNext(
      .fetchBody,
      with: MailProviderError(
        .authenticationRejected, "[AUTHENTICATIONFAILED] Authentication failed.",
        sessionEnded: true))
    let result = await harness.run(["sync", "--bodies", "--json"])
    #expect(result.status == ExitStatus.needsAttention, "\(result.output)")
    let summary = try #require(try jsonLines(result.output).last)
    #expect(summary["result"] as? String == "needsAttention")
    #expect(summary["exitCode"] as? Int == 2)
    let account = try #require((summary["accounts"] as? [[String: Any]])?.first)
    #expect(account["result"] as? String == "needsAttention")
    let bodies = try #require(account["bodies"] as? [String: Any])
    #expect(bodies["result"] as? String == "failed")
    #expect(
      (bodies["error"] as? [String: Any])?["code"] as? String == "authenticationRejected")
  }

  @Test func anErrorTheServerReportedIsNotWordedAsAConnectionProblem() async throws {
    let harness = try Harness()
    try await harness.addAccount("alice@example.test", password: "a")
    harness.failConnections(
      to: "imap.example.test",
      with: MailProviderError(
        .transient, "the server reported an error: NO [UNAVAILABLE] Maintenance",
        sessionEnded: true, reportedByServer: true))
    let result = await harness.run(["sync"])
    #expect(result.status == ExitStatus.failure)
    #expect(
      result.output.contains(
        "imap.example.test:993 was reached, but the server reported an error: NO [UNAVAILABLE] "
          + "Maintenance. This is usually temporary; try again later."), "\(result.output)")
    #expect(!result.output.contains("Check the host name"))
    #expect(!result.output.contains("Could not reach"))

    // A connection that fails is still worded as one.
    harness.failConnections(
      to: "imap.example.test",
      with: MailProviderError(.transient, "connection refused", sessionEnded: true))
    let refused = await harness.run(["sync"])
    #expect(refused.output.contains("Could not reach imap.example.test:993: connection refused"))
    #expect(refused.output.contains("Check the host name"))
  }

  @Test func watchReportsTheBackgroundDownload() async throws {
    let harness = try Harness()
    try await harness.addAccount(
      "alice@example.test", password: "a",
      server: bodyServer(now: harness.clock.now, [(1, eightBitBody)]))
    let output = CapturedOutput()
    let run = Task { await harness.run(["sync", "--watch", "--json"], output: output) }
    await output.waitFor("\"completedRuns\":1")
    harness.interrupt()
    let result = await run.value
    #expect(result.status == 0)
    let lines = try jsonLines(result.output)
    let done = try #require(lines.last { $0["type"] as? String == "bodies" })
    #expect(done["downloaded"] as? Int == 1)
    #expect(lines.last?["type"] as? String == "stopped")
  }
}

@Suite(.timeLimit(.minutes(1)))
struct ShowCommandTests {
  /// Alice with a recent message (8-bit body) and one outside the retention period, synced
  /// with their bodies.
  private func syncedHarness() async throws -> (Harness, FakeMailServer) {
    let harness = try Harness()
    let server = bodyServer(
      now: harness.clock.now, [(1, eightBitBody), (400, Data("Subject: old\r\n\r\nOld.\r\n".utf8))])
    try await harness.addAccount("alice@example.test", password: "a", server: server)
    let sync = await harness.run(["sync", "--bodies"])
    try #require(sync.status == 0, "\(sync.errors)")
    return (harness, server)
  }

  @Test func aStoredBodyIsWrittenExactlyWithoutASession() async throws {
    let (harness, server) = try await syncedHarness()
    let id = try await messageReference(harness, uid: 1)
    let before = sessions(server)
    let result = await harness.run(["show", "--raw", id])
    #expect(result.status == 0, "\(result.errors)")
    #expect(result.outputBytes == eightBitBody)
    #expect(result.errors.isEmpty)
    #expect(sessions(server) == before, "no session for a stored body")
    // The flag may follow the id.
    #expect(await harness.run(["show", id, "--raw"]).outputBytes == eightBitBody)

    let document = try json(await harness.run(["show", "--raw", id, "--json"]).output)
    #expect(
      Set(document.keys) == ["message", "account", "mailbox", "uid", "size", "file", "fetched"])
    #expect(document["message"] as? String == id)
    #expect(document["mailbox"] as? String == "INBOX")
    #expect(document["uid"] as? Int == 1)
    #expect(document["size"] as? Int == eightBitBody.count)
    #expect(document["fetched"] as? Bool == false)
    let file = try #require(document["file"] as? String)
    #expect(file.hasPrefix(harness.dataDirectory.appendingPathComponent("MailBodies.noindex").path))
    #expect(try Data(contentsOf: URL(fileURLWithPath: file)) == eightBitBody)
    #expect(sessions(server) == before)
  }

  @Test func aBodyThatIsNotStoredIsFetchedOnDemand() async throws {
    let (harness, server) = try await syncedHarness()
    let id = try await messageReference(harness, uid: 2)
    let result = await harness.run(["show", "--raw", id])
    #expect(result.status == 0, "\(result.errors)")
    #expect(result.outputBytes == server.body(uid: 2, in: "INBOX"))
    #expect(result.errors.contains("Fetching the message from imap.example.test:993 (22 bytes)..."))
    #expect(result.errors.contains("Fetched 22 bytes."))

    // Stored now: no session the second time.
    let before = sessions(server)
    let document = try json(await harness.run(["show", "--raw", id, "--json"]).output)
    #expect(document["fetched"] as? Bool == false)
    #expect(sessions(server) == before)
    let status = try json(await harness.run(["status", "--json"]).output)
    let bodies = (status["accounts"] as? [[String: Any]])?.first?["bodies"] as? [String: Any]
    #expect(bodies?["downloaded"] as? Int == 2)
  }

  @Test func jsonSaysWhenTheBodyWasFetchedAndNeverPrintsIt() async throws {
    let harness = try Harness()
    let server = bodyServer(now: harness.clock.now, [(400, eightBitBody)])
    try await harness.addAccount("alice@example.test", password: "a", server: server)
    #expect(await harness.run(["sync"]).status == 0)
    let id = try await messageReference(harness, uid: 1)
    let result = await harness.run(["show", "--raw", id, "--json"])
    #expect(result.status == 0, "\(result.errors)")
    let document = try json(result.output)
    #expect(document["fetched"] as? Bool == true)
    #expect(result.outputBytes.range(of: Data("Caf".utf8)) == nil)
    #expect(result.errors.isEmpty, "no progress in JSON mode")
  }

  @Test func aTerminalGetsNoRawBytesWithoutForce() async throws {
    let (harness, server) = try await syncedHarness()
    let id = try await messageReference(harness, uid: 2)
    let before = sessions(server)
    let refused = await harness.run(["show", "--raw", id], terminal: outputTerminal)
    #expect(refused.status == ExitStatus.usage)
    #expect(refused.outputBytes.isEmpty)
    #expect(refused.errors.contains("--force"))
    #expect(refused.errors.contains("| less"))
    #expect(sessions(server) == before, "refused before anything is fetched")
    let machine = await harness.run(["show", "--raw", id, "--json"], terminal: outputTerminal)
    #expect(machine.status == 0, "JSON holds no raw bytes")

    let forced = await harness.run(["show", "--raw", id, "--force"], terminal: outputTerminal)
    #expect(forced.status == 0, "\(forced.errors)")
    #expect(forced.outputBytes == server.body(uid: 2, in: "INBOX"))
  }

  @Test func outputWritesAnOwnerOnlyFileAndReplacesOnlyWithForce() async throws {
    let (harness, _) = try await syncedHarness()
    let id = try await messageReference(harness, uid: 1)
    let file = harness.directory.appendingPathComponent("message.eml")
    let written = await harness.run(
      ["show", "--raw", id, "--output", file.path], terminal: outputTerminal)
    #expect(written.status == 0, "\(written.errors)")
    #expect(
      written.output == "Wrote message \(id) (\(eightBitBody.count) bytes) to \(file.path).\n")
    #expect(try Data(contentsOf: file) == eightBitBody)
    #expect(permissions(try FileManager.default.attributesOfItem(atPath: file.path)) == 0o600)

    try Data("mine".utf8).write(to: file)
    let refused = await harness.run(["show", "--raw", id, "--output", file.path, "--json"])
    #expect(refused.status == ExitStatus.failure)
    #expect(
      (try json(refused.errors)["error"] as? [String: Any])?["code"] as? String == "alreadyExists")
    #expect(try Data(contentsOf: file) == Data("mine".utf8))

    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
    let replaced = await harness.run([
      "show", "--raw", id, "--output", file.path, "--force", "--json",
    ])
    #expect(replaced.status == 0, "\(replaced.errors)")
    #expect(try json(replaced.output)["output"] as? String == file.path)
    #expect(try Data(contentsOf: file) == eightBitBody)
    #expect(permissions(try FileManager.default.attributesOfItem(atPath: file.path)) == 0o600)
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: harness.directory.path)
      .filter { $0.hasSuffix(".tmp") }
    #expect(leftovers.isEmpty)

    // A link is not followed.
    let target = harness.directory.appendingPathComponent("target")
    let link = harness.directory.appendingPathComponent("link.eml")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    let linked = await harness.run(["show", "--raw", id, "--output", link.path])
    #expect(linked.status == ExitStatus.failure)
    #expect(!FileManager.default.fileExists(atPath: target.path))
  }

  @Test func withoutTheServerAMessageNotStoredIsNotAvailable() async throws {
    let (harness, _) = try await syncedHarness()
    let old = try await messageReference(harness, uid: 2)
    let stored = try await messageReference(harness, uid: 1)
    harness.failConnections(
      to: "imap.example.test",
      with: MailProviderError(.transient, "connection refused", sessionEnded: true))
    let result = await harness.run(["show", "--raw", old, "--json"])
    #expect(result.status == ExitStatus.failure)
    let error = try #require(try json(result.errors)["error"] as? [String: Any])
    #expect(error["code"] as? String == "network")
    #expect((error["message"] as? String)?.contains("is not on this device") == true)
    let human = await harness.run(["show", "--raw", old])
    #expect(human.errors.contains("cannot be reached now"))
    #expect(human.outputBytes.isEmpty)

    // A stored one still is.
    #expect(await harness.run(["show", "--raw", stored]).outputBytes == eightBitBody)
  }

  @Test func anAccountThatNeedsAttentionIsNotSignedInToAgain() async throws {
    let (harness, server) = try await syncedHarness()
    let old = try await messageReference(harness, uid: 2)
    // The password changed on the server.
    harness.addServer("alice@example.test", password: "changed", server: server)
    let rejected = await harness.run(["show", "--raw", old, "--json"])
    #expect(rejected.status == ExitStatus.needsAttention)
    #expect(
      (try json(rejected.errors)["error"] as? [String: Any])?["code"] as? String
        == "authenticationRejected")

    // No password stored: nothing is asked of the server.
    try await harness.credentials.deleteSecret(
      for: try accountID(
        try #require(
          (try json(await harness.run(["account", "list", "--json"]).output)["accounts"]
            as? [[String: Any]])?.first)))
    let before = server.calls.count
    let missing = await harness.run(["show", "--raw", old, "--json"])
    #expect(missing.status == ExitStatus.needsAttention)
    #expect(
      (try json(missing.errors)["error"] as? [String: Any])?["code"] as? String
        == "credentialsMissing")
    #expect(server.calls.count == before, "no connection without a password")
  }

  @Test func unknownAndMalformedReferences() async throws {
    let (harness, server) = try await syncedHarness()
    let unknown = await harness.run(["show", "--raw", "999999", "--json"])
    #expect(unknown.status == ExitStatus.failure)
    #expect((try json(unknown.errors)["error"] as? [String: Any])?["code"] as? String == "notFound")
    for bad in ["abc", "0", "-3", "1.5"] {
      #expect(await harness.run(["show", "--raw", bad]).status == ExitStatus.usage, "\(bad)")
    }

    // Gone from the server since the last sync.
    let old = try await messageReference(harness, uid: 2)
    server.remove([2...2], from: "INBOX")
    let gone = await harness.run(["show", "--raw", old, "--json"])
    #expect(gone.status == ExitStatus.failure)
    #expect((try json(gone.errors)["error"] as? [String: Any])?["code"] as? String == "notFound")
  }

  @Test func showWorksWhileAnotherProcessSyncs() async throws {
    let (harness, _) = try await syncedHarness()
    let id = try await messageReference(harness, uid: 1)
    let old = try await messageReference(harness, uid: 2)
    // Another process holds the writers' lock (a sync --watch).
    let other = try DataDirectoryLock(directory: harness.dataDirectory)
    let stored = await harness.run(["show", "--raw", id])
    #expect(stored.status == 0, "\(stored.errors)")
    #expect(stored.outputBytes == eightBitBody)
    let fetched = await harness.run(["show", "--raw", old, "--json"])
    #expect(fetched.status == 0, "\(fetched.errors)")
    withExtendedLifetime(other) {}
  }

  /// Only that `show` goes on when another process's write transaction has ended. Whether its
  /// own write met the lock and waited depends on when the other thread ends it, so this does
  /// not prove the wait: `BusyTimeoutTests` in the store's tests does (a write that meets the
  /// lock waits inside SQLite), and `aDatabaseBusyForLongerThanTheTimeoutIsReported` shows
  /// that `show` meets it.
  @Test func showGoesOnOnceTheOtherProcessEndsItsWrite() async throws {
    let (harness, _) = try await syncedHarness()
    let id = try await messageReference(harness, uid: 1)
    let finish = DispatchSemaphore(value: 0)
    // Once show has opened the database, another process starts a write transaction, and ends
    // it from a thread of its own, before or while show records that the message was opened.
    harness.onCredentialStore {
      holdWrite(on: harness.databaseFile, until: finish)
      Thread { finish.signal() }.start()
    }
    let result = await harness.run(["show", "--raw", id])
    #expect(result.status == 0, "\(result.errors)")
    #expect(result.outputBytes == eightBitBody)
  }

  @Test func aDatabaseBusyForLongerThanTheTimeoutIsReported() async throws {
    let (harness, _) = try await syncedHarness()
    let id = try await messageReference(harness, uid: 1)
    harness.setBusyTimeout(0.02)
    let finish = DispatchSemaphore(value: 0)
    defer { finish.signal() }
    harness.onCredentialStore { holdWrite(on: harness.databaseFile, until: finish) }
    let output = harness.directory.appendingPathComponent("out.eml")
    let result = await harness.run(["show", "--raw", id, "--output", output.path, "--json"])
    #expect(result.status == ExitStatus.failure)
    let error = try #require(try json(result.errors)["error"] as? [String: Any])
    #expect(error["code"] as? String == "busy")
    #expect(
      (error["message"] as? String)?.hasPrefix(
        "The message could not be read: another mail-app process kept the local database busy")
        == true, "\(error)")
    #expect(!FileManager.default.fileExists(atPath: output.path))
  }

  @Test func aDashIsStandardOutput() async throws {
    let (harness, _) = try await syncedHarness()
    let id = try await messageReference(harness, uid: 1)
    let piped = await harness.run(["show", "--raw", id, "--output", "-"])
    #expect(piped.status == 0, "\(piped.errors)")
    #expect(piped.outputBytes == eightBitBody)
    #expect(!FileManager.default.fileExists(atPath: harness.directory.path + "/-"))
    // Still not to a terminal.
    let terminal = await harness.run(
      ["show", "--raw", id, "--output", "-"], terminal: outputTerminal)
    #expect(terminal.status == ExitStatus.usage)
    #expect(terminal.outputBytes.isEmpty)
    // With --json, standard output holds the document.
    let both = await harness.run(["show", "--raw", id, "--output", "-", "--json"])
    #expect(both.status == ExitStatus.usage)
  }
}

/// Starts a write transaction on `file` from another connection (as another process would)
/// and returns once it has begun; it ends when `finish` is signalled.
func holdWrite(on file: URL, until finish: DispatchSemaphore) {
  let began = DispatchSemaphore(value: 0)
  Thread {
    guard let writer = try? DatabaseQueue(path: file.path) else {
      began.signal()
      return
    }
    var signalled = false
    try? writer.inDatabase { db in
      try db.execute(sql: "BEGIN IMMEDIATE")
      signalled = true
      began.signal()
      finish.wait()
      try db.execute(sql: "ROLLBACK")
    }
    if !signalled { began.signal() }
  }.start()
  began.wait()
}

/// `--output` writes through a temporary file or not at all: a copy that fails half way leaves
/// nothing behind, and a file it was to replace as it was.
@Suite struct OutputFileTests {
  /// A source that delivers `chunks` chunks of "x" and then fails.
  private func failingSource(after chunks: Int) -> (UnsafeMutableRawBufferPointer) throws -> Int {
    var delivered = 0
    return { buffer in
      guard delivered < chunks else {
        throw CLIError(.store, "The stored message could not be read: Input/output error.")
      }
      delivered += 1
      for index in 0..<100 { buffer[index] = UInt8(ascii: "x") }
      return 100
    }
  }

  private func entries(_ directory: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
  }

  @Test func aCopyThatFailsHalfWayLeavesNoFile() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "output-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let target = directory.appendingPathComponent("message.eml")

    #expect(throws: CLIError.self) {
      try OutputFile.write(to: target, replacing: false, from: failingSource(after: 3))
    }
    #expect(try entries(directory) == [])

    // Replacing: the old file stays exactly as it was, and no temporary file is left.
    try Data("original\r\n".utf8).write(to: target)
    #expect(throws: CLIError.self) {
      try OutputFile.write(to: target, replacing: true, from: failingSource(after: 3))
    }
    #expect(try entries(directory) == ["message.eml"])
    #expect(try Data(contentsOf: target) == Data("original\r\n".utf8))

    // A copy that succeeds replaces it.
    var sent = false
    try OutputFile.write(to: target, replacing: true) { buffer in
      guard !sent else { return 0 }
      sent = true
      buffer[0] = UInt8(ascii: "y")
      return 1
    }
    #expect(try Data(contentsOf: target) == Data("y".utf8))
    #expect(try entries(directory) == ["message.eml"])
  }
}

@Suite(.timeLimit(.minutes(1)))
struct RetentionCommandTests {
  @Test func retentionIsSetShownAndUsed() async throws {
    let harness = try Harness()
    let server = bodyServer(
      now: harness.clock.now, [(1, eightBitBody), (40, Data("Subject: b\r\n\r\nB\r\n".utf8))])
    try await harness.addAccount("alice@example.test", password: "a", server: server)
    let listed = try json(await harness.run(["account", "list", "--json"]).output)
    let account = try #require((listed["accounts"] as? [[String: Any]])?.first)
    #expect(account["bodyRetentionDays"] as? Int == 90)
    // Headers only: the download that follows the pass never gets a body.
    server.hangNext(.fetchBody)
    #expect(await harness.run(["sync"]).status == 0)

    let set = await harness.run(["account", "set-retention", "alice@example.test", "30", "--json"])
    #expect(set.status == 0, "\(set.errors)")
    #expect((try json(set.output)["account"] as? [String: Any])?["bodyRetentionDays"] as? Int == 30)
    let list = await harness.run(["account", "list"])
    #expect(list.output.contains("BODIES KEPT"))
    #expect(list.output.contains("30 days"))
    var status = try json(await harness.run(["status", "--json"]).output)
    var bodies = (status["accounts"] as? [[String: Any]])?.first?["bodies"] as? [String: Any]
    #expect(bodies?["queued"] as? Int == 1, "only the last 30 days")

    let all = await harness.run(["account", "set-retention", "alice@example.test", "all"])
    #expect(all.status == 0, "\(all.errors)")
    #expect(
      all.output
        == "alice@example.test keeps message bodies of every message; the next sync applies it.\n")
    let everything = try json(await harness.run(["account", "list", "--json"]).output)
    let kept = try #require((everything["accounts"] as? [[String: Any]])?.first)
    #expect(kept["bodyRetentionDays"] is NSNull)
    #expect(await harness.run(["account", "list"]).output.contains("  all"))
    status = try json(await harness.run(["status", "--json"]).output)
    bodies = (status["accounts"] as? [[String: Any]])?.first?["bodies"] as? [String: Any]
    #expect(bodies?["queued"] as? Int == 2)

    let one = await harness.run(["account", "set-retention", "alice@example.test", "1"])
    #expect(one.output.contains("of the last 1 day;"))
    for bad in ["0", "-1", "forever", "2.5"] {
      #expect(
        await harness.run(["account", "set-retention", "alice@example.test", bad]).status
          == ExitStatus.usage, "\(bad)")
    }
    #expect(
      await harness.run(["account", "set-retention", "nobody@example.test", "7"]).status
        == ExitStatus.failure)
    // It changes the database: another writer is refused.
    let other = try DataDirectoryLock(directory: harness.dataDirectory)
    let busy = await harness.run(["account", "set-retention", "alice@example.test", "7", "--json"])
    #expect((try json(busy.errors)["error"] as? [String: Any])?["code"] as? String == "busy")
    withExtendedLifetime(other) {}
  }
}
