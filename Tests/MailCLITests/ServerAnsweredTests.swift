import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import Testing

@testable import MailCLI

/// Failures where the server was reached are never worded as a network problem: what the
/// server reported, headers it sent that cannot be taken, a mailbox list without an inbox.
@Suite(.timeLimit(.minutes(1)))
struct ServerAnsweredTests {
  /// What a connection failure is worded as; none of it may appear when the server answered.
  private static let connectionWords = [
    "Could not reach", "cannot be reached", "network connection", "Check the host name",
  ]

  private func expectNotWordedAsTheNetwork(
    _ text: String, sourceLocation: SourceLocation = #_sourceLocation
  ) {
    for words in Self.connectionWords {
      #expect(!text.contains(words), "\(text)", sourceLocation: sourceLocation)
    }
  }

  /// The error codes of the mailbox, pass and summary events of `mailbox` in `sync --json`.
  private func errorCodes(_ output: String, mailbox: String?) throws -> [String?] {
    let lines = try jsonLines(output)
    var codes: [String?] = []
    if let mailbox {
      let event = lines.first {
        $0["type"] as? String == "mailbox" && $0["mailbox"] as? String == mailbox
      }
      codes.append((event?["error"] as? [String: Any])?["code"] as? String)
    }
    let pass = lines.first { $0["type"] as? String == "pass" }
    codes.append((pass?["error"] as? [String: Any])?["code"] as? String)
    let summary = try #require(lines.last)
    let account = (summary["accounts"] as? [[String: Any]])?.first
    codes.append((account?["error"] as? [String: Any])?["code"] as? String)
    return codes
  }

  // MARK: Finding 1: transient states of the engine that are not the connection's

  @Test func headersTooLargeOrUnreadableAreSlowProgressNotANetworkProblem() async throws {
    let harness = try Harness()
    let server = FakeMailServer()
    // Each sync stores 20 of them (the recovery budget) and fails the mailbox: two syncs below.
    let uids = server.appendMessages(45, to: "INBOX")
    for uid in uids { server.makeHeaderTooLarge(uid: uid, in: "INBOX") }
    try await harness.addAccount("alice@example.test", password: "a", server: server)

    let result = await harness.run(["sync"])
    #expect(result.status == ExitStatus.failure, "\(result.output)")
    #expect(
      result.output.contains(
        "alice@example.test: INBOX: failed: Some message headers in INBOX on "
          + "imap.example.test:993 are too large or unreadable (20 met in one fetch of "
          + "headers, each ending the connection); what arrived is stored, and the next sync "
          + "goes on with the rest."), "\(result.output)")
    expectNotWordedAsTheNetwork(result.output)

    let json = await harness.run(["sync", "--json"])
    #expect(json.status == ExitStatus.failure)
    // The code stays that of every failure that may pass; only the text changed.
    #expect(try errorCodes(json.output, mailbox: "INBOX") == ["network", "network", "network"])
    expectNotWordedAsTheNetwork(json.output)
  }

  @Test func aServerListingNoMailboxesIsNotANetworkProblem() async throws {
    let harness = try Harness()
    let server = FakeMailServer()
    server.appendMessages(2, to: "INBOX")
    try await harness.addAccount("alice@example.test", password: "a", server: server)
    server.overrideListing([])

    let result = await harness.run(["sync"])
    #expect(result.status == ExitStatus.failure, "\(result.output)")
    #expect(
      result.output.contains(
        "alice@example.test: failed: imap.example.test:993 listed no mailboxes; nothing was "
          + "changed locally, and the next sync asks again (a server can do this for a while, "
          + "during maintenance for example)."), "\(result.output)")
    expectNotWordedAsTheNetwork(result.output)

    let json = await harness.run(["sync", "--json"])
    #expect(json.status == ExitStatus.failure)
    #expect(try errorCodes(json.output, mailbox: nil) == ["network", "network"])
    expectNotWordedAsTheNetwork(json.output)

    // A list of other mailboxes, without the inbox.
    server.overrideListing([
      ProviderMailbox(
        descriptor: MailboxDescriptor(path: "Sent", delimiter: "/"), parentPath: nil,
        isSelectable: true)
    ])
    let partial = await harness.run(["sync"])
    #expect(
      partial.output.contains(
        "imap.example.test:993 listed 1 mailbox but no inbox; nothing was changed locally"),
      "\(partial.output)")
  }

  // MARK: Finding 2: show

  @Test func showSaysTheServerReportedAnErrorWhenItAnswered() async throws {
    let harness = try Harness()
    let server = bodyServer(
      now: harness.clock.now, [(1, eightBitBody), (400, Data("Subject: old\r\n\r\nOld.\r\n".utf8))])
    try await harness.addAccount("alice@example.test", password: "a", server: server)
    let sync = await harness.run(["sync", "--bodies"])
    try #require(sync.status == 0, "\(sync.errors)")
    let old = try await messageReference(harness, uid: 2)

    for detail in [
      "the server reported an error and ended the session (BYE): FETCH failed: Internal error",
      "the server reported an error: UID FETCH failed: NO [UNAVAILABLE] Try later",
    ] {
      let error = MailProviderError(
        .transient, detail, sessionEnded: true, reportedByServer: true)
      server.failNext(.fetchBody, with: error)
      let human = await harness.run(["show", old])
      #expect(human.status == ExitStatus.failure)
      #expect(
        human.errors.contains(
          "The message is not on this device, and fetching it failed: imap.example.test:993 "
            + "was reached, but \(detail). This may be temporary; try again later."),
        "\(human.errors)")
      #expect(!human.errors.contains("cannot be reached"))
      #expect(!human.errors.contains("Could not reach"))
      #expect(human.outputBytes.isEmpty)

      server.failNext(.fetchBody, with: error)
      let jsonRun = await harness.run(["show", old, "--json"])
      let info = try #require(try json(jsonRun.errors)["error"] as? [String: Any])
      #expect(info["code"] as? String == "network")
    }

    // A connection that fails is still worded as one.
    harness.failConnections(
      to: "imap.example.test",
      with: MailProviderError(.transient, "connection refused", sessionEnded: true))
    let refused = await harness.run(["show", old])
    #expect(refused.errors.contains("cannot be reached now (connection refused)"))
  }

  // MARK: Findings 3 and 4: sync, and the provider's flag decides

  @Test func aByeOrANoDuringSyncReadsAsTheServersError() async throws {
    let harness = try Harness()
    try await harness.addAccount("alice@example.test", password: "a")
    for detail in [
      "the server reported an error and ended the session (BYE): FETCH failed: Internal error",
      "the server reported an error: EXAMINE failed: NO [UNAVAILABLE] Maintenance",
    ] {
      harness.failConnections(
        to: "imap.example.test",
        with: MailProviderError(.transient, detail, sessionEnded: true, reportedByServer: true))
      let result = await harness.run(["sync"])
      #expect(result.status == ExitStatus.failure)
      #expect(
        result.output.contains(
          "imap.example.test:993 was reached, but \(detail). This is usually temporary; try "
            + "again later."), "\(result.output)")
      #expect(!result.output.contains("reported an error: and"))
      #expect(!result.output.contains("Could not reach"))
      #expect(!result.output.contains("Check the host name"))

      let json = await harness.run(["sync", "--json"])
      #expect(try errorCodes(json.output, mailbox: nil) == ["network", "network"])
    }
  }

  /// The client goes by the provider's typed flag, not by how the detail is worded: no copy of
  /// the provider's wording can drift from it.
  @Test func theProvidersFlagDecidesNotTheDetailsWording() {
    let looksLikeTheServer = MailProviderError(
      .transient, "the server reported an error: but the flag is not set", sessionEnded: true)
    #expect(
      CLIError.provider(looksLikeTheServer, server: "h:1").message.raw.hasPrefix(
        "Could not reach h:1"))
    let flagged = MailProviderError(
      .transient, "any text", sessionEnded: true, reportedByServer: true)
    #expect(
      CLIError.provider(flagged, server: "h:1").message.raw
        == "h:1 was reached, but any text. This is usually temporary; try again later.")
  }

  // MARK: Finding 5: the progress line of a download that left bodies queued

  @Test func aDownloadThatLeftBodiesQueuedIsNotReportedAsDone() async throws {
    let harness = try Harness()
    let server = bodyServer(
      now: harness.clock.now, [(1, eightBitBody), (2, Data("Subject: b\r\n\r\nB\r\n".utf8))])
    try await harness.addAccount("alice@example.test", password: "a", server: server)
    for _ in 0..<2 {
      server.failNext(
        .fetchBody, with: MailProviderError(.transient, "connection reset", sessionEnded: true))
    }
    let result = await harness.run(["sync", "--bodies"])
    #expect(result.status == ExitStatus.failure, "\(result.output)")
    #expect(!result.output.contains("bodies: done"), "\(result.output)")
    #expect(
      result.output.contains("alice@example.test: bodies: stopped, 2 to download ("),
      "\(result.output)")
    #expect(result.output.contains("stopped, 2 queued ("), "the summary says the same")

    // A run that leaves nothing queued is done.
    let again = await harness.run(["sync", "--bodies"])
    #expect(again.status == 0, "\(again.errors)")
    #expect(again.output.contains("alice@example.test: bodies: done, 2 stored ("))
  }
}
