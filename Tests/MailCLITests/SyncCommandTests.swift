import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailSync
import Testing

@testable import MailCLI

@Suite(.timeLimit(.minutes(1)))
struct SyncCommandTests {
  private func standardServer(_ inbox: Int, sent: Int = 2) -> FakeMailServer {
    let server = FakeMailServer()
    server.appendMessages(inbox, to: "INBOX")
    server.appendMessages(sent, to: "Sent")
    return server
  }

  @Test func onePassOverEveryAccountWithPlainLines() async throws {
    let harness = try Harness()
    try await harness.addAccount("alice@example.test", password: "a", server: standardServer(5))
    try await harness.addAccount("bob@example.test", password: "b", server: standardServer(3))

    let result = await harness.run(["sync"])
    #expect(result.status == 0, "\(result.errors)")
    #expect(result.output.contains("alice@example.test: INBOX: synced"))
    #expect(result.output.contains("bob@example.test: Sent: synced"))
    #expect(result.output.contains("alice@example.test: synced: 6 mailboxes, 7 messages, 7 unread"))
    #expect(result.output.contains("bob@example.test: synced: 6 mailboxes, 5 messages, 5 unread"))
    // The summary table.
    let summary = try #require(
      result.output.split(separator: "\n").first { $0.hasPrefix("ACCOUNT") })
    #expect(summary.contains("RESULT"))
    #expect(!result.output.contains("\u{1B}["))
  }

  @Test func jsonLinesWithASummary() async throws {
    let harness = try Harness()
    try await harness.addAccount("alice@example.test", password: "a", server: standardServer(4))
    let result = await harness.run(["sync", "--json"])
    #expect(result.status == 0)
    let lines = try jsonLines(result.output)
    let mailboxEvents = lines.filter { $0["type"] as? String == "mailbox" }
    #expect(mailboxEvents.count == 6)
    let inbox = try #require(mailboxEvents.first { $0["mailbox"] as? String == "INBOX" })
    #expect(inbox["result"] as? String == "synced")
    #expect(inbox["role"] as? String == "inbox")
    #expect(inbox["email"] as? String == "alice@example.test")
    #expect(inbox["account"] is String)
    let pass = try #require(lines.first { $0["type"] as? String == "pass" })
    #expect(pass["result"] as? String == "ok")
    #expect(pass["messages"] as? Int == 6)
    #expect(pass["mailboxes"] as? Int == 6)
    #expect(pass["unread"] as? Int == 6)
    let summary = try #require(lines.last)
    #expect(summary["type"] as? String == "summary")
    #expect(summary["result"] as? String == "ok")
    #expect(summary["exitCode"] as? Int == 0)
    #expect((summary["accounts"] as? [[String: Any]])?.count == 1)
  }

  @Test func exitStatusReflectsNeedsAttentionAndFailure() async throws {
    let harness = try Harness()
    try await harness.addAccount("alice@example.test", password: "a", server: standardServer(2))
    try await harness.addAccount("bob@example.test", password: "b", server: standardServer(2))
    // Bob's password changes on the server: needs attention; Alice still syncs.
    harness.addServer("bob@example.test", password: "changed", server: standardServer(2))
    let attention = await harness.run(["sync", "--json"])
    #expect(attention.status == ExitStatus.needsAttention)
    let summary = try #require(try jsonLines(attention.output).last)
    #expect(summary["result"] as? String == "needsAttention")
    let accounts = try #require(summary["accounts"] as? [[String: Any]])
    let bob = try #require(accounts.first { $0["email"] as? String == "bob@example.test" })
    #expect(bob["result"] as? String == "needsAttention")
    #expect((bob["error"] as? [String: Any])?["code"] as? String == "authenticationRejected")
    let alice = try #require(accounts.first { $0["email"] as? String == "alice@example.test" })
    #expect(alice["result"] as? String == "ok")
    #expect(alice["messages"] as? Int == 4)

    // The network fails for Alice: failure wins.
    harness.failConnections(
      to: "imap.example.test",
      with: MailProviderError(.transient, "connection refused", sessionEnded: true))
    let failed = await harness.run(["sync"])
    #expect(failed.status == ExitStatus.failure)
    #expect(failed.output.contains("failed: Could not reach imap.example.test:993"))
  }

  @Test func oneAccountOnly() async throws {
    let harness = try Harness()
    try await harness.addAccount("alice@example.test", password: "a", server: standardServer(5))
    try await harness.addAccount("bob@example.test", password: "b", server: standardServer(3))
    let result = await harness.run(["sync", "--account", "bob@example.test", "--json"])
    #expect(result.status == 0)
    let status = try json(await harness.run(["status", "--json"]).output)
    let accounts = try #require(status["accounts"] as? [[String: Any]])
    let byEmail = Dictionary(
      uniqueKeysWithValues: accounts.map {
        (($0["account"] as? [String: Any])?["email"] as? String ?? "", $0)
      })
    #expect(byEmail["bob@example.test"]?["messages"] as? Int == 5)
    #expect(byEmail["bob@example.test"]?["state"] as? String == "synced")
    #expect(byEmail["alice@example.test"]?["messages"] as? Int == 0)
    #expect(byEmail["alice@example.test"]?["state"] as? String == "neverSynced")
  }

  @Test func watchRunsUntilInterruptedThenStopsCleanly() async throws {
    let harness = try Harness()
    let server = try await harness.addAccount(
      "alice@example.test", password: "a", server: standardServer(3))
    let output = CapturedOutput()
    let run = Task { await harness.run(["sync", "--watch", "--json"], output: output) }
    await output.waitFor("\"type\":\"pass\"")
    // The next periodic pass picks up new mail.
    server.append(header("late arrival", minute: 999), to: "INBOX")
    await harness.clock.waitForSleepers(1)
    harness.clock.advance(by: .seconds(300))
    await output.waitFor("\"messages\":6")
    harness.interrupt()
    let result = await run.value
    #expect(result.status == 0)
    let lines = try jsonLines(result.output)
    #expect(lines.filter { $0["type"] as? String == "pass" }.count == 2)
    #expect(lines.last?["type"] as? String == "stopped")
  }

  @Test func anInterruptedSyncExits130AndTheNextOneResumes() async throws {
    let harness = try Harness()
    let server = try await harness.addAccount(
      "alice@example.test", password: "a", server: standardServer(1_200))
    server.hangNext(.fetchHeaders, afterElements: 1)
    let run = Task { await harness.run(["sync"]) }
    await server.waitForHangingCalls(1)
    harness.interrupt()
    let interrupted = await run.value
    #expect(interrupted.status == ExitStatus.interrupted)
    #expect(interrupted.output.contains("interrupted"))
    #expect(interrupted.errors.contains("resumes"))
    let partial = try json(await harness.run(["status", "--json"]).output)
    let state = try #require((partial["accounts"] as? [[String: Any]])?.first)
    #expect(state["state"] as? String == "incomplete")
    #expect((state["messages"] as? Int ?? 0) > 0)

    let resumed = await harness.run(["sync"])
    #expect(resumed.status == 0, "\(resumed.output)")
    let verify = await harness.run(["verify", "--deep"])
    #expect(verify.status == 0, "\(verify.output)")
    #expect(verify.output.contains("All 6 mailboxes match the server."))
  }

  @Test func liveProgressOnATerminal() async throws {
    let harness = try Harness()
    try await harness.addAccount("alice@example.test", password: "a", server: standardServer(3))
    let terminal = TerminalInfo(
      outputIsTerminal: true, inputIsTerminal: false, width: 60, colors: true,
      cursorControl: true)
    let result = await harness.run(["sync"], terminal: terminal)
    #expect(result.status == 0)
    #expect(result.output.contains("\u{1B}[2K"))
    #expect(result.output.contains("\u{1B}[32mok\u{1B}[0m"))
    // No per-mailbox event lines on a terminal: the live block replaces them.
    #expect(!result.output.contains("INBOX: synced"))
  }

  @Test func noAccountsIsNotAnError() async throws {
    let harness = try Harness()
    let result = await harness.run(["sync"])
    #expect(result.status == 0)
    #expect(result.errors.contains("No accounts"))
  }
}

/// The buffer between the engine's status updates and the reporter: counts coalesce, every
/// other change is kept in order.
@Suite struct StatusBufferTests {
  private let id = AccountID()

  private func status(
    _ activity: AccountSyncStatus.Activity, passes: Int = 0, downloading: Bool = false,
    downloaded: Int = 0, mailboxes: [MailboxSyncStatus] = []
  ) -> SyncStatus {
    var bodies = BodyDownloadStatus()
    bodies.isDownloading = downloading
    bodies.downloadedCount = downloaded
    return SyncStatus(accounts: [
      id: AccountSyncStatus(
        activity: activity, finishedPasses: passes, mailboxes: mailboxes, bodies: bodies)
    ])
  }

  @Test func countsCoalesceWhileMilestonesAreKeptInOrder() async {
    let buffer = StatusBuffer()
    buffer.push(status(.syncing(completed: 0, total: 3)))
    for completed in 1...1_000 {
      buffer.push(status(.syncing(completed: completed % 3, total: 3)))
    }
    #expect(buffer.count == 1, "progress does not pile up")
    buffer.push(status(.idle, passes: 1))
    for downloaded in 0...1_000 {
      buffer.push(status(.idle, passes: 1, downloading: true, downloaded: downloaded))
    }
    buffer.push(status(.idle, passes: 1, downloading: false, downloaded: 1_000))
    let inbox = MailboxSyncStatus(path: "INBOX", role: .inbox)
    var synced = inbox
    synced.lastSuccessfulSync = Date(timeIntervalSince1970: 1_800_000_000)
    buffer.push(status(.idle, passes: 1, downloaded: 1_000, mailboxes: [inbox]))
    buffer.push(status(.idle, passes: 1, downloaded: 1_000, mailboxes: [synced]))
    #expect(buffer.count == 6)

    var seen: [SyncStatus] = []
    buffer.end()
    while let next = await buffer.next() { seen.append(next) }
    let accounts = seen.compactMap { $0.accounts[id] }
    #expect(
      accounts.map(\.activity) == [
        .syncing(completed: 1_000 % 3, total: 3), .idle, .idle, .idle, .idle, .idle,
      ])
    #expect(accounts.map(\.bodies.isDownloading) == [false, false, true, false, false, false])
    #expect(accounts[2].bodies.downloadedCount == 1_000, "the newest counts win")
    #expect(
      accounts.map { $0.mailboxes.first?.lastSuccessfulSync != nil } == [
        false, false, false, false, false, true,
      ])
  }

  @Test func aWaitingReaderGetsTheNextUpdateAndCancellationEndsTheBuffer() async {
    let buffer = StatusBuffer()
    let reader = Task { await buffer.next() }
    buffer.push(status(.idle, passes: 1))
    #expect(await reader.value?.accounts[id]?.finishedPasses == 1)

    let cancelled = Task { await buffer.next() }
    cancelled.cancel()
    #expect(await cancelled.value == nil)
    buffer.push(status(.idle, passes: 2))
    #expect(await buffer.next() == nil, "ended")
  }
}
