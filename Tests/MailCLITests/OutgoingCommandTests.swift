import Foundation
import MailCredentials
import MailModel
import MailProvider
import MailProviderTestSupport
import Testing

@testable import MailCLI

@Suite(.timeLimit(.minutes(1)))
struct OutgoingCommandTests {
  static let secret = "0utgoing-sécret"
  static let email = "alice@example.test"

  /// The accounts of `account list --json`.
  private func listed(_ harness: Harness) async throws -> [[String: Any]] {
    let list = await harness.run(["account", "list", "--json"])
    try #require(list.status == 0, "\(list.errors)")
    return try #require(try json(list.output)["accounts"] as? [[String: Any]])
  }

  private func error(_ result: Harness.Result) throws -> [String: Any] {
    try #require(try json(result.errors)["error"] as? [String: Any])
  }

  @Test func aSeparatePasswordIsReadFromStandardInputCheckedAndStoredOnlyInTheStore()
    async throws
  {
    let harness = try Harness()
    try await harness.addAccount(Self.email, password: "incoming-pw")
    harness.setOutgoingPassword(Self.email, Self.secret)

    let result = await harness.run(
      [
        "account", "set-outgoing", Self.email, "--host", "smtp.example.test", "--security",
        "starttls", "--password-stdin",
      ], stdin: Self.secret + "\n")
    #expect(result.status == 0, "\(result.errors)")
    #expect(
      result.output.contains(
        "Outgoing server of alice@example.test set: smtp.example.test:587, STARTTLS, user "
          + "alice@example.test."))
    #expect(result.output.contains("It sends with its separate outgoing password."))
    #expect(result.output.contains("The server takes messages up to 10.5 MB."))
    #expect(result.errors.contains("nothing is sent"))

    let account = try #require(try await listed(harness).first)
    let outgoing = try #require(account["outgoing"] as? [String: Any])
    #expect(outgoing["host"] as? String == "smtp.example.test")
    #expect(outgoing["port"] as? Int == 587)
    #expect(outgoing["security"] as? String == "startTLS")
    #expect(outgoing["username"] as? String == Self.email)
    #expect(account["separateOutgoingPassword"] as? Bool == true)
    let id = try accountID(account)
    #expect(try await harness.credentials.separateOutgoingSecret(for: id) == .password(Self.secret))
    #expect(try await harness.credentials.secret(for: id) == .password("incoming-pw"))

    let table = await harness.run(["account", "list"])
    #expect(table.output.contains("OUTGOING"))
    #expect(table.output.contains("smtp.example.test:587, STARTTLS (separate password)"))

    // The secret is nowhere else: not in any output, not in the database files.
    for text in [result.output, result.errors, table.output, table.errors] {
      #expect(!text.contains(Self.secret))
    }
    #expect(try harness.databaseBytes().range(of: Data(Self.secret.utf8)) == nil)
  }

  @Test func theJSONDocumentHoldsTheAccountAndTheSizeLimit() async throws {
    let harness = try Harness()
    try await harness.addAccount(Self.email, password: "incoming-pw")
    let result = await harness.run(
      [
        "account", "set-outgoing", Self.email, "--host", "smtp.example.test", "--username",
        "alice", "--json",
      ])
    #expect(result.status == 0, "\(result.errors)")
    let document = try json(result.output)
    #expect(document["sizeLimit"] as? Int == 10 * 1024 * 1024)
    let account = try #require(document["account"] as? [String: Any])
    #expect(account["email"] as? String == Self.email)
    #expect(account["separateOutgoingPassword"] as? Bool == false)
    let outgoing = try #require(account["outgoing"] as? [String: Any])
    #expect(outgoing["host"] as? String == "smtp.example.test")
    #expect(outgoing["port"] as? Int == 465)
    #expect(outgoing["security"] as? String == "tls")
    #expect(outgoing["username"] as? String == "alice")
    #expect(!result.output.contains("incoming-pw"))
  }

  @Test func aWrongPasswordIsRejectedNotEchoedAndNothingIsSaved() async throws {
    let harness = try Harness()
    try await harness.addAccount(Self.email, password: "incoming-pw")
    harness.setOutgoingPassword(Self.email, Self.secret)
    let set = await harness.run(
      ["account", "set-outgoing", Self.email, "--host", "smtp.example.test", "--password-stdin"],
      stdin: Self.secret)
    try #require(set.status == 0, "\(set.errors)")
    let before = try await listed(harness)

    for extra in [[], ["--json"]] {
      let result = await harness.run(
        ["account", "set-outgoing", Self.email, "--host", "smtp.other.test", "--password-stdin"]
          + extra, stdin: "wrong-password-123\n")
      #expect(result.status == ExitStatus.needsAttention)
      #expect(!result.errors.contains("wrong-password-123"))
      #expect(!result.output.contains("wrong-password-123"))
      if extra.isEmpty {
        #expect(result.errors.contains("rejected the user name or password"))
      } else {
        #expect(try error(result)["code"] as? String == "authenticationRejected")
      }
    }
    // The account's own password is refused too: the server takes only the separate one.
    let same = await harness.run(
      ["account", "set-outgoing", Self.email, "--same-password", "--json"])
    #expect(same.status == ExitStatus.needsAttention)
    #expect(try error(same)["code"] as? String == "authenticationRejected")

    let after = try await listed(harness)
    #expect(after.count == 1)
    #expect(
      (after.first?["outgoing"] as? [String: Any])?["host"] as? String == "smtp.example.test")
    #expect(after.first?["separateOutgoingPassword"] as? Bool == true)
    #expect(
      NSDictionary(dictionary: try #require(after.first))
        == NSDictionary(dictionary: try #require(before.first)))
    let id = try accountID(try #require(after.first))
    #expect(try await harness.credentials.separateOutgoingSecret(for: id) == .password(Self.secret))
    #expect(try harness.databaseBytes().range(of: Data("wrong-password-123".utf8)) == nil)
  }

  @Test func samePasswordReturnsToTheAccountsPassword() async throws {
    let harness = try Harness()
    try await harness.addAccount(Self.email, password: "incoming-pw")
    harness.setOutgoingPassword(Self.email, Self.secret)
    let separate = await harness.run(
      ["account", "set-outgoing", Self.email, "--host", "smtp.example.test", "--password-stdin"],
      stdin: Self.secret)
    try #require(separate.status == 0, "\(separate.errors)")

    // Without a password option, the stored one stays (and is the one checked).
    let kept = await harness.run(["account", "set-outgoing", Self.email, "--port", "2465"])
    #expect(kept.status == 0, "\(kept.errors)")
    #expect(kept.output.contains("smtp.example.test:2465, TLS"))
    #expect(kept.output.contains("It sends with its separate outgoing password."))

    harness.setOutgoingPassword(Self.email, nil)
    let same = await harness.run(["account", "set-outgoing", Self.email, "--same-password"])
    #expect(same.status == 0, "\(same.errors)")
    #expect(same.output.contains("It sends with the account's password."))
    let account = try #require(try await listed(harness).first)
    #expect(account["separateOutgoingPassword"] as? Bool == false)
    let id = try accountID(account)
    #expect(try await harness.credentials.separateOutgoingSecret(for: id) == nil)
    #expect(try await harness.credentials.secret(for: id) == .password("incoming-pw"))
    let table = await harness.run(["account", "list"])
    #expect(table.output.contains("smtp.example.test:2465, TLS"))
    #expect(!table.output.contains("separate password"))
  }

  @Test func aPresetsOutgoingServerIsKeptAndCheckedWithAnAppPassword() async throws {
    let harness = try Harness()
    harness.addServer("bob@gmail.com", password: "app-pw")
    let add = await harness.run(
      ["account", "add", "--email", "bob@gmail.com", "--password-stdin"], stdin: "app-pw")
    try #require(add.status == 0, "\(add.errors)")
    harness.setOutgoingPassword("bob@gmail.com", "other-app-pw")

    let result = await harness.run(
      ["account", "set-outgoing", "bob@gmail.com", "--password-stdin"], stdin: "other-app-pw")
    #expect(result.status == 0, "\(result.errors)")
    #expect(result.output.contains("smtp.gmail.com:465, TLS, user bob@gmail.com."))
    let id = try accountID(try #require(try await listed(harness).first))
    #expect(
      try await harness.credentials.separateOutgoingSecret(for: id) == .appPassword("other-app-pw"))
  }

  @Test func usageErrorsChangeNothing() async throws {
    let harness = try Harness()
    try await harness.addAccount(Self.email, password: "incoming-pw")
    let cases: [([String], String)] = [
      (
        ["--host", "smtp.example.test", "--password-stdin", "--same-password"], "do not go together"
      ),
      (["--host", "smtp.example.test", "--security", "none"], "localhost"),
      (["--host", "smtp.example.test", "--security", "carrier-pigeon"], "tls, starttls or none"),
      (["--host", "smtp.example.test", "--port", "0"], "between 1 and 65535"),
      (["--host", ""], "empty"),
      ([], "--host"),
    ]
    for (arguments, message) in cases {
      let result = await harness.run(
        ["account", "set-outgoing", Self.email] + arguments, stdin: "pw\n")
      #expect(result.status == ExitStatus.usage, "\(arguments)")
      #expect(result.errors.contains(message), "\(arguments): \(result.errors)")
    }
    let account = try #require(try await listed(harness).first)
    #expect(account["outgoing"] is NSNull)
    #expect(account["separateOutgoingPassword"] as? Bool == false)

    // Unencrypted is fine for a server on this computer.
    let local = await harness.run(
      [
        "account", "set-outgoing", Self.email, "--host", "127.0.0.1", "--port", "1587",
        "--security", "none",
      ])
    #expect(local.status == 0, "\(local.errors)")
    #expect(local.output.contains("127.0.0.1:1587, no encryption"))

    let unknown = await harness.run(
      ["account", "set-outgoing", "nobody@example.test", "--host", "h.test", "--json"])
    #expect(unknown.status == ExitStatus.failure)
    #expect(try error(unknown)["code"] as? String == "notFound")
  }

  @Test func aMissingHostIsAskedForOnATerminal() async throws {
    let harness = try Harness()
    try await harness.addAccount(Self.email, password: "incoming-pw")
    let terminal = TerminalInfo(
      outputIsTerminal: true, inputIsTerminal: true, width: 100, colors: false,
      cursorControl: true)
    let result = await harness.run(
      ["account", "set-outgoing", Self.email], terminal: terminal,
      input: ScriptedInput(lines: ["smtp.example.test"], secret: nil))
    #expect(result.status == 0, "\(result.errors)")
    #expect(result.errors.contains("Outgoing (SMTP) server host name: "))
    #expect(result.output.contains("smtp.example.test:465, TLS"))
  }

  @Test func failuresOfTheCheckAreClassifiedAndSaveNothing() async throws {
    let harness = try Harness()
    try await harness.addAccount(Self.email, password: "incoming-pw")
    let cases: [(OutgoingFailure, Int32, String, String)] = [
      (
        OutgoingFailure(.noAnswer(.connectFailed), detail: "connection refused"),
        ExitStatus.failure, "network", "Could not reach smtp.example.test:587"
      ),
      (
        OutgoingFailure(.noAnswer(.timedOut), detail: "no answer"), ExitStatus.failure,
        "network", "Check the host name"
      ),
      (
        OutgoingFailure(.noAnswer(.secureConnectionFailed), detail: "untrusted"),
        ExitStatus.needsAttention, "certificate", "certificate"
      ),
      (
        OutgoingFailure(.notOffered(.secureConnectionUpgrade), detail: "no STARTTLS"),
        ExitStatus.needsAttention, "unsupported", "does not offer STARTTLS"
      ),
      (
        OutgoingFailure(.notOffered(.signInMethod(offered: ["XOAUTH2"])), detail: "no PLAIN"),
        ExitStatus.needsAttention, "unsupported", "XOAUTH2"
      ),
      (
        OutgoingFailure(.refused(temporary: true), serverText: "421 busy", detail: "421 busy"),
        ExitStatus.failure, "network", "refused for now"
      ),
      (
        OutgoingFailure(.refused(temporary: false), serverText: "554 no", detail: "554 no"),
        ExitStatus.failure, "server", "554 no"
      ),
      (
        OutgoingFailure(.credentialUnavailable, detail: "locked"), ExitStatus.needsAttention,
        "credentialStore", "locked"
      ),
    ]
    for (failure, status, code, message) in cases {
      harness.failOutgoing(to: "smtp.example.test", with: failure)
      let text = await harness.run(
        [
          "account", "set-outgoing", Self.email, "--host", "smtp.example.test", "--security",
          "starttls",
        ])
      #expect(text.status == status, "\(code)")
      #expect(text.errors.contains(message), "\(code): \(text.errors)")
      let structured = await harness.run(
        [
          "account", "set-outgoing", Self.email, "--host", "smtp.example.test", "--security",
          "starttls", "--json",
        ])
      #expect(structured.status == status, "\(code)")
      #expect(try error(structured)["code"] as? String == code)
    }
    let account = try #require(try await listed(harness).first)
    #expect(account["outgoing"] is NSNull)
  }

  @Test func anUnreadableOutgoingPasswordIsACredentialStoreProblem() async throws {
    let harness = try Harness()
    try await harness.addAccount(Self.email, password: "incoming-pw")
    harness.setOutgoingPassword(Self.email, Self.secret)
    let set = await harness.run(
      ["account", "set-outgoing", Self.email, "--host", "smtp.example.test", "--password-stdin"],
      stdin: Self.secret)
    try #require(set.status == 0, "\(set.errors)")

    harness.failSecretReads(with: .temporarilyUnavailable("the Keychain is locked"))
    let result = await harness.run(
      ["account", "set-outgoing", Self.email, "--port", "2465", "--json"])
    #expect(result.status == ExitStatus.needsAttention)
    let failure = try error(result)
    #expect(failure["code"] as? String == "credentialStore")
    #expect((failure["message"] as? String)?.contains("outgoing password") == true)
    #expect((failure["message"] as? String)?.contains("the Keychain is locked") == true)

    harness.failSecretReads(with: nil)
    let account = try #require(try await listed(harness).first)
    #expect((account["outgoing"] as? [String: Any])?["port"] as? Int == 465)
  }

  /// `account list` tells whether a separate outgoing password is stored without reading it:
  /// a store that refuses to give the secret still says there is one. When the store cannot say
  /// either, the list says it is unknown (JSON leaves the field out).
  @Test func theListTellsASeparatePasswordWithoutReadingIt() async throws {
    let harness = try Harness()
    try await harness.addAccount(Self.email, password: "incoming-pw")
    harness.setOutgoingPassword(Self.email, Self.secret)
    let set = await harness.run(
      ["account", "set-outgoing", Self.email, "--host", "smtp.example.test", "--password-stdin"],
      stdin: Self.secret)
    try #require(set.status == 0, "\(set.errors)")

    harness.failSecretReads(with: .temporarilyUnavailable("access to the secret was denied"))
    #expect(try await listed(harness).first?["separateOutgoingPassword"] as? Bool == true)
    let table = await harness.run(["account", "list"])
    #expect(table.status == 0, "\(table.errors)")
    #expect(
      table.output.contains("smtp.example.test:465, TLS (separate password)"), "\(table.output)")

    harness.failSecretPresenceChecks(with: .temporarilyUnavailable("the Keychain is locked"))
    let account = try #require(try await listed(harness).first)
    #expect(account["separateOutgoingPassword"] == nil)
    let unknown = await harness.run(["account", "list"])
    #expect(unknown.status == 0, "\(unknown.errors)")
    #expect(unknown.output.contains("TLS (separate password: unknown)"), "\(unknown.output)")
  }

  @Test func oneAccountsCheckFailsWhileTheOtherIsSet() async throws {
    let harness = try Harness()
    try await harness.addAccount(Self.email, password: "alice-pw")
    try await harness.addAccount("bob@example.test", password: "bob-pw")
    harness.setOutgoingPassword("bob@example.test", "bob-out")
    harness.failOutgoing(
      to: "smtp.bob.test", with: OutgoingFailure(.noAnswer(.connectFailed), detail: "refused"))

    let alice = await harness.run(
      ["account", "set-outgoing", Self.email, "--host", "smtp.alice.test", "--password-stdin"],
      stdin: "alice-pw")
    #expect(alice.status == 0, "\(alice.errors)")
    let bob = await harness.run(
      [
        "account", "set-outgoing", "bob@example.test", "--host", "smtp.bob.test",
        "--password-stdin",
      ], stdin: "bob-out")
    #expect(bob.status == ExitStatus.failure)

    let accounts = try await listed(harness)
    let byEmail = Dictionary(
      uniqueKeysWithValues: accounts.map { ($0["email"] as? String ?? "", $0) })
    let a = try #require(byEmail[Self.email])
    let b = try #require(byEmail["bob@example.test"])
    #expect((a["outgoing"] as? [String: Any])?["host"] as? String == "smtp.alice.test")
    #expect(a["separateOutgoingPassword"] as? Bool == true)
    #expect(b["outgoing"] is NSNull)
    #expect(b["separateOutgoingPassword"] as? Bool == false)
    #expect(try await harness.credentials.separateOutgoingSecret(for: accountID(b)) == nil)
    #expect(
      try await harness.credentials.separateOutgoingSecret(for: accountID(a))
        == .password("alice-pw"))

    let table = await harness.run(["account", "list"])
    #expect(table.output.contains("not set"))
    #expect(table.output.contains("smtp.alice.test:465, TLS (separate password)"))
  }

  @Test func helpListsTheOptions() async throws {
    let harness = try Harness()
    let help = await harness.run(["account", "set-outgoing", "--help"])
    for option in [
      "--host", "--port", "--security", "--username", "--password-stdin", "--same-password",
      "--json",
    ] {
      #expect(help.output.contains(option), "\(option)")
    }
    let account = await harness.run(["account", "--help"])
    #expect(account.output.contains("set-outgoing"))
  }
}

/// A store whose reads of one of the two secrets fail.
private struct OneFailingReadStore: CredentialStore {
  let base = InMemoryCredentialStore()
  let failing: ObservedCredentialStore.Item
  let failure = CredentialStoreError.temporarilyUnavailable("locked")

  func secret(for account: AccountID) async throws -> AccountSecret? {
    if failing == .account { throw failure }
    return try await base.secret(for: account)
  }

  func setSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    try await base.setSecret(secret, for: account)
  }

  func deleteSecret(for account: AccountID) async throws {
    try await base.deleteSecret(for: account)
  }

  func separateOutgoingSecret(for account: AccountID) async throws -> AccountSecret? {
    if failing == .separateOutgoing { throw failure }
    return try await base.separateOutgoingSecret(for: account)
  }

  func setSeparateOutgoingSecret(_ secret: AccountSecret, for account: AccountID) async throws {
    try await base.setSeparateOutgoingSecret(secret, for: account)
  }

  func deleteSeparateOutgoingSecret(for account: AccountID) async throws {
    try await base.deleteSeparateOutgoingSecret(for: account)
  }
}

@Suite(.timeLimit(.minutes(1)))
struct ObservedCredentialStoreTests {
  let account = Account(
    displayName: "A", emailAddress: "a@example.test", providerKind: .genericIMAP,
    incoming: ServerSettings(host: "imap.example.test", port: 993, security: .tls, username: "a"),
    outgoing: ServerSettings(host: "smtp.example.test", port: 465, security: .tls, username: "a"))

  @Test func aFailedOutgoingReadIsNotBlamedForTheIncomingServer() async throws {
    let store = ObservedCredentialStore(OneFailingReadStore(failing: .separateOutgoing), name: "K")
    try await store.setSecret(.password("pw"), for: account.id)
    await #expect(throws: CredentialStoreError.self) {
      try await store.separateOutgoingSecret(for: self.account.id)
    }
    #expect(try await store.secret(for: account.id) == .password("pw"))
    #expect(store.failure(of: .separateOutgoing, for: account.id) != nil)
    #expect(store.failure(for: account.id) == nil)

    // The incoming server's network failure stays a network failure.
    let network = store.explain(
      MailProviderError(.transient, "connection refused", sessionEnded: true), for: account)
    #expect(network.code == .network)
    // The outgoing check's missing credential is the store's problem, naming that password.
    let outgoing = store.explain(
      OutgoingFailure(.credentialUnavailable, detail: "locked"), for: account,
      server: account.outgoing)
    #expect(outgoing.code == .credentialStore)
    #expect(outgoing.message.shown.contains("outgoing password of a@example.test"))
    // A rejected password is not.
    let rejected = store.explain(
      OutgoingFailure(.authenticationRejected, detail: "535"), for: account,
      server: account.outgoing)
    #expect(rejected.code == .authenticationRejected)
  }

  @Test func aFailedIncomingReadIsNotForgottenByAnOutgoingRead() async throws {
    let store = ObservedCredentialStore(OneFailingReadStore(failing: .account), name: "K")
    await #expect(throws: CredentialStoreError.self) {
      try await store.secret(for: self.account.id)
    }
    #expect(try await store.separateOutgoingSecret(for: account.id) == nil)
    #expect(store.failure(for: account.id) != nil)
    #expect(store.failure(of: .separateOutgoing, for: account.id) == nil)

    let incoming = store.explain(
      MailProviderError(.transient, "locked", sessionEnded: true), for: account)
    #expect(incoming.code == .credentialStore)
    let outgoing = store.explain(
      OutgoingFailure(.credentialUnavailable, detail: "locked"), for: account,
      server: account.outgoing)
    #expect(outgoing.code == .credentialStore)
    #expect(!outgoing.message.shown.contains("outgoing password"))
  }
}
