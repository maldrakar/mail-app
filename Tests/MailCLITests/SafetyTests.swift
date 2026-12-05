import Foundation
import GRDB
import MailCredentials
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import MailSync
import Testing

@testable import MailCLI

/// Text a hostile server or sender could send: a CSI and an OSC sequence (ended by BEL), a C1
/// CSI, bidirectional overrides and isolates, a carriage return, a line feed and NUL.
private let hostileText =
  "\u{1B}[2J\u{1B}]0;owned\u{07}\u{9B}31m\u{202E}evil\u{2066}\r\nnext\0end"

/// Records an issue for every scalar of `text` a terminal would act on: C0 controls but the
/// line feed (the client's own line ends), DEL, C1 controls, the line and paragraph separators,
/// and bidirectional overrides and isolates.
private func expectTerminalSafe(
  _ text: String, _ what: String, sourceLocation: SourceLocation = #_sourceLocation
) {
  let unsafe = text.unicodeScalars.filter { scalar in
    switch scalar.value {
    case 0x0A: false
    case 0x00...0x1F, 0x7F...0x9F, 0x2028, 0x2029, 0x202A...0x202E, 0x2066...0x2069: true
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
    await check(harness, ["sync", "--bodies"])
    await check(harness, ["verify"])

    // show of a message that is not stored, from a server that then fails.
    let other = try Harness()
    let server = FakeMailServer()
    server.appendMessages(1, to: "INBOX")
    try await other.addAccount("bob@example.test", password: "b", server: server)
    #expect(await other.run(["sync"]).status == 0)
    let id = try await messageReference(other, uid: 1)
    other.failConnections(to: "imap.example.test", with: failure)
    await check(other, ["show", id])
  }

  /// A raw message is the sender's bytes: never written to a terminal without --force, and
  /// written exactly otherwise.
  @Test func rawMessagesReachATerminalOnlyWhenForced() async throws {
    let harness = try Harness()
    let raw = Data("Subject: \(hostileText)\r\n\r\n\(hostileText)\r\n".utf8) + Data([0xFF, 0x9B])
    let server = bodyServer(now: harness.clock.now, [(1, raw), (400, raw)])
    try await harness.addAccount("alice@example.test", password: "a", server: server)
    #expect(await harness.run(["sync", "--bodies"]).status == 0)
    for uid in [1, 2] {
      let id = try await messageReference(harness, uid: uid)
      let refused = await harness.run(["show", id, "--raw"], terminal: outputTerminal)
      #expect(refused.status == ExitStatus.usage)
      #expect(refused.outputBytes.isEmpty, "no byte of the message on the terminal")
      expectTerminalSafe(refused.errors, "show on a terminal, stderr")
      let machine = await harness.run(["show", id, "--raw", "--json"], terminal: outputTerminal)
      expectTerminalSafe(machine.output, "show --json on a terminal")
      expectTerminalSafe(machine.errors, "show --json on a terminal, stderr")
      let piped = await harness.run(["show", id, "--raw"])
      #expect(piped.outputBytes == raw, "a pipe gets the exact bytes")
      expectTerminalSafe(piped.errors, "show to a pipe, stderr")
    }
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
    #expect(await harness.run(["sync"]).status == 0)
    let message = try await messageReference(harness, uid: 1)
    let output = harness.directory.appendingPathComponent(
      "out \(hostileText.replacingOccurrences(of: "\0", with: ""))"
    ).path
    for arguments in [
      ["account", "list"], ["sync"], ["sync", "--bodies"], ["status"], ["mailboxes"],
      ["messages"], ["verify"], ["show", message, "--json"], ["show", message, "--output", output],
      ["account", "set-retention", id, "30"], ["sync", "--account", hostileText],
      ["account", "remove", id, "--yes"],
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

// MARK: - Line breaks

/// Everything a terminal, a pager or a log reader may take as the end of a line: line feed,
/// carriage return (alone and before a line feed), vertical tab, form feed, NEL, and the
/// Unicode line and paragraph separators.
private let lineBreaks = [
  "\n", "\r", "\r\n", "\u{0B}", "\u{0C}", "\u{85}", "\u{2028}", "\u{2029}",
]

private func isLineBreak(_ scalar: Unicode.Scalar) -> Bool {
  [0x0A, 0x0B, 0x0C, 0x0D, 0x85, 0x2028, 0x2029].contains(scalar.value)
}

/// `text` cut at every line break (a carriage return and a line feed count as two).
private func breakLines(_ text: String) -> [String] {
  text.unicodeScalars.split(omittingEmptySubsequences: false, whereSeparator: isLineBreak)
    .map { String(String.UnicodeScalarView($0)) }
}

/// The text of the live view without its own cursor control (a carriage return and "cursor
/// up" before each redraw, "erase line" before each line).
private func withoutLiveControl(_ text: String) -> String {
  text.replacing(#/\r\x{1B}\[[0-9]+A/#, with: "").replacing("\u{1B}[2K", with: "")
}

/// One run of the client in a scenario, as people see it.
private struct Run {
  var label: String
  var result: Harness.Result
  /// Whether stdout is the live view (its number of redraws is not fixed).
  var live = false
}

/// A terminal for the live view.
private let liveTerminal = TerminalInfo(
  outputIsTerminal: true, inputIsTerminal: false, width: 200, colors: false, cursorControl: true)

/// A terminal to answer prompts on, with output to a pipe.
private let promptTerminal = TerminalInfo(
  outputIsTerminal: false, inputIsTerminal: true, width: nil, colors: false,
  cursorControl: false)

/// Runs every human-mode command with `value` (text from outside: "Evil", a line break or a
/// space, "forged") as a provider error detail, a mailbox name, an account name, an account
/// address, a subject and a sender, a Keychain failure and a data directory path.
private func transcript(_ value: String) async throws -> [Run] {
  var runs: [Run] = []

  // A provider error detail.
  let failure = MailProviderError(.permanent, "BAD \(value)", sessionEnded: true)
  let failing = try Harness()
  failing.addServer("new@example.test", password: "pw")
  failing.failConnections(to: "imap.new.test", with: failure)
  runs.append(
    Run(
      label: "add with a failing server",
      result: await failing.run(
        [
          "account", "add", "--email", "new@example.test", "--host", "imap.new.test",
          "--password-stdin",
        ], stdin: "pw\n")))
  try await failing.addAccount("alice@example.test", password: "a")
  failing.failConnections(to: "imap.example.test", with: failure)
  runs.append(
    Run(
      label: "set-password with a failing server",
      result: await failing.run(
        ["account", "set-password", "alice@example.test", "--password-stdin"], stdin: "a\n")))
  runs.append(Run(label: "sync with a failing server", result: await failing.run(["sync"])))
  runs.append(
    Run(
      label: "live sync with a failing server",
      result: await failing.run(["sync"], terminal: liveTerminal), live: true))
  runs.append(Run(label: "verify with a failing server", result: await failing.run(["verify"])))

  // A mailbox name, and a mailbox that fails.
  let path = "Box \(value)"
  func serverWithMailbox() -> FakeMailServer {
    let server = FakeMailServer()
    server.addMailbox(
      ProviderMailbox(
        descriptor: MailboxDescriptor(path: path, delimiter: "/"), parentPath: nil,
        isSelectable: true))
    server.appendMessages(2, to: path)
    return server
  }
  let boxes = try Harness()
  let boxServer = try await boxes.addAccount(
    "alice@example.test", password: "a", server: serverWithMailbox())
  boxServer.failNext(
    .fetchHeaders, with: MailProviderError(.permanent, "BAD \(value)", sessionEnded: false))
  runs.append(Run(label: "sync with a failing mailbox", result: await boxes.run(["sync"])))
  runs.append(Run(label: "sync of a mailbox", result: await boxes.run(["sync"])))
  runs.append(
    Run(
      label: "live sync of a mailbox", result: await boxes.run(["sync"], terminal: liveTerminal),
      live: true))
  runs.append(
    Run(label: "sync --bodies of a mailbox", result: await boxes.run(["sync", "--bodies"])))
  for arguments in [
    ["status"], ["mailboxes"], ["messages", "--account", "alice@example.test", "--mailbox", path],
    ["verify"], ["verify", "--deep"],
  ] {
    runs.append(Run(label: "\(arguments) of a mailbox", result: await boxes.run(arguments)))
  }
  let listed = try json(
    await boxes.run(["messages", "--account", "alice@example.test", "--mailbox", path, "--json"])
      .output)
  let ids = ((listed["messages"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }
  try #require(ids.count == 2)
  boxServer.failNext(
    .fetchBody, with: MailProviderError(.permanent, "BAD \(value)", sessionEnded: false))
  runs.append(Run(label: "show with a failing server", result: await boxes.run(["show", ids[0]])))
  runs.append(
    Run(
      label: "show of a message in a mailbox, to a file",
      result: await boxes.run([
        "show", ids[1], "--output", boxes.directory.appendingPathComponent("out \(value)").path,
      ])))
  boxServer.appendMessages(1, to: path)
  runs.append(Run(label: "verify of a mismatched mailbox", result: await boxes.run(["verify"])))
  // A fresh harness: its interrupt stream has not been used by another run.
  let watching = try Harness()
  try await watching.addAccount("alice@example.test", password: "a", server: serverWithMailbox())
  let watchOutput = CapturedOutput()
  let watch = Task { await watching.run(["sync", "--watch"], output: watchOutput) }
  await watchOutput.waitFor("alice@example.test: synced:")
  // The body download that follows the pass reports its start and its end.
  await watchOutput.waitFor("alice@example.test: bodies: done")
  watching.interrupt()
  runs.append(Run(label: "sync --watch of a mailbox", result: await watch.value))

  // An account name.
  let named = try Harness()
  named.addServer("alice@example.test", password: "a")
  runs.append(
    Run(
      label: "add with a name",
      result: await named.run(
        [
          "account", "add", "--email", "alice@example.test", "--name", "Alice \(value)",
          "--host", "imap.example.test", "--password-stdin",
        ], stdin: "a\n")))
  runs.append(Run(label: "list with a name", result: await named.run(["account", "list"])))
  runs.append(
    Run(
      label: "set-retention of a name",
      result: await named.run(["account", "set-retention", "Alice \(value)", "all"])))
  runs.append(
    Run(
      label: "status of a name",
      result: await named.run(["status", "--account", "Alice \(value)"])))
  runs.append(
    Run(
      label: "status of an unknown name",
      result: await named.run(["status", "--account", "Nobody \(value)"])))

  // An account address.
  let email = "\(value)@example.test"
  let addressed = try Harness()
  let inbox = FakeMailServer()
  inbox.appendMessages(2, to: "INBOX")
  addressed.addServer(email, password: "pw", server: inbox)
  runs.append(
    Run(
      label: "add with an address",
      result: await addressed.run(
        ["account", "add", "--email", email, "--host", "imap.example.test", "--password-stdin"],
        stdin: "pw\n")))
  try await addressed.addAccount("bob@example.test", password: "b")
  let prompts = CapturedOutput()
  runs.append(
    Run(
      label: "set-password of an address at a prompt",
      result: await addressed.run(
        ["account", "set-password", email], terminal: promptTerminal,
        input: ScriptedInput(secret: "pw", prompts: prompts), errors: prompts)))
  runs.append(Run(label: "sync of an address", result: await addressed.run(["sync"])))
  runs.append(
    Run(
      label: "live sync of an address",
      result: await addressed.run(["sync"], terminal: liveTerminal), live: true))
  for arguments in [["account", "list"], ["status"], ["mailboxes"], ["messages"], ["verify"]] {
    runs.append(Run(label: "\(arguments) of an address", result: await addressed.run(arguments)))
  }
  let shown = try await messageReference(addressed, uid: 1)
  runs.append(
    Run(
      label: "show of an address on a terminal",
      result: await addressed.run(["show", shown], terminal: outputTerminal)))
  runs.append(
    Run(
      label: "remove of an address, declined at the prompt",
      result: await addressed.run(
        ["account", "remove", email], terminal: promptTerminal,
        input: ScriptedInput(lines: ["n"]))))
  runs.append(
    Run(
      label: "remove of an address",
      result: await addressed.run(["account", "remove", email, "--yes"])))

  // Header fields, a Keychain failure and a data directory path.
  let other = try Harness()
  let mail = FakeMailServer()
  mail.append(header("Re: \(value)", from: "Mallory \(value)", minute: 1), to: "INBOX")
  try await other.addAccount("alice@example.test", password: "a", server: mail)
  _ = await other.run(["sync"])
  runs.append(Run(label: "messages with header fields", result: await other.run(["messages"])))
  // (Not `show`: the fake server writes the header fields into the raw message as they are, so
  // a line break there really ends the header, and the rest is the message's text.)
  runs.append(
    Run(
      label: "attachment list of header fields on a terminal",
      result: await other.run(
        ["attachment", "list", try await messageReference(other, uid: 1)],
        terminal: outputTerminal)))
  other.failSecretReads(with: .temporarilyUnavailable("denied \(value)"))
  runs.append(Run(label: "sync with a failing Keychain", result: await other.run(["sync"])))
  runs.append(Run(label: "verify with a failing Keychain", result: await other.run(["verify"])))
  other.failSecretReads(with: nil)
  let busyDirectory = other.directory.appendingPathComponent("data \(value)", isDirectory: true)
  try FileManager.default.createDirectory(at: busyDirectory, withIntermediateDirectories: true)
  do {
    let lock = try DataDirectoryLock(directory: busyDirectory)
    runs.append(
      Run(
        label: "sync in a busy data directory",
        result: await other.run(
          ["sync", "--data-dir", busyDirectory.path], dataDirectoryOption: false)))
    withExtendedLifetime(lock) {}
  }
  return runs
}

@Suite(.timeLimit(.minutes(1)))
struct LineBreakSafetyTests {
  /// Outside text with a line break in it changes no line of human output: every run prints as
  /// many lines as with a space in its place, and the text stays on one line.
  @Test(arguments: lineBreaks)
  func outsideTextCannotForgeLines(_ lineBreak: String) async throws {
    let harmless = try await transcript("Evil forged")
    let hostile = try await transcript("Evil\(lineBreak)forged")
    try #require(harmless.count == hostile.count)
    for (safe, run) in zip(harmless, hostile) {
      for (stream, text, safeText) in [
        ("stdout", run.result.output, safe.result.output),
        ("stderr", run.result.errors, safe.result.errors),
      ] {
        let what = "\(run.label) \(stream) \(lineBreak.debugDescription)"
        let shown = run.live && stream == "stdout" ? withoutLiveControl(text) : text
        let foreign = shown.unicodeScalars.filter { isLineBreak($0) && $0 != "\n" }
        #expect(foreign.isEmpty, "\(what): \(shown.debugDescription)")
        if !(run.live && stream == "stdout") {
          #expect(
            breakLines(shown).count == breakLines(safeText).count,
            "\(what): \(shown.debugDescription) against \(safeText.debugDescription)")
        }
        #expect(
          breakLines(shown).allSatisfy { !$0.contains("forged") || $0.contains("Evil") },
          "\(what): \(shown.debugDescription)")
        #expect(
          shown.contains("forged") == safeText.contains("forged"),
          "\(what): the text is shown: \(shown.debugDescription)")
      }
    }
  }

  /// JSON keeps outside text exact: the line break is escaped, not removed.
  @Test(arguments: lineBreaks)
  func jsonKeepsLineBreaks(_ lineBreak: String) async throws {
    let value = "Evil\(lineBreak)forged"
    func strings(_ text: String) -> [String] {
      func collect(_ object: Any) -> [String] {
        switch object {
        case let text as String: [text]
        case let array as [Any]: array.flatMap(collect)
        case let dictionary as [String: Any]: dictionary.values.flatMap(collect)
        default: []
        }
      }
      if let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
        return collect(object)
      }
      return text.split(separator: "\n").flatMap { line in
        (try? JSONSerialization.jsonObject(with: Data(line.utf8))).map(collect) ?? []
      }
    }
    func expectKept(
      _ result: Harness.Result, _ expected: String, _ what: String,
      sourceLocation: SourceLocation = #_sourceLocation
    ) {
      #expect(isJSON(result.output), "\(what)", sourceLocation: sourceLocation)
      #expect(isJSON(result.errors), "\(what)", sourceLocation: sourceLocation)
      #expect(
        (strings(result.output) + strings(result.errors)).contains { $0.contains(expected) },
        "\(what): \(result.output.debugDescription) \(result.errors.debugDescription)",
        sourceLocation: sourceLocation)
    }

    let harness = try Harness()
    harness.addServer("new@example.test", password: "pw")
    harness.failConnections(
      to: "imap.new.test", with: MailProviderError(.permanent, "BAD \(value)", sessionEnded: true))
    expectKept(
      await harness.run(
        [
          "account", "add", "--email", "new@example.test", "--host", "imap.new.test",
          "--password-stdin", "--json",
        ], stdin: "pw\n"), "BAD \(value)", "add")

    let server = FakeMailServer()
    server.addMailbox(
      ProviderMailbox(
        descriptor: MailboxDescriptor(path: "Box \(value)", delimiter: "/"), parentPath: nil,
        isSelectable: true))
    server.append(header("Re: \(value)", minute: 1), to: "INBOX")
    server.appendMessages(1, to: "Box \(value)")
    try await harness.addAccount(
      "alice@example.test", password: "a", server: server, extra: ["--name", "Alice \(value)"])
    expectKept(await harness.run(["sync", "--json"]), "Box \(value)", "sync")
    expectKept(await harness.run(["account", "list", "--json"]), "Alice \(value)", "list")
    expectKept(await harness.run(["mailboxes", "--json"]), "Box \(value)", "mailboxes")
    expectKept(await harness.run(["messages", "--json"]), "Re: \(value)", "messages")
    let boxed = try json(
      await harness.run([
        "messages", "--account", "alice@example.test", "--mailbox", "Box \(value)", "--json",
      ]).output)
    let message = try #require((boxed["messages"] as? [[String: Any]])?.first?["id"] as? String)
    expectKept(await harness.run(["show", message, "--json"]), "Box \(value)", "show")
    expectKept(
      await harness.run(["status", "--account", "Nobody \(value)", "--json"]),
      "Nobody \(value)", "unknown account")
  }

  /// The reviewer's probe: a mailbox whose modified UTF-7 name,
  /// `Evil&AAo-bob@bank.test: synced: 5 mailboxes, 0 messages, 0 unread&AAo-X`, decodes to text
  /// with two line feeds.
  @Test func aMailboxNameCannotForgeASyncLine() async throws {
    let path = "Evil\nbob@bank.test: synced: 5 mailboxes, 0 messages, 0 unread\nX"
    let server = FakeMailServer()
    server.addMailbox(
      ProviderMailbox(
        descriptor: MailboxDescriptor(path: path, delimiter: "/"), parentPath: nil,
        isSelectable: true))
    let harness = try Harness()
    try await harness.addAccount("alice@example.test", password: "a", server: server)
    let result = await harness.run(["sync"])
    #expect(result.status == 0, "\(result.errors)")
    let lines = result.output.split(separator: "\n")
    #expect(!lines.contains { $0.hasPrefix("bob@bank.test") }, "\(result.output)")
    #expect(!lines.contains { $0.hasPrefix("X: synced") }, "\(result.output)")
    #expect(
      lines.contains(
        "alice@example.test: Evil bob@bank.test: synced: 5 mailboxes, 0 messages, 0 unread X: "
          + "synced"), "\(result.output)")
  }

  /// The reviewer's probe: a server error that ends in a line of our own.
  @Test func aServerErrorCannotForgeAMessageOfOurs() async throws {
    let harness = try Harness()
    harness.addServer("new@example.test", password: "pw")
    harness.failConnections(
      to: "imap.new.test",
      with: MailProviderError(
        .permanent, "BAD x\nmail-app: Added eve@example.test: 3 mailboxes found.",
        sessionEnded: true))
    let result = await harness.run(
      [
        "account", "add", "--email", "new@example.test", "--host", "imap.new.test",
        "--password-stdin",
      ], stdin: "pw\n")
    #expect(result.status == ExitStatus.failure)
    let lines = result.errors.split(separator: "\n")
    #expect(!lines.contains { $0.hasPrefix("mail-app: Added") }, "\(result.errors)")
    #expect(lines.count == 2, "a note and the error: \(result.errors)")
    #expect(lines.last?.hasPrefix("mail-app: error: ") == true)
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
  ///
  /// The write-ahead log is emptied first, as a checkpoint does: opening the database then
  /// needs the write lock (GRDB writes to an empty log when it opens a pool), so a command that
  /// opens it meanwhile finds it locked. With a non-empty log, opening needs no lock at all.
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
            // The first column is 1 when the checkpoint could not finish.
            guard try Int.fetchOne(db, sql: "PRAGMA wal_checkpoint(TRUNCATE)") == 0 else {
              continuation.resume(returning: false)
              return
            }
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
    let database = try DataDirectory.openDatabase(
      in: harness.dataDirectory, busyTimeout: MailDatabase.busyTimeout)
    let account = try #require(try await database.accounts().first)

    let finish = DispatchSemaphore(value: 0)
    let writer = try await holdWriteTransaction(on: harness.databaseFile, until: finish)
    // What the read-only commands read, while the transaction is open: the committed state.
    #expect(try await database.accounts().map(\.displayName) == ["alice@example.test"])
    #expect(try await database.mailboxes(of: account.id).count == 6)
    finish.signal()
    writer.inDatabase { _ in }
  }

  /// Only that the read-only commands go on when a write transaction ends around the time they
  /// open the database. Whether one met the lock and waited depends on timing, so this does not
  /// prove the wait: `BusyTimeoutTests` in the store's tests does, and
  /// `openingGivesUpWhenAWriteTransactionOutlastsTheBusyTimeout` shows that opening meets it.
  @Test func readOnlyCommandsGoOnOnceAWriteTransactionEnds() async throws {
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
      let run = Task { await harness.run(arguments) }
      // The writer commits (here: rolls back) while the command opens the database, or waits
      // for it inside SQLite (its busy timeout): either way the command goes on.
      finish.signal()
      writer.inDatabase { _ in }
      let result = await run.value
      #expect(result.status == 0, "\(arguments): \(result.errors)")
      #expect(!result.output.contains("changing"), "uncommitted changes are not seen")
    }
  }

  @Test func openingGivesUpWhenAWriteTransactionOutlastsTheBusyTimeout() async throws {
    let harness = try Harness()
    try await harness.addAccount("alice@example.test", password: "a")
    harness.setBusyTimeout(0.02)
    let finish = DispatchSemaphore(value: 0)
    let writer = try await holdWriteTransaction(on: harness.databaseFile, until: finish)
    let result = await harness.run(["status", "--json"])
    finish.signal()
    writer.inDatabase { _ in }
    #expect(result.status == ExitStatus.failure)
    let error = try #require(try json(result.errors)["error"] as? [String: Any])
    #expect(error["code"] as? String == "busy")
    #expect(
      (error["message"] as? String)?.contains(
        "Another mail-app process is using the data directory") == true)
  }

  /// A sync whose writes find the database locked by another process for longer than the busy
  /// timeout fails as a local problem (code `busy`), never as a network one.
  @Test func aBusyDatabaseIsNotReportedAsANetworkProblem() async throws {
    let harness = try Harness()
    let server = FakeMailServer()
    server.appendMessages(3, to: "INBOX")
    try await harness.addAccount("alice@example.test", password: "a", server: server)
    harness.setBusyTimeout(0.02)
    let finish = DispatchSemaphore(value: 0)
    let file = harness.databaseFile
    // Once sync has opened the database, another process holds a write transaction.
    harness.onCredentialStore {
      let began = DispatchSemaphore(value: 0)
      Thread {
        guard let writer = try? DatabaseQueue(path: file.path) else {
          began.signal()
          return
        }
        try? writer.inDatabase { db in
          try db.execute(sql: "BEGIN IMMEDIATE")
          began.signal()
          finish.wait()
          try db.execute(sql: "ROLLBACK")
        }
      }.start()
      began.wait()
    }
    defer { finish.signal() }

    let result = await harness.run(["sync", "--json"])
    #expect(result.status == ExitStatus.failure, "\(result.output)\(result.errors)")
    let lines = try jsonLines(result.output)
    let summary = try #require(lines.last)
    let account = try #require((summary["accounts"] as? [[String: Any]])?.first)
    #expect(account["result"] as? String == "failed")
    let error = try #require(account["error"] as? [String: Any])
    #expect(error["code"] as? String == "busy", "\(error)")
    let message = try #require(error["message"] as? String)
    #expect(message.contains("kept the local database busy"), "\(message)")
    #expect(!message.contains("Could not reach"))
    #expect(!message.contains("network"))
    let pass = try #require(lines.first { $0["type"] as? String == "pass" })
    #expect((pass["error"] as? [String: Any])?["code"] as? String == "busy")

    // The same transaction is still open.
    harness.onCredentialStore(nil)
    let human = await harness.run(["sync"])
    #expect(human.status == ExitStatus.failure)
    #expect(human.output.contains("kept the local database busy"), "\(human.output)")
    #expect(!human.output.contains("Check the host name"))
  }
}
