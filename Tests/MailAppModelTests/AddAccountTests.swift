import Foundation
import MailCredentials
import MailEngine
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import Testing

@testable import MailAppModel

/// Adding accounts in the app: the form, the sign-in check, and what is stored.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct AddAccountTests {
  private let servers = Servers()

  private func openModel(_ store: MailAppEnvironment.StoreLocation = .inMemory) async -> AppModel {
    let model = AppModel(environment: servers.environment(store))
    await model.open()
    return model
  }

  /// A form for an account on a server without a preset.
  private func imapForm(
    _ model: AppModel, email: String = "alice@example.test", password: String = "secret"
  ) -> AddAccountForm {
    let form = model.makeAddAccountForm()
    form.emailAddress = email
    form.host = "imap.example.test"
    form.password = password
    return form
  }

  private func openSessions(_ server: FakeMailServer) -> Int {
    server.calls.filter { $0 == .openSession }.count
  }

  /// Submits `form` while another sign-in is held at the closed gate. Returns once the submit
  /// has ended, or, should it reach the gate too, opens the gate and waits for it, so that a
  /// missing refusal fails the test instead of holding it for ever.
  private func submitWhileHeld(_ form: AddAccountForm) async {
    let before = servers.signIns.arrivals
    let ended = Flag()
    let submit = Task {
      await form.submit()
      ended.set()
    }
    while !ended.isSet, servers.signIns.arrivals == before { await Task.yield() }
    if !ended.isSet { servers.signIns.open() }
    await submit.value
  }

  @Test func theFormSaysWhatIsMissingOrWrong() async throws {
    let model = await openModel()
    let form = model.makeAddAccountForm()
    #expect(form.problems == [.emailMissing, .hostMissing, .passwordMissing])
    // Nothing entered yet is shown as a problem before a submit.
    #expect(form.visibleProblems.isEmpty)
    #expect(!form.canSubmit)

    form.emailAddress = "alice"
    #expect(form.visibleProblems == [.emailInvalid])
    form.emailAddress = "alice@@example.test"
    #expect(form.problems.contains(.emailInvalid))
    form.emailAddress = " alice@example.test "
    #expect(form.problems == [.hostMissing, .passwordMissing])

    // A known address needs no server, and asks for an app password.
    form.emailAddress = "alice@gmail.com"
    #expect(form.preset == .gmail)
    #expect(!form.needsServerDetails)
    #expect(form.passwordTitle == "App password")
    #expect(form.problems == [.passwordMissing])

    // Any other server: its name, a port, and encryption unless it is this computer.
    form.server = .other
    #expect(form.preset == nil)
    #expect(form.passwordTitle == "Password")
    form.host = "imap.example.test"
    form.port = 0
    form.usesTLS = false
    #expect(form.problems == [.portOutOfRange, .unencryptedNotLocal, .passwordMissing])
    form.host = "localhost"
    form.port = 1_143
    form.password = "secret"
    #expect(form.problems.isEmpty)
    #expect(form.canSubmit)

    // A submit with problems shows them all and stores nothing.
    form.password = ""
    await form.submit()
    #expect(form.state == .editing)
    #expect(form.visibleProblems == [.passwordMissing])
    #expect(model.accounts.isEmpty)
  }

  @Test func theFormBuildsTheAccountFromAPresetOrTheServerDetails() async throws {
    let model = await openModel()
    let form = model.makeAddAccountForm()
    form.emailAddress = "alice@icloud.com"
    form.username = "alice"
    form.password = "app-secret"
    var (account, secret) = form.makeAccount()
    #expect(account.providerKind == .iCloud)
    #expect(account.displayName == "alice@icloud.com")
    #expect(
      account.incoming
        == ServerSettings(host: "imap.mail.me.com", port: 993, security: .tls, username: "alice"))
    #expect(account.outgoing == ProviderPreset.iCloud.outgoing(username: "alice"))
    #expect(secret == .appPassword("app-secret"))

    form.server = .other
    form.displayName = "Work"
    form.host = "localhost"
    form.port = 1_143
    form.usesTLS = false
    form.username = ""
    (account, secret) = form.makeAccount()
    #expect(account.providerKind == .genericIMAP)
    #expect(account.displayName == "Work")
    #expect(
      account.incoming
        == ServerSettings(
          host: "localhost", port: 1_143, security: .none, username: "alice@icloud.com"))
    #expect(account.outgoing.host.isEmpty)
    #expect(secret == .password("app-secret"))
  }

  @Test func aRejectedPasswordStoresNeitherTheAccountNorTheSecret() async throws {
    servers.add("imap.gmail.com", password: "right")
    let model = await openModel()
    let form = model.makeAddAccountForm()
    form.emailAddress = "alice@gmail.com"
    form.password = "wrong"
    await form.submit()

    #expect(
      form.state
        == .failed(
          .passwordRejected(
            server: "imap.gmail.com:993", hint: ProviderPreset.gmail.signInHint)))
    #expect(model.accounts.isEmpty)
    #expect(servers.credentials.secrets.isEmpty)
    // The password stays for a correction, and a second try works.
    #expect(form.password == "wrong")
    form.password = "right"
    await form.submit()
    let account = try #require(model.accounts.first)
    #expect(form.state == .added(account))
    #expect(form.password.isEmpty)
    #expect(servers.credentials.secrets == [account.id: .appPassword("right")])
  }

  @Test func aServerThatCannotBeReachedStoresNothing() async throws {
    let server = servers.add("imap.example.test", password: "secret")
    server.failNext(
      .openSession, with: MailProviderError(.transient, "connection refused", sessionEnded: true))
    let model = await openModel()
    let form = imapForm(model)
    await form.submit()
    #expect(
      form.state
        == .failed(.unreachable(server: "imap.example.test:993", detail: "connection refused")))

    // No server at all at that name.
    form.host = "imap.nowhere.test"
    await form.submit()
    guard case .failed(.unreachable(let name, _)) = form.state else {
      Issue.record("unexpected state \(form.state)")
      return
    }
    #expect(name == "imap.nowhere.test:993")
    #expect(model.accounts.isEmpty)
    #expect(servers.credentials.secrets.isEmpty)
  }

  @Test func anAccountAlreadyAddedIsRefusedBeforeSigningIn() async throws {
    let server = servers.add("imap.example.test", password: "secret")
    let model = await openModel()
    await imapForm(model).submit()
    #expect(model.accounts.count == 1)
    let signIns = openSessions(server)

    // The address and the server name in any case, as the same user (user names may be case
    // sensitive, so they are compared as they are).
    let again = imapForm(model, email: "Alice@Example.test")
    again.host = "IMAP.example.test"
    again.username = "alice@example.test"
    await again.submit()
    #expect(
      again.state
        == .failed(.alreadyAdded(email: "Alice@Example.test", server: "IMAP.example.test"))
    )
    #expect(openSessions(server) == signIns)
    #expect(model.accounts.count == 1)
    #expect(servers.credentials.secrets.count == 1)

    // The same address as another user is another account.
    let other = imapForm(model)
    other.username = "alice-archive"
    await other.submit()
    #expect(model.accounts.count == 2)
  }

  @Test func theDefaultPortFollowsEncryptionUntilItIsSet() async throws {
    let model = await openModel()
    let form = imapForm(model)
    #expect(form.port == 993)
    form.usesTLS = false
    #expect(form.port == 143)
    form.usesTLS = true
    #expect(form.port == 993)
    form.port = 1_993
    form.usesTLS = false
    #expect(form.port == 1_993)
    form.host = "localhost"
    #expect(form.makeAccount().0.incoming.port == 1_993)
  }

  /// The first add is held at its sign-in while the second one is submitted: the second is
  /// refused without signing in, and one account and one secret are stored.
  @Test func theSameAccountSubmittedTwiceAtOnceIsAddedOnce() async throws {
    servers.add("imap.example.test", password: "secret")
    let model = await openModel()
    let one = imapForm(model)
    let two = imapForm(model)
    servers.signIns.close()
    let first = Task { await one.submit() }
    await servers.signIns.waitForArrivals(1)
    // Cancelled, as by the sheet's Cancel button; the sign-in goes on regardless.
    first.cancel()
    await submitWhileHeld(two)
    #expect(
      two.state == .failed(.beingAdded(email: "alice@example.test", server: "imap.example.test")))
    #expect(servers.signIns.arrivals == 1)
    servers.signIns.open()
    await first.value
    #expect(model.accounts.count <= 1)
    #expect(servers.credentials.secrets.count == model.accounts.count)
    // Once the first add has ended, the second is refused as an account already added, or
    // (when the cancel stopped the first) adds it.
    await two.submit()
    let account = try #require(model.accounts.first)
    #expect(model.accounts.count == 1)
    #expect(servers.credentials.secrets.count == 1)
    if one.state == .added(account) {
      #expect(
        two.state
          == .failed(.alreadyAdded(email: "alice@example.test", server: "imap.example.test")))
    } else {
      #expect(one.state == .failed(.cancelled))
      #expect(two.state == .added(account))
    }

    // Both at once without holding either: still one account, whichever order they run in.
    let other = Servers()
    other.add("imap.example.test", password: "secret")
    let fresh = AppModel(environment: other.environment())
    await fresh.open()
    let three = imapForm(fresh)
    let four = imapForm(fresh)
    async let submittedThree: Void = three.submit()
    async let submittedFour: Void = four.submit()
    _ = await (submittedThree, submittedFour)
    #expect(fresh.accounts.count == 1)
    #expect(other.credentials.secrets.count == 1)
    let added = [three.state, four.state].filter {
      if case .added = $0 { true } else { false }
    }
    #expect(added.count == 1)
  }

  @Test func differentAccountsSubmittedAtOnceAreBothAdded() async throws {
    servers.add("imap.example.test", password: "secret")
    let model = await openModel()
    let alice = imapForm(model)
    let bob = imapForm(model, email: "bob@example.test")
    servers.signIns.close()
    let first = Task { await alice.submit() }
    let second = Task { await bob.submit() }
    await servers.signIns.waitForArrivals(2)
    servers.signIns.open()
    await first.value
    await second.value
    #expect(
      Set(model.accounts.map(\.emailAddress)) == ["alice@example.test", "bob@example.test"])
    #expect(servers.credentials.secrets.count == 2)
  }

  /// A failed add, while a second one for the same account was refused, leaves the account
  /// free to be submitted again.
  @Test func afterAFailedAddTheSameAccountCanBeSubmittedAgain() async throws {
    servers.add("imap.example.test", password: "secret")
    let model = await openModel()
    let wrong = imapForm(model, password: "wrong")
    let right = imapForm(model)
    servers.signIns.close()
    let first = Task { await wrong.submit() }
    await servers.signIns.waitForArrivals(1)
    await submitWhileHeld(right)
    #expect(
      right.state
        == .failed(.beingAdded(email: "alice@example.test", server: "imap.example.test")))
    servers.signIns.open()
    await first.value
    #expect(
      wrong.state == .failed(.passwordRejected(server: "imap.example.test:993", hint: nil)))
    #expect(model.accounts.isEmpty)

    await right.submit()
    let account = try #require(model.accounts.first)
    #expect(right.state == .added(account))
    #expect(servers.credentials.secrets == [account.id: .password("secret")])
  }

  @Test func aCancelWhileStoringIsReportedAsCancelled() {
    #expect(AddAccountFailure(storing: CancellationError()) == .cancelled)
  }

  /// The sheet's Cancel arrives while the account is being stored: it is stored all the same,
  /// so it is listed, and the store is not shown as failed.
  @Test func aCancelOnceTheAccountIsBeingStoredStillListsIt() async throws {
    servers.add("imap.example.test", password: "secret")
    let model = await openModel()
    let form = imapForm(model)
    servers.credentials.writes.close()
    let submit = Task { await form.submit() }
    await servers.credentials.writes.waitForArrivals(1)
    submit.cancel()
    servers.credentials.writes.open()
    await submit.value

    #expect(model.storeState == .open)
    let account = try #require(model.accounts.first)
    #expect(model.accounts.count == 1)
    #expect(form.state == .added(account))
    #expect(servers.credentials.secrets == [account.id: .password("secret")])
  }

  @Test func aStoreThatMayNotBeOpenedSaysWhy() async throws {
    let model = await openModel(.unavailable(reason: "the app is not running sandboxed"))
    #expect(
      model.storeState
        == .failed("The local mail store could not be used: the app is not running sandboxed."))
    servers.add("imap.example.test", password: "secret")
    let form = imapForm(model)
    await form.submit()
    #expect(form.state == .failed(.store("the app is not running sandboxed")))
    #expect(servers.credentials.secrets.isEmpty)
  }

  @Test func twoAccountsAreAddedAndListedInOrder() async throws {
    servers.add("imap.gmail.com", password: "app")
    servers.add("imap.example.test", password: "secret")
    let model = await openModel()
    #expect(model.storeState == .open)
    #expect(model.accounts.isEmpty)

    let gmail = model.makeAddAccountForm()
    gmail.emailAddress = "alice@gmail.com"
    gmail.displayName = "Personal"
    gmail.password = "app"
    await gmail.submit()
    await imapForm(model, email: "alice@example.test").submit()

    #expect(model.accounts.map(\.emailAddress) == ["alice@gmail.com", "alice@example.test"])
    #expect(model.accounts.map(\.displayName) == ["Personal", "alice@example.test"])
    #expect(model.accounts.map(AppModel.providerTitle) == ["Gmail", "IMAP"])
    #expect(
      model.accounts.map(AppModel.serverLabel)
        == ["imap.gmail.com:993, TLS", "imap.example.test:993, TLS"])
    let secrets = servers.credentials.secrets
    #expect(secrets[model.accounts[0].id] == .appPassword("app"))
    #expect(secrets[model.accounts[1].id] == .password("secret"))
  }

  @Test func aSecretThatCannotBeStoredLeavesNoAccount() async throws {
    servers.add("imap.example.test", password: "secret")
    servers.credentials.failWrites(true)
    let model = await openModel()
    let form = imapForm(model)
    await form.submit()
    #expect(
      form.state
        == .failed(.credentialStore("the credential store failed: writes fail in this test")))
    #expect(model.accounts.isEmpty)
    servers.credentials.failWrites(false)
    await form.submit()
    #expect(model.accounts.count == 1)
  }

  @Test func theListSurvivesAReopenedStore() async throws {
    let directory = TemporaryDirectory()
    defer { directory.remove() }
    servers.add("imap.example.test", password: "secret")
    let first = await openModel(.directory(directory.url))
    await imapForm(first, email: "alice@example.test").submit()
    await imapForm(first, email: "bob@example.test").submit()
    #expect(first.accounts.count == 2)

    let reopened = await openModel(.directory(directory.url))
    #expect(reopened.storeState == .open)
    #expect(reopened.accounts == first.accounts)

    // Created owner-only.
    let file = directory.url.appendingPathComponent(MailAppEnvironment.databaseFileName)
    #expect(try permissions(atPath: directory.url.path) == 0o700)
    #expect(try permissions(atPath: file.path) == 0o600)
  }

  /// How the test proves it: the open starts from the main actor and reports, from the opening
  /// thread, that it has begun. It cannot finish while another connection holds a write
  /// transaction (the busy timeout outlasts the test), yet this test, on the main actor too,
  /// goes on: it could not if the open held the main actor. Only then is the other transaction
  /// ended, and the open completes.
  @Test func openingTheStoreLeavesTheMainActorFree() async throws {
    let directory = TemporaryDirectory()
    defer { directory.remove() }
    let file = directory.url.appendingPathComponent(MailAppEnvironment.databaseFileName)
    _ = try MailDatabase.open(at: file)
    let holder = try await WriteHolder(file)

    var environment = servers.environment(.directory(directory.url), syncing: true)
    let (began, beginning) = AsyncStream<Void>.makeStream()
    environment.busyTimeout = 600
    environment.willOpen = { beginning.yield() }
    let model = AppModel(environment: environment)
    let opening = Task { await model.open() }
    for await _ in began { break }
    MainActor.assertIsolated()
    #expect(model.storeState == .opening)

    // A second open waits for the same one.
    let second = Task { await model.open() }
    await holder.release()
    await opening.value
    await second.value
    #expect(model.storeState == .open)
    #expect(model.accounts.isEmpty)
    // Sync started once the store was open, and holds the data directory's lock.
    #expect(model.syncState == .running)
    #expect(throws: DataDirectoryLockError.self) {
      try DataDirectoryLock(directory: directory.url)
    }
    await model.stopSync()
  }

  @Test func aStoreThatCannotBeOpenedSaysSoAndOpensLater() async throws {
    let directory = TemporaryDirectory()
    defer { directory.remove() }
    // A file where the data directory should be.
    try FileManager.default.createDirectory(
      at: directory.url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: directory.url)
    let model = await openModel(.directory(directory.url))
    guard case .failed = model.storeState else {
      Issue.record("unexpected state \(model.storeState)")
      return
    }
    directory.remove()
    await model.open()
    #expect(model.storeState == .open)
  }
}
