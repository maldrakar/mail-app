import Foundation
import GRDB
import MailCredentials
import MailModel
import MailProvider
import MailProviderTestSupport
import Testing

@testable import MailCLI

/// Text a hostile server or sender could send: a CSI and an OSC sequence (ended by BEL), a C1
/// CSI, bidirectional overrides and isolates, a carriage return, a line feed and NUL.
private let hostileText =
  "\u{1B}[2J\u{1B}]0;owned\u{07}\u{9B}31m\u{202E}evil\u{2066}\r\nnext\0end"

/// Records an issue for every scalar of `text` a terminal would act on: C0 controls but the
/// line feed, DEL, C1 controls, and bidirectional overrides and isolates.
private func expectTerminalSafe(
  _ text: String, _ what: String, sourceLocation: SourceLocation = #_sourceLocation
) {
  let unsafe = text.unicodeScalars.filter { scalar in
    switch scalar.value {
    case 0x0A: false
    case 0x00...0x1F, 0x7F...0x9F, 0x202A...0x202E, 0x2066...0x2069: true
    default: false
    }
  }
  #expect(
    unsafe.isEmpty,
    "\(what): unsafe scalars \(unsafe.map { String($0.value, radix: 16) }) in \(text.debugDescription)",
    sourceLocation: sourceLocation)
}

/// Whether `text` is empty, one JSON document, or JSON lines.
private func isJSON(_ text: String) -> Bool {
  guard !text.isEmpty else { return true }
  if (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil { return true }
  return text.split(separator: "\n").allSatisfy {
    (try? JSONSerialization.jsonObject(with: Data($0.utf8))) != nil
  }
}

@Suite(.timeLimit(.minutes(1)))
struct TerminalSafetyTests {
  private let failure = MailProviderError(.permanent, hostileText, sessionEnded: true)

  /// Runs `arguments` for people and for machines: what people see holds no terminal control,
  /// and the JSON is valid and still carries the server's text (escaped).
  private func check(
    _ harness: Harness, _ arguments: [String], stdin: String = "",
    sourceLocation: SourceLocation = #_sourceLocation
  ) async {
    let human = await harness.run(arguments, stdin: stdin)
    #expect(human.status != 0, sourceLocation: sourceLocation)
    expectTerminalSafe(human.output, "\(arguments) stdout", sourceLocation: sourceLocation)
    expectTerminalSafe(human.errors, "\(arguments) stderr", sourceLocation: sourceLocation)
    #expect(
      (human.output + human.errors).contains("evil"), "the detail is shown",
      sourceLocation: sourceLocation)

    let machine = await harness.run(arguments + ["--json"], stdin: stdin)
    #expect(machine.status == human.status, sourceLocation: sourceLocation)
    #expect(isJSON(machine.output), "\(machine.output)", sourceLocation: sourceLocation)
    #expect(isJSON(machine.errors), "\(machine.errors)", sourceLocation: sourceLocation)
    #expect(
      (machine.output + machine.errors).contains("\\u001b[2J"), "escaped in JSON",
      sourceLocation: sourceLocation)
  }

  @Test func anEscapeLadenServerErrorNeverReachesTheTerminal() async throws {
    let harness = try Harness()
    // account add
    harness.addServer("new@example.test", password: "pw")
    harness.failConnections(to: "imap.new.test", with: failure)
    await check(
      harness,
      [
        "account", "add", "--email", "new@example.test", "--host", "imap.new.test",
        "--password-stdin",
      ], stdin: "pw\n")

    // set-password, sync and verify of an account whose server then fails.
    try await harness.addAccount("alice@example.test", password: "a")
    harness.failConnections(to: "imap.example.test", with: failure)
    await check(
      harness, ["account", "set-password", "alice@example.test", "--password-stdin"],
      stdin: "a\n")
    await check(harness, ["sync"])
    await check(harness, ["verify"])
  }

  @Test func hostileNamesAddressesAndMailboxesAreSanitized() async throws {
    let harness = try Harness()
    let email = "evil\u{1B}[31m\u{202E}@example.test"
    let server = FakeMailServer()
    server.addMailbox(
      ProviderMailbox(
        descriptor: MailboxDescriptor(path: "Box\u{1B}]0;x\u{07}\u{202E}", delimiter: "/"),
        parentPath: nil, isSelectable: true))
    server.appendMessages(2, to: "INBOX")
    harness.addServer(email, password: "pw", server: server)
    let added = await harness.run(
      [
        "account", "add", "--email", email, "--name", hostileText, "--host", "imap.example.test",
        "--password-stdin",
      ], stdin: "pw\n")
    #expect(added.status == 0, "\(added.errors)")
    expectTerminalSafe(added.output + added.errors, "add")

    let id = try #require(
      (try json(await harness.run(["account", "list", "--json"]).output)["accounts"]
        as? [[String: Any]])?.first?["id"] as? String)
    for arguments in [
      ["account", "list"], ["sync"], ["status"], ["mailboxes"], ["messages"], ["verify"],
      ["sync", "--account", hostileText], ["account", "remove", id, "--yes"],
    ] {
      let result = await harness.run(arguments)
      expectTerminalSafe(result.output, "\(arguments) stdout")
      expectTerminalSafe(result.errors, "\(arguments) stderr")
    }
  }

  @Test func theLiveViewUsesOnlyItsOwnCursorControl() async throws {
    let harness = try Harness()
    try await harness.addAccount("alice@example.test", password: "a")
    harness.failConnections(to: "imap.example.test", with: failure)
    let terminal = TerminalInfo(
      outputIsTerminal: true, inputIsTerminal: false, width: 200, colors: false,
      cursorControl: true)
    let result = await harness.run(["sync"], terminal: terminal)
    let ownControl = try Regex(#"\r?\u{1B}\[[0-9]*[AK]"#)
    expectTerminalSafe(result.output.replacing(ownControl, with: ""), "live stdout")
    expectTerminalSafe(result.errors, "live stderr")
  }
}

@Suite(.timeLimit(.minutes(1)))
struct PasswordInputTests {
  private func add(_ harness: Harness, stdin: String) async -> Harness.Result {
    await harness.run(
      [
        "account", "add", "--email", "pat@example.test", "--host", "imap.example.test",
        "--password-stdin", "--json",
      ], stdin: stdin)
  }

  @Test func oneFinalLineEndingIsRemovedAndOtherBreaksAreRefused() async throws {
    for (input, stored) in [("pw\n", "pw"), ("pw\r\n", "pw"), ("pw", "pw")] {
      let harness = try Harness()
      harness.addServer("pat@example.test", password: stored)
      let result = await add(harness, stdin: input)
      #expect(result.status == 0, "\(input.debugDescription): \(result.errors)")
      let id = try accountID(try #require(try json(result.output)["account"] as? [String: Any]))
      #expect(try await harness.credentials.secret(for: id) == .password(stored))
    }
    for input in ["p\r\nw", "p\rw", "pw\r", "pw\n\n", "pw\r\n\r\n", "p\0w", "\r\n"] {
      let harness = try Harness()
      harness.addServer("pat@example.test", password: input)
      let result = await add(harness, stdin: input)
      #expect(result.status == ExitStatus.usage, "\(input.debugDescription)")
      #expect(
        (try? json(result.errors))?["error"] != nil, "\(input.debugDescription): \(result.errors)")
      let listed = await harness.run(["account", "list", "--json"])
      #expect(!listed.output.contains("pat@"))
    }
  }

  @Test func aTypedPasswordThatMayHaveBeenCutIsRefused() async throws {
    let terminal = TerminalInfo(
      outputIsTerminal: true, inputIsTerminal: true, width: 100, colors: false,
      cursorControl: false)
    let longest = String(repeating: "a", count: PasswordInput.maximumTypedLength - 1)
    let harness = try Harness()
    harness.addServer("pat@example.test", password: longest)
    let fits = await harness.run(
      ["account", "add", "--email", "pat@example.test", "--host", "imap.example.test"],
      terminal: terminal, input: ScriptedInput(secret: longest))
    #expect(fits.status == 0, "\(fits.errors)")

    let filled = String(repeating: "b", count: PasswordInput.maximumTypedLength)
    let other = try Harness()
    other.addServer("pat@example.test", password: filled)
    let cut = await other.run(
      ["account", "add", "--email", "pat@example.test", "--host", "imap.example.test"],
      terminal: terminal, input: ScriptedInput(secret: filled))
    #expect(cut.status == ExitStatus.usage)
    #expect(cut.errors.contains("--password-stdin"))
  }
}

@Suite(.timeLimit(.minutes(1)))
struct AccountSettingsTests {
  @Test func starttlsIsRefusedUntilItIsSupported() async throws {
    let harness = try Harness()
    harness.addServer("sam@example.test", password: "pw")
    let result = await harness.run(
      [
        "account", "add", "--email", "sam@example.test", "--host", "imap.example.test",
        "--security", "starttls", "--password-stdin",
      ], stdin: "pw")
    #expect(result.status == ExitStatus.usage)
    #expect(result.errors.contains("STARTTLS is not supported yet; use TLS on port 993"))
  }

  @Test func outgoingSettingsAreTheDocumentedOnesOrNotSet() async throws {
    let harness = try Harness()
    for (email, host, port, security) in [
      ("a@icloud.com", "smtp.mail.me.com", 587, "startTLS"),
      ("a@gmail.com", "smtp.gmail.com", 465, "tls"),
      ("a@yandex.ru", "smtp.yandex.com", 465, "tls"),
      ("a@mail.ru", "smtp.mail.ru", 465, "tls"),
      ("a@fastmail.com", "smtp.fastmail.com", 465, "tls"),
    ] {
      harness.addServer(email, password: "pw")
      let result = await harness.run(
        ["account", "add", "--email", email, "--password-stdin", "--json"], stdin: "pw")
      #expect(result.status == 0, "\(email): \(result.errors)")
      let account = try #require(try json(result.output)["account"] as? [String: Any])
      let outgoing = try #require(account["outgoing"] as? [String: Any], "\(email)")
      #expect(outgoing["host"] as? String == host)
      #expect(outgoing["port"] as? Int == port, "\(email)")
      #expect(outgoing["security"] as? String == security, "\(email)")
    }
    harness.addServer("g@example.test", password: "pw")
    let generic = await harness.run(
      [
        "account", "add", "--email", "g@example.test", "--host", "imap.example.test",
        "--password-stdin", "--json",
      ], stdin: "pw")
    let account = try #require(try json(generic.output)["account"] as? [String: Any])
    #expect(account["outgoing"] is NSNull)
  }

  @Test func aKeychainThatRefusesAccessIsACredentialStoreProblem() async throws {
    let harness = try Harness()
    try await harness.addAccount("alice@example.test", password: "a")
    harness.failSecretReads(
      with: .temporarilyUnavailable("User interaction is not allowed. (-25308)"))

    let sync = await harness.run(["sync", "--json"])
    #expect(sync.status == ExitStatus.needsAttention)
    let summary = try #require(try jsonLines(sync.output).last)
    let account = try #require((summary["accounts"] as? [[String: Any]])?.first)
    #expect(account["result"] as? String == "needsAttention")
    let error = try #require(account["error"] as? [String: Any])
    #expect(error["code"] as? String == "credentialStore")
    #expect((error["message"] as? String)?.contains("the Keychain") == true)

    let human = await harness.run(["sync"])
    #expect(!human.output.contains("Could not reach"))
    #expect(human.output.contains("Keychain"))

    let verify = await harness.run(["verify", "--json"])
    #expect(verify.status == ExitStatus.needsAttention)
    let checked = try #require((try json(verify.output)["accounts"] as? [[String: Any]])?.first)
    #expect((checked["error"] as? [String: Any])?["code"] as? String == "credentialStore")
  }
}

@Suite(.timeLimit(.minutes(1)))
struct ConcurrentUseTests {
  @Test func anAccountRemovedBeforeSyncStartsIsNotWaitedFor() async throws {
    let harness = try Harness()
    try await harness.addAccount("alice@example.test", password: "a")
    try await harness.addAccount("bob@example.test", password: "b")
    let file = harness.databaseFile.path
    // Between listing the accounts and starting, another process removes Bob.
    harness.onCredentialStore {
      let queue = try? DatabaseQueue(path: file)
      _ = try? queue?.write {
        try $0.execute(sql: "DELETE FROM account WHERE emailAddress = 'bob@example.test'")
      }
    }
    let result = await harness.run(["sync", "--json"])
    #expect(result.status == 0, "\(result.errors)")
    let summary = try #require(try jsonLines(result.output).last)
    let accounts = try #require(summary["accounts"] as? [[String: Any]])
    #expect(accounts.map { $0["email"] as? String } == ["alice@example.test"])

    // And when every listed account is gone.
    harness.onCredentialStore {
      let queue = try? DatabaseQueue(path: file)
      _ = try? queue?.write { try $0.execute(sql: "DELETE FROM account") }
    }
    let none = await harness.run(["sync"])
    #expect(none.status == 0, "\(none.errors)")
    #expect(none.errors.contains("No accounts"))
  }

  @Test func aSecondWriterFailsAtOnceWithAClearMessage() async throws {
    let harness = try Harness()
    try await harness.addAccount("alice@example.test", password: "a")
    harness.addServer("bob@example.test", password: "b")
    do {
      // Another process changing the data directory (a sync --watch, say).
      let other = try DataDirectoryLock(directory: harness.dataDirectory)
      for (arguments, stdin) in [
        (["sync"], ""),
        (
          [
            "account", "add", "--email", "bob@example.test", "--host", "h.test", "--password-stdin",
          ],
          "b"
        ),
        (["account", "set-password", "alice@example.test", "--password-stdin"], "a"),
        (["account", "remove", "alice@example.test", "--yes"], ""),
      ] {
        let result = await harness.run(arguments + ["--json"], stdin: stdin)
        #expect(result.status == ExitStatus.failure, "\(arguments)")
        let error = try #require(try json(result.errors)["error"] as? [String: Any])
        #expect(error["code"] as? String == "busy", "\(arguments)")
        #expect(
          (error["message"] as? String)?.contains(
            "Another mail-app process is using the data directory") == true)
      }
      withExtendedLifetime(other) {}
    }
    let after = await harness.run(["sync"])
    #expect(after.status == 0, "\(after.errors)")
  }

  /// Holds a write transaction on `file` from another connection, as a sync in another process
  /// does while it stores a batch, until `finish` is signalled.
  private func holdWriteTransaction(on file: URL, until finish: DispatchSemaphore) async throws
    -> DatabaseQueue
  {
    // GRDB ends transactions at the end of each access, so one access stays open on a thread
    // of its own.
    let writer = try DatabaseQueue(path: file.path)
    let began = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
      Thread {
        do {
          try writer.inDatabase { db in
            try db.execute(sql: "BEGIN IMMEDIATE")
            try db.execute(sql: "UPDATE account SET displayName = 'changing'")
            continuation.resume(returning: true)
            finish.wait()
            try db.execute(sql: "ROLLBACK")
          }
        } catch {
          continuation.resume(returning: false)
        }
      }.start()
    }
    #expect(began)
    return writer
  }

  @Test func readsDoNotWaitForAWriteTransaction() async throws {
    let harness = try Harness()
    let server = FakeMailServer()
    server.appendMessages(3, to: "INBOX")
    try await harness.addAccount("alice@example.test", password: "a", server: server)
    #expect(await harness.run(["sync"]).status == 0)
    let database = try DataDirectory.openDatabase(in: harness.dataDirectory)
    let account = try #require(try await database.accounts().first)

    let finish = DispatchSemaphore(value: 0)
    let writer = try await holdWriteTransaction(on: harness.databaseFile, until: finish)
    // What the read-only commands read, while the transaction is open: the committed state.
    #expect(try await database.accounts().map(\.displayName) == ["alice@example.test"])
    #expect(try await database.mailboxes(of: account.id).count == 6)
    finish.signal()
    writer.inDatabase { _ in }
  }

  @Test func readOnlyCommandsWaitOutAWriteTransactionWhenOpening() async throws {
    let harness = try Harness()
    let server = FakeMailServer()
    server.appendMessages(3, to: "INBOX")
    try await harness.addAccount("alice@example.test", password: "a", server: server)
    #expect(await harness.run(["sync"]).status == 0)

    for arguments in [
      ["account", "list"], ["status"], ["mailboxes"], ["messages"], ["verify", "--deep"],
    ] {
      let finish = DispatchSemaphore(value: 0)
      let writer = try await holdWriteTransaction(on: harness.databaseFile, until: finish)
      let release = Task {
        try await Task.sleep(for: .milliseconds(200))
        finish.signal()
      }
      let result = await harness.run(arguments)
      #expect(result.status == 0, "\(arguments): \(result.errors)")
      #expect(!result.output.contains("changing"), "uncommitted changes are not seen")
      try await release.value
      writer.inDatabase { _ in }
    }
  }
}
