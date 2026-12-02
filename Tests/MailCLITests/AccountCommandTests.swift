import Foundation
import MailCredentials
import MailModel
import MailProvider
import MailProviderTestSupport
import Testing

@testable import MailCLI

@Suite(.timeLimit(.minutes(1)))
struct GeneralTests {
  @Test func versionAndHelpGoToStandardOutput() async throws {
    let harness = try Harness()
    let version = await harness.run(["--version"], dataDirectoryOption: false)
    #expect(version.status == 0)
    #expect(version.output.contains("\(AppIdentity.name) \(AppIdentity.version)"))

    for arguments in [["--help"], ["account", "--help"], ["help", "sync"], ["account"]] {
      let help = await harness.run(arguments, dataDirectoryOption: false)
      #expect(help.status == 0, "\(arguments)")
      #expect(help.output.contains("USAGE: \(AppIdentity.name)"), "\(arguments)")
      #expect(help.errors.isEmpty)
    }
    let addHelp = await harness.run(["account", "add", "--help"])
    #expect(addHelp.output.contains("--password-stdin"))
    #expect(addHelp.output.contains("--json"))
    #expect(addHelp.output.contains("--data-dir"))
  }

  @Test func usageErrorsExitWith64AndAreJSONWhenAsked() async throws {
    let harness = try Harness()
    let plain = await harness.run(["frobnicate"])
    #expect(plain.status == ExitStatus.usage)
    #expect(plain.output.isEmpty)
    #expect(plain.errors.contains("Error"))

    let structured = await harness.run(["messages", "--limit", "0", "--json"])
    #expect(structured.status == 64)
    #expect(structured.output.isEmpty)
    let document = try json(structured.errors)
    let error = try #require(document["error"] as? [String: Any])
    #expect(error["code"] as? String == "usage")
    #expect((error["message"] as? String)?.contains("--limit") == true)
    #expect(document["exitCode"] as? Int == 64)
  }

  @Test func runtimeErrorsAreJSONOnStandardErrorWithTheirExitStatus() async throws {
    let harness = try Harness()
    let result = await harness.run(["account", "remove", "nobody@example.test", "--yes", "--json"])
    #expect(result.status == ExitStatus.failure)
    #expect(result.output.isEmpty)
    let error = try #require(try json(result.errors)["error"] as? [String: Any])
    #expect(error["code"] as? String == "notFound")
  }
}

@Suite(.timeLimit(.minutes(1)))
struct AccountCommandTests {
  static let secret = "s3cret-app-pässword"

  @Test func addVerifiesThenStoresTheSecretOnlyInTheCredentialStore() async throws {
    let harness = try Harness()
    let server = FakeMailServer()
    server.appendMessages(3, to: "INBOX")
    harness.addServer("alice@example.test", password: Self.secret, server: server)
    let result = await harness.run(
      [
        "account", "add", "--email", "alice@example.test", "--name", "Alice", "--host",
        "imap.example.test", "--password-stdin",
      ], stdin: Self.secret + "\n")
    #expect(result.status == 0, "\(result.errors)")
    #expect(result.output.contains("Added alice@example.test (IMAP, imap.example.test:993, TLS)"))
    #expect(result.output.contains("6 mailboxes found"))

    let list = await harness.run(["account", "list", "--json"])
    let accounts = try #require(try json(list.output)["accounts"] as? [[String: Any]])
    #expect(accounts.count == 1)
    let account = try #require(accounts.first)
    #expect(account["email"] as? String == "alice@example.test")
    #expect(account["name"] as? String == "Alice")
    #expect(account["provider"] as? String == "genericIMAP")
    let incoming = try #require(account["incoming"] as? [String: Any])
    #expect(incoming["host"] as? String == "imap.example.test")
    #expect(incoming["port"] as? Int == 993)
    #expect(incoming["security"] as? String == "tls")
    #expect(incoming["username"] as? String == "alice@example.test")
    let id = try accountID(account)
    #expect(try await harness.credentials.secret(for: id) == .password(Self.secret))

    // The secret is nowhere else: not in any output, not in the database files.
    let sync = await harness.run(["sync"])
    #expect(sync.status == 0)
    for text in [result.output, result.errors, list.output, sync.output, sync.errors] {
      #expect(!text.contains(Self.secret))
    }
    let bytes = try harness.databaseBytes()
    #expect(bytes.range(of: Data(Self.secret.utf8)) == nil)
    #expect(bytes.range(of: Data("s3cret".utf8)) == nil)
  }

  @Test func aWrongPasswordIsClassifiedAndNothingIsSaved() async throws {
    let harness = try Harness()
    harness.addServer("bob@gmail.com", password: "right-password")
    let result = await harness.run(
      ["account", "add", "--email", "bob@gmail.com", "--password-stdin"],
      stdin: "wrong-password-123\n")
    #expect(result.status == ExitStatus.needsAttention)
    #expect(result.errors.contains("rejected the user name or password"))
    #expect(result.errors.contains("app password"))
    #expect(!result.errors.contains("wrong-password-123"))
    #expect(!result.output.contains("wrong-password-123"))

    let structured = await harness.run(
      ["account", "add", "--email", "bob@gmail.com", "--password-stdin", "--json"],
      stdin: "wrong-password-123")
    #expect(structured.status == 2)
    let error = try #require(try json(structured.errors)["error"] as? [String: Any])
    #expect(error["code"] as? String == "authenticationRejected")
    #expect(!structured.errors.contains("wrong-password-123"))

    let list = await harness.run(["account", "list", "--json"])
    #expect((try json(list.output)["accounts"] as? [Any])?.isEmpty == true)
    #expect(try harness.databaseBytes().range(of: Data("wrong-password-123".utf8)) == nil)
  }

  @Test func networkAndCertificateFailuresAreClassified() async throws {
    let harness = try Harness()
    harness.addServer("carol@example.test", password: "pw")
    harness.failConnections(
      to: "down.example.test",
      with: MailProviderError(.transient, "connection refused", sessionEnded: true))
    harness.failConnections(
      to: "mitm.example.test",
      with: MailProviderError(
        .secureConnectionFailed, "certificate verify failed", sessionEnded: true))

    let down = await harness.run(
      [
        "account", "add", "--email", "carol@example.test", "--host", "down.example.test",
        "--password-stdin", "--json",
      ], stdin: "pw")
    #expect(down.status == ExitStatus.failure)
    let downError = try #require(try json(down.errors)["error"] as? [String: Any])
    #expect(downError["code"] as? String == "network")
    #expect(
      (downError["message"] as? String)?.contains("Could not reach down.example.test:993") == true)

    let mitm = await harness.run(
      [
        "account", "add", "--email", "carol@example.test", "--host", "mitm.example.test",
        "--password-stdin",
      ], stdin: "pw")
    #expect(mitm.status == ExitStatus.needsAttention)
    #expect(mitm.errors.contains("certificate"))
  }

  @Test func presetsFillInTheServerAndStoreAnAppPassword() async throws {
    let harness = try Harness()
    harness.addServer("dave@gmail.com", password: "abcd efgh ijkl mnop")
    let result = await harness.run(
      ["account", "add", "--email", "dave@gmail.com", "--password-stdin", "--json"],
      stdin: "abcd efgh ijkl mnop\r\n")
    #expect(result.status == 0, "\(result.errors)")
    let account = try #require(try json(result.output)["account"] as? [String: Any])
    #expect(account["provider"] as? String == "gmail")
    let incoming = try #require(account["incoming"] as? [String: Any])
    #expect(incoming["host"] as? String == "imap.gmail.com")
    #expect(incoming["port"] as? Int == 993)
    #expect(incoming["security"] as? String == "tls")
    let id = try accountID(account)
    #expect(try await harness.credentials.secret(for: id) == .appPassword("abcd efgh ijkl mnop"))

    for (preset, host) in [
      ("icloud", "imap.mail.me.com"), ("yandex", "imap.yandex.com"), ("mailru", "imap.mail.ru"),
      ("fastmail", "imap.fastmail.com"),
    ] {
      let email = "x-\(preset)@example.test"
      harness.addServer(email, password: "pw")
      let added = await harness.run(
        ["account", "add", "--email", email, "--provider", preset, "--password-stdin", "--json"],
        stdin: "pw")
      #expect(added.status == 0, "\(preset): \(added.errors)")
      let incoming = try #require(
        (try json(added.output)["account"] as? [String: Any])?["incoming"] as? [String: Any])
      #expect(incoming["host"] as? String == host)
    }
  }

  @Test func missingValuesAreAskedForOnATerminalOnly() async throws {
    let harness = try Harness()
    harness.addServer("erin@example.test", password: "typed-secret")
    let notTerminal = await harness.run(["account", "add"])
    #expect(notTerminal.status == ExitStatus.usage)
    #expect(notTerminal.errors.contains("--email"))

    let noPassword = await harness.run(
      ["account", "add", "--email", "erin@example.test", "--host", "imap.example.test"])
    #expect(noPassword.status == ExitStatus.usage)
    #expect(noPassword.errors.contains("--password-stdin"))

    let terminal = TerminalInfo(
      outputIsTerminal: true, inputIsTerminal: true, width: 100, colors: false,
      cursorControl: true)
    let errors = CapturedOutput()
    let interactive = await harness.run(
      ["account", "add"], terminal: terminal,
      input: ScriptedInput(
        lines: ["erin@example.test", "imap.example.test"], secret: "typed-secret"),
      errors: errors)
    #expect(interactive.status == 0, "\(interactive.errors)")
    #expect(interactive.errors.contains("Email address: "))
    #expect(interactive.errors.contains("IMAP server host name: "))
    #expect(!interactive.errors.contains("typed-secret"))
    #expect(!interactive.output.contains("typed-secret"))
  }

  @Test func passwordInputIsCheckedAndUnencryptedRemoteConnectionsAreRefused() async throws {
    let harness = try Harness()
    harness.addServer("frank@example.test", password: "pw")
    let empty = await harness.run(
      ["account", "add", "--email", "frank@example.test", "--host", "h.test", "--password-stdin"],
      stdin: "\n")
    #expect(empty.status == ExitStatus.usage)
    #expect(empty.errors.contains("empty"))

    let plain = await harness.run(
      [
        "account", "add", "--email", "frank@example.test", "--host", "imap.example.test",
        "--security", "none", "--password-stdin",
      ], stdin: "pw")
    #expect(plain.status == ExitStatus.usage)
    #expect(plain.errors.contains("localhost"))

    let local = await harness.run(
      [
        "account", "add", "--email", "frank@example.test", "--host", "127.0.0.1", "--port",
        "1143", "--security", "none", "--password-stdin", "--json",
      ], stdin: "pw")
    #expect(local.status == 0, "\(local.errors)")

    let duplicate = await harness.run(
      [
        "account", "add", "--email", "frank@example.test", "--host", "127.0.0.1", "--port",
        "1143", "--security", "none", "--password-stdin",
      ], stdin: "pw")
    #expect(duplicate.status == ExitStatus.failure)
    #expect(duplicate.errors.contains("already added"))
  }

  @Test func listRemoveAndSetPassword() async throws {
    let harness = try Harness()
    try await harness.addAccount("alice@example.test", password: "a-pw")
    try await harness.addAccount("bob@example.test", password: "b-pw")

    let list = await harness.run(["account", "list"])
    let lines = list.output.split(separator: "\n")
    #expect(lines.count == 3)
    #expect(lines[0].hasPrefix("ID"))
    #expect(lines[1].contains("alice@example.test"))
    #expect(lines[2].contains("bob@example.test"))

    // A changed password on the server: sync needs attention until set-password.
    harness.addServer("bob@example.test", password: "new-b-pw", server: FakeMailServer())
    let rejected = await harness.run(
      ["account", "set-password", "bob@example.test", "--password-stdin"], stdin: "stale")
    #expect(rejected.status == ExitStatus.needsAttention)
    let updated = await harness.run(
      ["account", "set-password", "bob@example.test", "--password-stdin"], stdin: "new-b-pw")
    #expect(updated.status == 0, "\(updated.errors)")
    #expect(updated.output.contains("updated"))
    #expect(!updated.output.contains("new-b-pw"))

    let refused = await harness.run(["account", "remove", "alice@example.test"])
    #expect(refused.status == ExitStatus.usage)
    #expect(refused.errors.contains("--yes"))

    let ids = try #require(
      try json(await harness.run(["account", "list", "--json"]).output)["accounts"]
        as? [[String: Any]])
    let aliceID = try #require(ids.first?["id"] as? String)
    let removed = await harness.run(
      ["account", "remove", String(aliceID.prefix(6)), "--yes", "--json"])
    #expect(removed.status == 0, "\(removed.errors)")
    let document = try json(removed.output)
    #expect((document["removed"] as? [String: Any])?["email"] as? String == "alice@example.test")
    let id = try #require(UUID(uuidString: aliceID))
    #expect(try await harness.credentials.secret(for: AccountID(rawValue: id)) == nil)
    let remaining = await harness.run(["account", "list", "--json"])
    #expect((try json(remaining.output)["accounts"] as? [Any])?.count == 1)
  }

  @Test func accountsAreFoundByIDPrefixAddressOrNameAndAmbiguityIsAnError() throws {
    let a = Account(
      displayName: "Work", emailAddress: "a@example.test", providerKind: .genericIMAP,
      incoming: ServerSettings(host: "h", port: 993, security: .tls, username: "a"),
      outgoing: ServerSettings(host: "h", port: 465, security: .tls, username: "a"))
    var b = a
    b.id = AccountID()
    b.emailAddress = "b@example.test"
    #expect(try AccountSelection.resolve("A@EXAMPLE.TEST", in: [a, b]).id == a.id)
    #expect(
      try AccountSelection.resolve(String(b.id.description.prefix(8)), in: [a, b]).id == b.id)
    #expect(throws: CLIError.self) { try AccountSelection.resolve("Work", in: [a, b]) }
    #expect(throws: CLIError.self) { try AccountSelection.resolve("nobody", in: [a, b]) }
    #expect(try AccountSelection.resolve("Work", in: [a]).id == a.id)
  }
}
