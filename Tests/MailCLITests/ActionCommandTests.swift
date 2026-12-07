import Foundation
import MailEngine
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import MailSync
import Testing

@testable import MailCLI

/// `mark`, `move`, `delete` and what `status` shows of the user's actions (0020).
@Suite(.timeLimit(.minutes(1)))
struct ActionCommandTests {
  /// A server with the standard mailboxes and messages "Message 1" ... in the inbox.
  private func server(
    messages: Int = 2, mailboxes: [ProviderMailbox] = FakeMailServer.standardMailboxes,
    subject: (Int) -> String = { "Message \($0)" }
  ) -> FakeMailServer {
    let server = FakeMailServer(mailboxes: mailboxes)
    for index in 1...messages {
      server.append(header(subject(index), minute: index), to: "INBOX")
    }
    return server
  }

  /// A harness with `servers` added by address and synced once.
  private func synced(_ servers: [String: FakeMailServer]) async throws -> Harness {
    let harness = try Harness()
    for (email, server) in servers.sorted(by: { $0.key < $1.key }) {
      try await harness.addAccount(email, password: "pw", server: server)
    }
    let sync = await harness.run(["sync"])
    try #require(sync.status == 0, "\(sync.output)\(sync.errors)")
    return harness
  }

  /// The ids of the messages of `email` in `mailbox`, by subject.
  private func ids(_ harness: Harness, _ email: String, mailbox: String = "INBOX") async throws
    -> [String: String]
  {
    let listed = await harness.run([
      "messages", "--account", email, "--mailbox", mailbox, "--json",
    ])
    var ids: [String: String] = [:]
    for message in try json(listed.output)["messages"] as? [[String: Any]] ?? [] {
      if let subject = message["subject"] as? String, let id = message["id"] as? String {
        ids[subject] = id
      }
    }
    return ids
  }

  /// `status --json`'s operations object of each account, by address.
  private func operations(_ harness: Harness, _ extra: [String] = []) async throws
    -> [String: [String: Any]]
  {
    let result = await harness.run(["status", "--json"] + extra)
    try #require(result.status == 0, "\(result.errors)")
    var found: [String: [String: Any]] = [:]
    for account in try json(result.output)["accounts"] as? [[String: Any]] ?? [] {
      let email = try #require((account["account"] as? [String: Any])?["email"] as? String)
      found[email] = try #require(account["operations"] as? [String: Any])
    }
    return found
  }

  /// Whether `server` was asked to change anything.
  private func wrote(_ server: FakeMailServer) -> Bool {
    server.calls.contains { call in
      switch call {
      case .changeFlags, .moveMessages, .copyMessages, .removeMessages: true
      default: false
      }
    }
  }

  /// The JSON delivery object of each account of an action's document, by address.
  private func deliveries(_ output: String) throws -> [String: [String: Any]] {
    var found: [String: [String: Any]] = [:]
    for account in try json(output)["accounts"] as? [[String: Any]] ?? [] {
      found[try #require(account["email"] as? String)] = account
    }
    return found
  }

  // MARK: Sent at once

  @Test func markSendsAtOnceWhenNoOtherProcessSyncs() async throws {
    let alice = server()
    let harness = try await synced(["alice@example.test": alice])
    let id = try #require(try await ids(harness, "alice@example.test")["Message 1"])

    let read = await harness.run(["mark", "--read", id])
    #expect(read.status == 0, "\(read.errors)")
    #expect(read.output == "Marked 1 message read.\nalice@example.test: sent to the server.\n")
    #expect(alice.header(uid: 1, in: "INBOX")?.flags.contains(.seen) == true)

    let flagged = await harness.run(["mark", "--flagged", id, "--json"])
    #expect(flagged.status == 0, "\(flagged.errors)")
    let document = try json(flagged.output)
    #expect(document["action"] as? String == "flag")
    #expect(document["messages"] as? [String] == [id])
    #expect(document["operations"] as? Int == 1)
    #expect(document["interrupted"] as? Bool == false)
    let delivery = try #require(try deliveries(flagged.output)["alice@example.test"])
    #expect(delivery["result"] as? String == "sent")
    #expect(delivery["undone"] as? [Any] != nil && (delivery["undone"] as? [Any])?.isEmpty == true)
    #expect(delivery["error"] == nil)
    #expect(alice.header(uid: 1, in: "INBOX")?.flags == [.seen, .flagged])

    for (flag, expected) in [("--unread", MessageFlags.flagged), ("--unflagged", [])] {
      let result = await harness.run(["mark", flag, id])
      #expect(result.status == 0, "\(result.errors)")
      #expect(alice.header(uid: 1, in: "INBOX")?.flags == expected)
    }
    #expect(try await operations(harness)["alice@example.test"]?["pending"] as? Int == 0)
  }

  @Test func moveAndDeleteSendAtOnce() async throws {
    let alice = server(messages: 3)
    let harness = try await synced(["alice@example.test": alice])
    let found = try await ids(harness, "alice@example.test")

    let moved = await harness.run(["move", "--to", "Archive", try #require(found["Message 1"])])
    #expect(moved.status == 0, "\(moved.errors)")
    #expect(
      moved.output == "Moved 1 message to Archive.\nalice@example.test: sent to the server.\n")
    #expect(alice.uids(in: "Archive").count == 1)

    let byRole = await harness.run([
      "move", "--role", "junk", try #require(found["Message 2"]), "--json",
    ])
    #expect(byRole.status == 0, "\(byRole.errors)")
    #expect(try json(byRole.output)["action"] as? String == "move")
    #expect(alice.uids(in: "Junk").count == 1)

    let deleted = await harness.run(["delete", try #require(found["Message 3"])])
    #expect(deleted.status == 0, "\(deleted.errors)")
    #expect(
      deleted.output
        == "Moved 1 message to the Trash.\n"
        + "alice@example.test (1 moved to the Trash): sent to the server.\n")
    #expect(alice.uids(in: "Trash").count == 1)
    #expect(alice.uids(in: "INBOX").isEmpty)
    // The moved messages keep their ids, in their new mailboxes.
    #expect(try await ids(harness, "alice@example.test", mailbox: "Trash")["Message 3"] != nil)

    let again = await harness.run(["move", "--to", "Archive", try #require(found["Message 1"])])
    #expect(again.status == 0)
    #expect(again.output.hasPrefix("Nothing to change.\n"), "\(again.output)")
  }

  // MARK: Another process holds the lock

  /// Runs `arguments` while the test holds the data directory's lock, as a syncing process
  /// would: the command waits for the lock on the clock, then leaves the action queued.
  private func runWhileLocked(_ harness: Harness, _ arguments: [String]) async throws
    -> Harness.Result
  {
    let lock = try DataDirectoryLock(directory: harness.dataDirectory)
    defer { lock.release() }
    let running = Task { await harness.run(arguments) }
    await harness.clock.waitForSleepers(1)
    harness.clock.advance(by: .seconds(3))
    return await running.value
  }

  @Test(arguments: [
    (["mark", "--read"], "Marked 1 message read."),
    (["mark", "--flagged"], "Flagged 1 message."),
    (["move", "--to", "Archive"], "Moved 1 message to Archive."),
    (["delete"], "Moved 1 message to the Trash."),
    // A message outside the Trash still moves there with --for-good.
    (["delete", "--for-good"], "Moved 1 message to the Trash."),
  ])
  func eachActionIsOnlyRecordedWhileAnotherProcessSyncs(
    command: [String], summary: String
  ) async throws {
    let alice = server()
    let harness = try await synced(["alice@example.test": alice])
    let found = try await ids(harness, "alice@example.test")
    let id = try #require(found["Message 1"])

    let result = try await runWhileLocked(harness, command + [id])
    #expect(result.status == 0, "\(result.errors)")
    #expect(result.output.hasPrefix(summary + "\n"), "\(result.output)")
    #expect(result.output.contains("\nalice@example.test"), "\(result.output)")
    // The holder may be a process that never sends (`account add`): nothing is promised.
    #expect(
      result.output.contains(
        ": recorded, not sent yet: another mail-app process holds this data directory now. A "
          + "sync that is running (for example with --watch) sends it; if none is, the next "
          + "`mail-app sync`, action on this account or `mail-app status --send` does."),
      "\(result.output)")
    #expect(!wrote(alice), "nothing is sent while another process holds the lock")
    #expect(try await operations(harness)["alice@example.test"]?["pending"] as? Int == 1)
    let human = await harness.run(["status"])
    #expect(human.output.contains("PENDING"), "\(human.output)")

    let json = try await runWhileLocked(
      harness, command + [try #require(found["Message 2"]), "--json"])
    #expect(json.status == 0, "\(json.errors)")
    let delivery = try #require(try deliveries(json.output)["alice@example.test"])
    #expect(delivery["result"] as? String == "leftForSyncingProcess")
    #expect(!wrote(alice))
    #expect(try await operations(harness)["alice@example.test"]?["pending"] as? Int == 2)
    let send = try await runWhileLocked(harness, ["status", "--send"])
    #expect(send.status == 0, "\(send.errors)")
    #expect(
      send.output.contains(
        "alice@example.test: the queue was not sent: another mail-app process holds this data "
          + "directory now. A sync of this account that is running sends it; if none is, the next "
          + "`mail-app sync` does, or `mail-app status --send` once that process has ended."),
      "\(send.output)")
    #expect(!wrote(alice))

    // Once the lock is free, `status --send` sends the queue.
    let sent = try await operations(harness, ["--send"])["alice@example.test"]
    #expect((sent?["send"] as? [String: Any])?["result"] as? String == "sent", "\(sent ?? [:])")
    #expect(sent?["pending"] as? Int == 0)
    #expect(wrote(alice))
  }

  /// While `sync --watch --account` syncs one account, it holds the data directory's lock, so
  /// an action on another account is left to it: it sends that account's queue, without
  /// syncing the account, at its next look at the queue.
  @Test func aWatchOfOneAccountSendsTheActionsOfAnotherLeftToIt() async throws {
    let alice = server()
    let bob = server()
    let harness = try await synced(["alice@example.test": alice, "bob@example.test": bob])
    let id = try #require(try await ids(harness, "bob@example.test")["Message 1"])
    let output = CapturedOutput()
    let watch = Task {
      await harness.run(
        ["sync", "--watch", "--account", "alice@example.test", "--json"], output: output)
    }
    await output.waitFor("\"type\":\"pass\"")
    // Alice's task and Bob's wait for their next look at their queue.
    await harness.clock.waitForSleepers(2)
    try #require(harness.clock.sleeperDeadlines.count == 2, "No task sends Bob's queue")
    let mark = Task { await harness.run(["mark", "--flagged", id, "--json"]) }
    await harness.clock.waitForSleepers(3)
    harness.clock.advance(by: .seconds(3))
    let marked = await mark.value
    #expect(marked.status == 0, "\(marked.errors)")
    let delivery = try #require(try deliveries(marked.output)["bob@example.test"])
    #expect(delivery["result"] as? String == "leftForSyncingProcess")
    #expect(!wrote(bob))
    let callsBefore = bob.calls.count

    // The next look, 5 seconds after the pass, finds Bob's action and sends it.
    harness.clock.advance(by: .seconds(2))
    await harness.clock.waitForSleepers(2)
    #expect(bob.header(uid: 1, in: "INBOX")?.flags.contains(.flagged) == true)
    harness.interrupt()
    let result = await watch.value
    #expect(result.status == 0, "\(result.errors)")
    #expect(try await operations(harness)["bob@example.test"]?["pending"] as? Int == 0)
    // Bob's queue was only sent: the watch did not sync his mailboxes.
    #expect(!bob.calls.dropFirst(callsBefore).contains(.listMailboxes), "\(bob.calls)")
  }

  /// A one-pass `sync` holds the data directory's lock until it ends, so an action recorded
  /// during its pass, after its own send, is left to it: it sends it before it ends.
  @Test func aOnePassSyncSendsAnActionLeftToItDuringThePass() async throws {
    let alice = server()
    let harness = try await synced(["alice@example.test": alice])
    let id = try #require(try await ids(harness, "alice@example.test")["Message 1"])
    // The sync's session stays open after its pass until released: the sync holds the lock.
    alice.holdCloses()
    let sync = Task { await harness.run(["sync"]) }
    await alice.waitForHeldCloses(1)
    let mark = Task { await harness.run(["mark", "--read", id, "--json"]) }
    await harness.clock.waitForSleepers(1)
    harness.clock.advance(by: .seconds(3))
    let marked = await mark.value
    #expect(marked.status == 0, "\(marked.errors)")
    let delivery = try #require(try deliveries(marked.output)["alice@example.test"])
    #expect(delivery["result"] as? String == "leftForSyncingProcess")
    #expect(!wrote(alice))

    alice.releaseCloses()
    let result = await sync.value
    #expect(result.status == 0, "\(result.errors)")
    #expect(alice.header(uid: 1, in: "INBOX")?.flags.contains(.seen) == true)
    #expect(try await operations(harness)["alice@example.test"]?["pending"] as? Int == 0)
  }

  /// How many sessions `server` opened after its first `since` calls.
  private func sessionsOpened(_ server: FakeMailServer, since: Int) -> Int {
    server.calls.dropFirst(since).filter { $0 == .openSession }.count
  }

  /// A watch that sends another account's queue, whose server refuses the session for a reason
  /// that does not pass by itself, tries it once: not again at each look at the queue.
  @Test func aWatchTriesAnotherAccountsQueueOnceWhenItsServerRefuses() async throws {
    let alice = server()
    let bob = server()
    let harness = try await synced(["alice@example.test": alice, "bob@example.test": bob])
    let id = try #require(try await ids(harness, "bob@example.test")["Message 1"])
    let output = CapturedOutput()
    let watch = Task {
      await harness.run(
        ["sync", "--watch", "--account", "alice@example.test", "--json"], output: output)
    }
    await output.waitFor("\"type\":\"pass\"")
    await harness.clock.waitForSleepers(2)
    try #require(harness.clock.sleeperDeadlines.count == 2, "No task sends Bob's queue")
    let mark = Task { await harness.run(["mark", "--flagged", id]) }
    await harness.clock.waitForSleepers(3)
    harness.clock.advance(by: .seconds(3))
    #expect(await mark.value.status == 0)
    for _ in 1...20 {
      bob.failNext(
        .openSession, with: MailProviderError(.permanent, "the server refuses", sessionEnded: true))
    }
    let callsBefore = bob.calls.count

    // The next look tries Bob's queue; the six after it do not.
    harness.clock.advance(by: .seconds(2))
    await harness.clock.waitForSleepers(2)
    for _ in 1...6 {
      harness.clock.advance(by: .seconds(5))
      await harness.clock.waitForSleepers(2)
    }
    #expect(sessionsOpened(bob, since: callsBefore) == 1, "\(bob.calls)")
    harness.interrupt()
    #expect(await watch.value.status == 0)
    #expect(!wrote(bob))
    #expect(try await operations(harness)["bob@example.test"]?["pending"] as? Int == 1)
  }

  /// A one-pass `sync` whose send before the pass cannot reach the server does not try again
  /// in its last look: nothing was recorded since that attempt.
  @Test func aOnePassSyncTriesAQueueOnceWhenTheServerCannotBeReached() async throws {
    let alice = server()
    let harness = try await synced(["alice@example.test": alice])
    let id = try #require(try await ids(harness, "alice@example.test")["Message 1"])
    #expect(try await runWhileLocked(harness, ["mark", "--read", id]).status == 0)
    for _ in 1...3 {
      alice.failNext(
        .openSession,
        with: MailProviderError(.transient, "could not connect", sessionEnded: true))
    }
    let callsBefore = alice.calls.count

    let result = await harness.run(["sync"])
    #expect(result.status == 1, "\(result.errors)")
    #expect(sessionsOpened(alice, since: callsBefore) == 1, "\(alice.calls)")
    #expect(try await operations(harness)["alice@example.test"]?["pending"] as? Int == 1)
  }

  /// SIGINT during a one-pass `sync`'s last look stops the send, leaves the action queued, and
  /// ends the sync as interrupted (130).
  @Test func anInterruptDuringTheLastLookEndsTheSyncAsInterrupted() async throws {
    let alice = server()
    let harness = try await synced(["alice@example.test": alice])
    let id = try #require(try await ids(harness, "alice@example.test")["Message 1"])
    alice.holdCloses()
    let sync = Task { await harness.run(["sync", "--json"]) }
    await alice.waitForHeldCloses(1)
    let mark = Task { await harness.run(["mark", "--read", id]) }
    await harness.clock.waitForSleepers(1)
    harness.clock.advance(by: .seconds(3))
    #expect(await mark.value.status == 0)

    // The last look's send hangs on the server.
    alice.hangNext(.changeFlags)
    alice.releaseCloses()
    await alice.waitForHangingCalls(1)
    harness.interrupt()
    let result = await sync.value
    #expect(result.status == 130, "\(result.errors)")
    let summary = try #require(try jsonLines(result.output).last)
    #expect(summary["result"] as? String == "interrupted")
    #expect(summary["exitCode"] as? Int == 130)
    #expect(alice.header(uid: 1, in: "INBOX")?.flags.contains(.seen) != true)
    #expect(try await operations(harness)["alice@example.test"]?["pending"] as? Int == 1)
  }

  // MARK: Failures

  @Test func anUnknownMessageIDRecordsNothing() async throws {
    let alice = server()
    let harness = try await synced(["alice@example.test": alice])
    let id = try #require(try await ids(harness, "alice@example.test")["Message 1"])

    for command in [["mark", "--read"], ["move", "--to", "Archive"], ["delete"]] {
      let result = await harness.run(command + [id, "999999", "--json"])
      #expect(result.status == 1, "\(command)")
      #expect(try errorCode(result) == "notFound")
      let human = await harness.run(command + ["999999"])
      #expect(human.errors.contains("No message has the id 999999."), "\(human.errors)")
    }
    let notAnID = await harness.run(["mark", "--read", "abc"])
    #expect(notAnID.status == 64)
    #expect(!wrote(alice))
    #expect(try await operations(harness)["alice@example.test"]?["pending"] as? Int == 0)
    #expect(alice.header(uid: 1, in: "INBOX")?.flags.contains(.seen) == false)
  }

  @Test func aMoveToAMailboxAnAccountLacksRecordsNothing() async throws {
    let alice = server()
    let bob = server(mailboxes: [FakeMailServer.mailbox("INBOX", role: .inbox)])
    let harness = try await synced(["alice@example.test": alice, "bob@example.test": bob])
    let a = try #require(try await ids(harness, "alice@example.test")["Message 1"])
    let b = try #require(try await ids(harness, "bob@example.test")["Message 1"])

    let result = await harness.run(["move", "--to", "Archive", a, b])
    #expect(result.status == 1)
    #expect(result.errors.contains("bob@example.test has no mailbox \"Archive\""))
    let byRole = await harness.run(["move", "--role", "archive", a, b, "--json"])
    #expect(try errorCode(byRole) == "notFound")
    #expect(!wrote(alice) && !wrote(bob))
  }

  @Test func aQueuedActionIsRecordedAndSaysWhyItWaits() async throws {
    let alice = server()
    let harness = try await synced(["alice@example.test": alice])
    let id = try #require(try await ids(harness, "alice@example.test")["Message 1"])
    harness.failConnections(
      to: "imap.example.test",
      with: MailProviderError(.transient, "connection refused", sessionEnded: true))

    let human = await harness.run(["mark", "--read", id])
    #expect(human.status == 0, "a queued action is not a failure: \(human.errors)")
    #expect(
      human.output.contains(
        "alice@example.test: recorded, not sent yet; the next `mail-app sync` (or action on this "
          + "account) sends it. Could not reach imap.example.test:993"), "\(human.output)")

    let document = await harness.run(["mark", "--flagged", id, "--json"])
    #expect(document.status == 0)
    let delivery = try #require(try deliveries(document.output)["alice@example.test"])
    #expect(delivery["result"] as? String == "queued")
    let error = try #require(delivery["error"] as? [String: Any])
    #expect(error["code"] as? String == "network")
    #expect((error["message"] as? String)?.contains("connection refused") == true)

    // Another process knows the queue, not why it waits.
    let pending = try await operations(harness)["alice@example.test"]
    #expect(pending?["pending"] as? Int == 2)
    #expect(pending?["send"] == nil)
    #expect((pending?["undone"] as? [Any])?.isEmpty == true)
    // `status --send` tries, and says why it failed.
    let failed = try await operations(harness, ["--send"])["alice@example.test"]
    let send = try #require(failed?["send"] as? [String: Any])
    #expect(send["result"] as? String == "queued")
    #expect((send["error"] as? [String: Any])?["code"] as? String == "network")
    let humanStatus = await harness.run(["status", "--send"])
    #expect(humanStatus.status == 0)
    #expect(
      humanStatus.output.contains(
        "alice@example.test: the queue could not be sent and waits for the next `mail-app sync` "
          + "(or action on this account). Could not reach"), "\(humanStatus.output)")
    #expect(!humanStatus.output.contains("recorded"), "\(humanStatus.output)")
    #expect(!wrote(alice))
    #expect(alice.header(uid: 1, in: "INBOX")?.flags.contains(.seen) == false)
    // The local state shows the action at once.
    let listed = try json(await harness.run(["messages", "--json"]).output)
    let message = (listed["messages"] as? [[String: Any]])?.first { $0["id"] as? String == id }
    #expect(message?["flags"] as? [String] == ["seen", "flagged"])

    harness.failConnections(to: "imap.example.test", with: nil)
    let humanSent = await harness.run(["status", "--send"])
    #expect(humanSent.status == 0)
    #expect(
      humanSent.output.contains("alice@example.test: the queue was sent to the server."),
      "\(humanSent.output)")
    #expect(alice.header(uid: 1, in: "INBOX")?.flags == [.seen, .flagged])
    // With an empty queue there is nothing to say.
    let empty = await harness.run(["status", "--send"])
    #expect(!empty.output.contains("alice@example.test:"), "\(empty.output)")
    let sent = try await operations(harness, ["--send"])["alice@example.test"]
    #expect((sent?["send"] as? [String: Any])?["result"] as? String == "nothingToSend")
    #expect(sent?["pending"] as? Int == 0)
    #expect(alice.header(uid: 1, in: "INBOX")?.flags == [.seen, .flagged])
  }

  @Test func anActionTheServerRefusesIsUndoneReportedAndDismissed() async throws {
    let alice = server()
    let harness = try await synced(["alice@example.test": alice])
    let id = try #require(try await ids(harness, "alice@example.test")["Message 1"])
    alice.failNext(
      .changeFlags,
      with: MailProviderError(
        .permanent, "NO [CANNOT] not allowed", sessionEnded: false, reportedByServer: true))

    let refused = await harness.run(["mark", "--flagged", id])
    #expect(refused.status == 1, "an undone action fails the command")
    #expect(
      refused.output.contains(
        "alice@example.test: the server could not apply 1 action, undone on this device:"),
      "\(refused.output)")
    #expect(refused.output.contains("flag"))
    #expect(refused.output.contains("refused by the server"))
    #expect(refused.output.contains("Message 1"))
    #expect(refused.errors.contains("mail-app status --dismiss"))
    #expect(alice.header(uid: 1, in: "INBOX")?.flags.contains(.flagged) == false)

    let operations = try await operations(harness)["alice@example.test"]
    #expect(operations?["pending"] as? Int == 0)
    let undone = try #require((operations?["undone"] as? [[String: Any]])?.first)
    #expect(undone["message"] as? String == id)
    #expect(undone["action"] as? String == "flag")
    #expect(undone["reason"] as? String == "refused")
    #expect(undone["mailbox"] as? String == "INBOX")
    #expect(undone["subject"] as? String == "Message 1")
    #expect(
      (undone["from"] as? [[String: Any]])?.first?["address"] as? String == "sender@example.test")
    #expect(undone["id"] is Int)
    #expect(undone["date"] is String)

    let human = await harness.run(["status"])
    #expect(
      human.output.contains("alice@example.test: 1 action undone, not applied by the server:"),
      "\(human.output)")
    #expect(human.output.contains("refused by the server"))
    #expect(human.errors.contains("status --dismiss"))

    let dismissed = await harness.run(["status", "--dismiss", "--json"])
    #expect(try json(dismissed.output)["dismissed"] as? Int == 1)
    let after = try await self.operations(harness)["alice@example.test"]
    #expect((after?["undone"] as? [Any])?.isEmpty == true)
    #expect(!(await harness.run(["status"])).output.contains("undone"))
  }

  // MARK: Several accounts

  @Test func idsOfTwoAccountsInOneCall() async throws {
    let alice = server()
    let bob = server()
    let harness = try await synced(["alice@example.test": alice, "bob@example.test": bob])
    let a = try await ids(harness, "alice@example.test")
    let b = try await ids(harness, "bob@example.test")

    let flagged = await harness.run([
      "mark", "--flagged", try #require(a["Message 1"]), try #require(b["Message 1"]), "--json",
    ])
    #expect(flagged.status == 0, "\(flagged.errors)")
    let both = try deliveries(flagged.output)
    #expect(both.keys.sorted() == ["alice@example.test", "bob@example.test"])
    #expect(both.values.allSatisfy { $0["result"] as? String == "sent" })
    #expect(alice.header(uid: 1, in: "INBOX")?.flags == [.flagged])
    #expect(bob.header(uid: 1, in: "INBOX")?.flags == [.flagged])

    let moved = await harness.run([
      "move", "--role", "archive", try #require(a["Message 2"]), try #require(b["Message 2"]),
    ])
    #expect(moved.status == 0, "\(moved.errors)")
    #expect(moved.output.contains("alice@example.test: sent to the server."))
    #expect(moved.output.contains("bob@example.test: sent to the server."))
    #expect(alice.uids(in: "Archive").count == 1)
    #expect(bob.uids(in: "Archive").count == 1)
  }

  // MARK: Delete and the Trash

  /// The server's mailboxes without a Trash.
  private let withoutTrash = [
    FakeMailServer.mailbox("INBOX", role: .inbox), FakeMailServer.mailbox("Deleted"),
  ]

  @Test func deleteRefusesWithoutATrashUntilToldWhatToDo() async throws {
    let alice = server(messages: 2, mailboxes: withoutTrash)
    let harness = try await synced(["alice@example.test": alice])
    let found = try await ids(harness, "alice@example.test")
    let first = try #require(found["Message 1"])

    let refused = await harness.run(["delete", first])
    #expect(refused.status == 1)
    #expect(
      refused.errors.contains(
        "Deleting would remove for good message \(first) of alice@example.test, which has no "
          + "Trash"), "\(refused.errors)")
    #expect(refused.errors.contains("--trash PATH") && refused.errors.contains("--for-good"))
    #expect(try errorCode(await harness.run(["delete", first, "--json"])) == "noTrash")
    #expect(!wrote(alice))
    #expect(try await operations(harness)["alice@example.test"]?["pending"] as? Int == 0)

    let unknown = await harness.run(["delete", first, "--trash", "Bin"])
    #expect(unknown.status == 1)
    #expect(unknown.errors.contains("has no mailbox \"Bin\""))

    // Told which mailbox: it is the Trash from now on.
    let chosen = await harness.run(["delete", first, "--trash", "Deleted"])
    #expect(chosen.status == 0, "\(chosen.errors)")
    #expect(chosen.errors.contains("alice@example.test: Deleted is now its Trash."))
    #expect(alice.uids(in: "Deleted").count == 1)
    let later = await harness.run(["delete", try #require(found["Message 2"])])
    #expect(later.status == 0, "\(later.errors)")
    #expect(alice.uids(in: "Deleted").count == 2)
    #expect(alice.uids(in: "INBOX").isEmpty)
  }

  @Test func aRefusedDeleteDoesNotKeepTheTrashChosen() async throws {
    let alice = server(messages: 2, mailboxes: withoutTrash)
    let harness = try await synced(["alice@example.test": alice])
    let found = try await ids(harness, "alice@example.test")
    let first = try #require(found["Message 1"])
    try #require(await harness.run(["move", "--to", "Deleted", first]).status == 0)

    // The message is already in the mailbox to become the Trash: deleting would remove it.
    let refused = await harness.run(["delete", first, "--trash", "Deleted"])
    #expect(refused.status == 1)
    #expect(
      try errorCode(await harness.run(["delete", first, "--trash", "Deleted", "--json"]))
        == "confirmationNeeded")
    #expect(refused.errors.contains("already in the Trash of alice@example.test"))
    #expect(!refused.errors.contains("is now its Trash"), "\(refused.errors)")
    #expect(alice.uids(in: "Deleted").count == 1)
    // Nothing was kept: the account still has no Trash.
    let second = await harness.run(["delete", try #require(found["Message 2"]), "--json"])
    #expect(try errorCode(second) == "noTrash")
    #expect(alice.uids(in: "INBOX").count == 1)
  }

  @Test func theInboxCannotBeChosenAsTheTrash() async throws {
    let alice = server(messages: 1, mailboxes: withoutTrash)
    let harness = try await synced(["alice@example.test": alice])
    let first = try #require(try await ids(harness, "alice@example.test")["Message 1"])

    for confirm in [[], ["--for-good"]] {
      let refused = await harness.run(["delete", first, "--trash", "INBOX"] + confirm)
      #expect(refused.status == 64)
      #expect(
        refused.errors.contains(
          "INBOX is the inbox of alice@example.test, which cannot be its Trash. Nothing was "
            + "changed."), "\(refused.errors)")
      let json = await harness.run(["delete", first, "--trash", "INBOX", "--json"] + confirm)
      #expect(json.status == 64)
      #expect(try errorCode(json) == "usage")
    }
    #expect(!wrote(alice))
    #expect(try await operations(harness)["alice@example.test"]?["pending"] as? Int == 0)
    // No Trash was chosen.
    #expect(try errorCode(await harness.run(["delete", first, "--json"])) == "noTrash")
    #expect(alice.uids(in: "INBOX").count == 1)
  }

  @Test func forGoodRemovesOnlyWhatTheTrashCannotTake() async throws {
    // The probe: one message in the inbox, one already in the Trash.
    let alice = server(messages: 2)
    let harness = try await synced(["alice@example.test": alice])
    let found = try await ids(harness, "alice@example.test")
    let keep = try #require(found["Message 1"])
    let old = try #require(found["Message 2"])
    try #require(await harness.run(["delete", old]).status == 0)
    #expect(alice.uids(in: "Trash").count == 1)

    let refused = await harness.run(["delete", keep, old])
    #expect(refused.status == 1)
    #expect(
      refused.errors.contains(
        "Deleting would remove for good message \(old), already in the Trash of "
          + "alice@example.test."), "\(refused.errors)")
    #expect(
      refused.errors.contains("with it, message \(keep) still moves to the Trash."),
      "\(refused.errors)")
    #expect(alice.uids(in: "INBOX").count == 1 && alice.uids(in: "Trash").count == 1)

    let deleted = await harness.run(["delete", "--for-good", keep, old])
    #expect(deleted.status == 0, "\(deleted.errors)")
    #expect(
      deleted.output
        == "Deleted 2 messages: 1 moved to the Trash, 1 removed for good.\n"
        + "alice@example.test (1 moved to the Trash, 1 removed for good): sent to the server.\n")
    #expect(alice.uids(in: "INBOX").isEmpty)
    #expect(alice.uids(in: "Trash").count == 1, "the inbox message is in the Trash")
    let trash = try await ids(harness, "alice@example.test", mailbox: "Trash")
    #expect(trash["Message 1"] == keep)
    #expect(trash["Message 2"] == nil)
  }

  @Test func forGoodOnAMessageOutsideTheTrashMovesIt() async throws {
    let alice = server()
    let harness = try await synced(["alice@example.test": alice])
    let id = try #require(try await ids(harness, "alice@example.test")["Message 1"])
    let result = await harness.run(["delete", "--for-good", id, "--json"])
    #expect(result.status == 0, "\(result.errors)")
    let document = try json(result.output)
    #expect(document["action"] as? String == "delete")
    let delivery = try #require(try deliveries(result.output)["alice@example.test"])
    #expect(delivery["movedToTrash"] as? Int == 1)
    #expect(delivery["removedForGood"] as? Int == 0)
    #expect(alice.uids(in: "Trash").count == 1)
    #expect(try await ids(harness, "alice@example.test", mailbox: "Trash")["Message 1"] == id)
  }

  @Test func forGoodAcrossAnAccountWithoutATrash() async throws {
    let alice = server()
    let bob = server(mailboxes: withoutTrash)
    let harness = try await synced(["alice@example.test": alice, "bob@example.test": bob])
    let a = try #require(try await ids(harness, "alice@example.test")["Message 1"])
    let b = try #require(try await ids(harness, "bob@example.test")["Message 1"])

    let refused = await harness.run(["delete", a, b])
    #expect(refused.status == 1)
    #expect(
      refused.errors.contains("message \(b) of bob@example.test, which has no Trash"),
      "\(refused.errors)")
    #expect(refused.errors.contains("with it, message \(a) still moves to the Trash."))
    #expect(!wrote(alice) && !wrote(bob))

    let deleted = await harness.run(["delete", "--for-good", a, b, "--json"])
    #expect(deleted.status == 0, "\(deleted.errors)")
    let both = try deliveries(deleted.output)
    #expect(both["alice@example.test"]?["movedToTrash"] as? Int == 1)
    #expect(both["alice@example.test"]?["removedForGood"] as? Int == 0)
    #expect(both["bob@example.test"]?["movedToTrash"] as? Int == 0)
    #expect(both["bob@example.test"]?["removedForGood"] as? Int == 1)
    #expect(both.values.allSatisfy { $0["result"] as? String == "sent" })
    #expect(alice.uids(in: "Trash").count == 1, "the account with a Trash keeps its message")
    #expect(try await ids(harness, "alice@example.test", mailbox: "Trash")["Message 1"] == a)
    #expect(bob.uids(in: "INBOX").count == 1, "bob's second message stays")
    #expect(bob.uids(in: "Deleted").isEmpty)
    #expect(try await ids(harness, "bob@example.test")["Message 1"] == nil)
  }

  /// Runs a delete in two parts whose second part fails: another process syncs, so the first
  /// part is recorded and left to it (waiting on the clock for the send lock); meanwhile
  /// another process holds a write transaction, so the second part finds the database busy.
  private func deleteFailingInItsSecondPart(_ harness: Harness, _ arguments: [String]) async throws
    -> Harness.Result
  {
    let lock = try DataDirectoryLock(directory: harness.dataDirectory)
    defer { lock.release() }
    harness.setBusyTimeout(0.02)
    defer { harness.setBusyTimeout(MailDatabase.busyTimeout) }
    let running = Task { await harness.run(arguments) }
    await harness.clock.waitForSleepers(1)
    let writes = OtherWrites(on: harness.databaseFile)
    defer { writes.releaseWithoutWaiting() }
    #expect(writes.begin(), "another process holds a write transaction")
    harness.clock.advance(by: .seconds(3))
    return await running.value
  }

  /// When the second part of a delete fails, the first stays recorded; the line naming the
  /// second part's messages is an error, on standard error. A busy store does not prove that
  /// the engine recorded nothing (it may come after the engine recorded), so the line says they
  /// may or may not have been recorded, though here they were not.
  @Test func aFailedSecondPartIsReportedOnStandardError() async throws {
    let alice = server()
    let bob = server(mailboxes: withoutTrash)
    let harness = try await synced(["alice@example.test": alice, "bob@example.test": bob])
    let a = try #require(try await ids(harness, "alice@example.test")["Message 1"])
    let b = try #require(try await ids(harness, "bob@example.test")["Message 1"])

    let result = try await deleteFailingInItsSecondPart(harness, ["delete", "--for-good", a, b])
    #expect(result.status == ExitStatus.failure, "\(result.output)\(result.errors)")
    #expect(
      result.errors.contains("May or may not have been recorded: message \(b). The local store"),
      "\(result.errors)")
    #expect(!result.errors.contains("Not recorded"), "\(result.errors)")
    #expect(!result.output.contains("Not recorded"), "\(result.output)")
    #expect(!result.output.contains("May or may not"), "\(result.output)")
    #expect(result.output.contains("Moved 1 message to the Trash."), "\(result.output)")
    #expect(try await operations(harness)["alice@example.test"]?["pending"] as? Int == 1)
    #expect(try await operations(harness)["bob@example.test"]?["pending"] as? Int == 0)
    #expect(try await ids(harness, "bob@example.test")["Message 1"] == b)
    #expect(!wrote(alice) && !wrote(bob))
  }

  /// When the second part of a delete fails, the first stays recorded and the second part's
  /// messages are unchanged; the command exits 1 and names them (`error`, and `mayBeRecorded`
  /// rather than `notRecorded`: a busy store does not prove that the engine recorded nothing).
  @Test func aFailedSecondPartLeavesTheFirstRecorded() async throws {
    let alice = server()
    let bob = server(mailboxes: withoutTrash)
    let harness = try await synced(["alice@example.test": alice, "bob@example.test": bob])
    let a = try #require(try await ids(harness, "alice@example.test")["Message 1"])
    let b = try #require(try await ids(harness, "bob@example.test")["Message 1"])

    let result = try await deleteFailingInItsSecondPart(
      harness, ["delete", "--for-good", a, b, "--json"])
    #expect(result.status == ExitStatus.failure, "\(result.output)\(result.errors)")
    let document = try json(result.output)
    #expect((document["error"] as? [String: Any])?["code"] as? String == "busy", "\(document)")
    #expect(document["notRecorded"] == nil, "\(document)")
    #expect(document["mayBeRecorded"] as? [String] == [b], "\(document)")
    #expect(document["interrupted"] as? Bool == false)
    let delivered = try deliveries(result.output)
    #expect(delivered["alice@example.test"]?["movedToTrash"] as? Int == 1)
    #expect(delivered["bob@example.test"] == nil)
    #expect(try await operations(harness)["alice@example.test"]?["pending"] as? Int == 1)
    #expect(try await operations(harness)["bob@example.test"]?["pending"] as? Int == 0)
    #expect(try await ids(harness, "bob@example.test")["Message 1"] == b)
    #expect(!wrote(alice) && !wrote(bob))
  }

  /// The second part of a delete fails because its message is no longer there (another process
  /// removed it while the first part waited for the send lock): an error that proves nothing of
  /// it was recorded, so the command says it was not ("Not recorded", `notRecorded`).
  @Test(arguments: [false, true]) func aSecondPartWhoseMessageIsGoneIsNotRecorded(asJSON: Bool)
    async throws
  {
    let alice = server()
    let bob = server(mailboxes: withoutTrash)
    let harness = try await synced(["alice@example.test": alice, "bob@example.test": bob])
    let a = try #require(try await ids(harness, "alice@example.test")["Message 1"])
    let b = try #require(try await ids(harness, "bob@example.test")["Message 1"])
    let bob1 = MessageID(rawValue: try #require(Int64(b)))

    let lock = try DataDirectoryLock(directory: harness.dataDirectory)
    defer { lock.release() }
    let running = Task {
      await harness.run(["delete", "--for-good", a, b] + (asJSON ? ["--json"] : []))
    }
    await harness.clock.waitForSleepers(1)
    try await MailDatabase.open(at: harness.databaseFile).record(.remove, on: [bob1])
    harness.clock.advance(by: .seconds(3))
    let result = await running.value

    #expect(result.status == ExitStatus.failure, "\(result.output)\(result.errors)")
    if asJSON {
      let document = try json(result.output)
      #expect(
        (document["error"] as? [String: Any])?["code"] as? String == "notFound", "\(document)")
      #expect(document["notRecorded"] as? [String] == [b], "\(document)")
      #expect(document["mayBeRecorded"] == nil, "\(document)")
      #expect(try deliveries(result.output)["alice@example.test"]?["movedToTrash"] as? Int == 1)
    } else {
      #expect(
        result.errors.contains("Not recorded: message \(b). No message has the id \(b)."),
        "\(result.errors)")
      #expect(!result.errors.contains("May or may not"), "\(result.errors)")
      #expect(result.output.contains("Moved 1 message to the Trash."), "\(result.output)")
    }
    // Only the other process's removal is queued for bob.
    #expect(try await operations(harness)["bob@example.test"]?["pending"] as? Int == 1)
    #expect(try await operations(harness)["alice@example.test"]?["pending"] as? Int == 1)
    #expect(!wrote(alice) && !wrote(bob))
  }

  /// SIGINT between the two parts of a delete: the first stays recorded, the second is not
  /// recorded; the command exits 130 and names its messages (`error`, `notRecorded`).
  @Test func anInterruptBetweenThePartsLeavesTheFirstRecorded() async throws {
    let alice = server()
    let bob = server(mailboxes: withoutTrash)
    let harness = try await synced(["alice@example.test": alice, "bob@example.test": bob])
    let a = try #require(try await ids(harness, "alice@example.test")["Message 1"])
    let b = try #require(try await ids(harness, "bob@example.test")["Message 1"])

    // Another process syncs: the first part is recorded, then waits on the clock for the send
    // lock, where the interrupt comes.
    let lock = try DataDirectoryLock(directory: harness.dataDirectory)
    defer { lock.release() }
    let running = Task { await harness.run(["delete", "--for-good", a, b, "--json"]) }
    await harness.clock.waitForSleepers(1)
    #expect(harness.interrupt(), "the command listens while it records")
    let result = await running.value
    #expect(result.status == ExitStatus.interrupted, "\(result.output)\(result.errors)")
    let document = try json(result.output)
    #expect(document["interrupted"] as? Bool == true)
    #expect(
      (document["error"] as? [String: Any])?["code"] as? String == "interrupted", "\(document)")
    #expect(document["notRecorded"] as? [String] == [b])
    #expect(try await operations(harness)["alice@example.test"]?["pending"] as? Int == 1)
    #expect(try await operations(harness)["bob@example.test"]?["pending"] as? Int == 0)
    #expect(try await ids(harness, "bob@example.test")["Message 1"] == b)
    #expect(!wrote(alice) && !wrote(bob))
  }

  /// The second part of a delete failed: its messages are "not recorded" only for an error the
  /// engine throws before it records or in the transaction that records (an interrupt too: a
  /// cancelled action does not throw once recorded); for any other, which may come after the
  /// engine recorded, they may or may not have been recorded.
  @Test func aFailedSecondPartIsNotRecordedOnlyWhenTheErrorProvesIt() {
    let part = [MessageID(rawValue: 7)]
    let proving: [any Error] = [
      MailStoreError.messageNotFound(part[0]),
      MailStoreError.mailboxNotFound(MailboxID(rawValue: 1)),
      MailStoreError.invalidAction("no"), MessageDeletionError(.noTrash, account: AccountID()),
      CancellationError(),
    ]
    let notProving: [any Error] = [
      DataDirectoryLockError.unusable(directory: URL(fileURLWithPath: "/nowhere"), code: 13),
      MailStoreError.corruptValue(column: "flags", value: "?"),
    ]
    for error in proving { #expect(ActionRun.recordedNothing(error), "\(error)") }
    for error in notProving { #expect(!ActionRun.recordedNothing(error), "\(error)") }

    let failure = CLIError(.store, "The local store failed: x.")
    var outcome = ActionRun.Outcome(
      result: ActionResult(operations: [], delivery: [:]), interrupted: false, failure: failure,
      failedPart: part)
    #expect(outcome.failureNote?.raw == "Not recorded: message 7. The local store failed: x.")
    #expect(outcome.notRecorded == part)
    #expect(outcome.mayBeRecorded == nil)

    outcome.failedPartMayBeRecorded = true
    #expect(
      outcome.failureNote?.raw
        == "May or may not have been recorded: message 7. The local store failed: x.")
    #expect(outcome.notRecorded == nil)
    #expect(outcome.mayBeRecorded == part)
  }

  @Test func aMarkedTrashWinsOverTrashOption() async throws {
    let alice = server()
    let harness = try await synced(["alice@example.test": alice])
    let id = try #require(try await ids(harness, "alice@example.test")["Message 1"])
    let result = await harness.run(["delete", id, "--trash", "Archive"])
    #expect(result.status == 0, "\(result.errors)")
    #expect(result.errors.contains("its server marks Trash as Trash, which is used"))
    #expect(alice.uids(in: "Trash").count == 1)
    #expect(alice.uids(in: "Archive").isEmpty)
  }

  @Test func aMessageInTheTrashIsRemovedForGoodOnlyWithItsOption() async throws {
    let alice = server()
    let harness = try await synced(["alice@example.test": alice])
    let id = try #require(try await ids(harness, "alice@example.test")["Message 1"])
    try #require(await harness.run(["delete", id]).status == 0)
    #expect(alice.uids(in: "Trash").count == 1)

    let refused = await harness.run(["delete", id])
    #expect(refused.status == 1)
    #expect(refused.errors.contains("already in the Trash of alice@example.test"))
    #expect(try errorCode(await harness.run(["delete", id, "--json"])) == "confirmationNeeded")
    #expect(alice.uids(in: "Trash").count == 1)
    #expect(try await operations(harness)["alice@example.test"]?["pending"] as? Int == 0)

    let removed = await harness.run(["delete", id, "--for-good", "--json"])
    #expect(removed.status == 0, "\(removed.errors)")
    #expect(try json(removed.output)["action"] as? String == "delete")
    #expect(try deliveries(removed.output)["alice@example.test"]?["removedForGood"] as? Int == 1)
    #expect(alice.uids(in: "Trash").isEmpty)
    let gone = await harness.run(["mark", "--read", id])
    #expect(gone.status == 1, "a message removed for good is no longer shown")
  }

  // MARK: Reading changes nothing

  @Test func showRecordsNoOperation() async throws {
    let alice = server()
    let harness = try await synced(["alice@example.test": alice])
    let id = try #require(try await ids(harness, "alice@example.test")["Message 1"])
    for format in ["--text", "--raw", "--html"] {
      let shown = await harness.run(["show", id, format])
      #expect(shown.status == 0, "\(shown.errors)")
    }
    #expect(try await operations(harness)["alice@example.test"]?["pending"] as? Int == 0)
    let listed = try json(await harness.run(["messages", "--json"]).output)
    let message = (listed["messages"] as? [[String: Any]])?.first { $0["id"] as? String == id }
    #expect(message?["flags"] as? [String] == [], "showing a message does not mark it read")
    #expect(!wrote(alice))
  }

  // MARK: Terminal safety

  @Test func serverTextReachesTheTerminalWithoutControls() async throws {
    let evil = "Evil\u{1B}]0;title\u{07}\u{202E}Box\u{1B}[2J"
    let alice = server(
      mailboxes: FakeMailServer.standardMailboxes + [FakeMailServer.mailbox(evil)],
      subject: { "Hi\u{1B}[31m \u{9B}2J\u{0D}there \($0)" })
    let harness = try await synced(["alice@example.test": alice])
    let found = try await ids(harness, "alice@example.test")
    let first = try #require(found.first { $0.key.hasSuffix(" 1") }?.value)
    let second = try #require(found.first { $0.key.hasSuffix(" 2") }?.value)

    let moved = await harness.run(["move", "--to", evil, first], terminal: outputTerminal)
    #expect(moved.status == 0, "\(moved.errors)")
    #expect(alice.uids(in: evil).count == 1)
    #expect(
      terminalControls(moved.output + moved.errors).isEmpty, "\(moved.output.debugDescription)")

    alice.failNext(
      .moveMessages,
      with: MailProviderError(.permanent, "NO \u{1B}]0;x\u{07}refused", sessionEnded: false))
    let refused = await harness.run(["move", "--to", evil, second], terminal: outputTerminal)
    #expect(refused.status == 1)
    #expect(refused.output.contains("could not apply 1 action"), "\(refused.output)")
    #expect(
      terminalControls(refused.output + refused.errors).isEmpty,
      "\(refused.output.debugDescription)")

    let status = await harness.run(["status"], terminal: outputTerminal)
    #expect(status.output.contains("refused by the server"), "\(status.output)")
    #expect(
      terminalControls(status.output + status.errors).isEmpty, "\(status.output.debugDescription)")
    // JSON keeps the server's text exact.
    let document = await harness.run(["status", "--json"])
    #expect(document.output.contains("\\u001b[31m"), "\(document.output)")
  }
}
