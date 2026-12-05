import Foundation
import GRDB
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import MailSync
import Testing

@testable import MailAppModel

/// The app's window: sync, each account's mailboxes, the message list, and a new password for an
/// account whose password was rejected. On an in-memory store (unless the test needs a data
/// directory) and fake servers, with sync on a clock only the test moves.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct MailboxesAndMessagesTests {
  private let servers = Servers()

  /// An opened model on `store` that does not sync until the test starts it.
  private func openModel(
    _ store: MailAppEnvironment.StoreLocation = .inMemory, pageSize: Int = 100
  ) async -> AppModel {
    let model = AppModel(environment: servers.environment(store))
    model.messagePageSize = pageSize
    await model.open()
    return model
  }

  /// Adds an account through the form, as the user does.
  private func add(
    _ model: AppModel, _ email: String, at host: String, password: String = "secret"
  ) async throws -> Account {
    let form = model.makeAddAccountForm()
    form.emailAddress = email
    form.host = host
    form.password = password
    await form.submit()
    let added: Account? = if case .added(let account) = form.state { account } else { nil }
    return try #require(added, "not added: \(form.state)")
  }

  /// Returns once `account` finished `count` sync passes, failed ones included.
  private func passes(_ model: AppModel, _ account: AccountID, atLeast count: Int) async {
    await until { (model.syncStatus.accounts[account]?.finishedPasses ?? 0) >= count }
  }

  /// Lets the periodic sync of every account run (once a pass finished, its next one is due).
  private func nextPeriodicSync() {
    servers.clock.advance(by: SyncPolicy().periodicInterval)
  }

  /// The account's inbox, once it holds `count` messages in the store.
  private func inbox(_ model: AppModel, _ account: AccountID, holding count: Int) async throws
    -> MailboxItem
  {
    await until { model.mailboxes[account]?.first?.totalCount == count }
    return try #require(model.mailboxes[account]?.first)
  }

  /// Selects `mailbox` and returns its list once its first page is read.
  private func select(_ model: AppModel, _ mailbox: MailboxItem) async throws -> MessageList {
    model.selectMailbox(mailbox.id)
    let list = try #require(model.messageList)
    await until { !list.isLoading }
    return list
  }

  /// Reads the next page and returns once it is read.
  private func loadMore(_ list: MessageList) async {
    list.loadMore()
    await until { !list.isLoadingMore }
  }

  private func subjects(_ list: MessageList) -> [String] {
    list.messages.map { $0.header.subject ?? "" }
  }

  /// "Message `last`" down to "Message `first`".
  private func samples(_ last: Int, through first: Int) -> [String] {
    stride(from: last, through: first, by: -1).map { "Message \($0)" }
  }

  // MARK: Mailboxes

  @Test func twoAccountsShowTheirMailboxesApartWithUnreadCounts() async throws {
    let one = servers.add("imap.one.test", password: "secret")
    let uids = one.appendMessages(5, to: "INBOX")
    for uid in uids.prefix(2) { one.setFlags([.seen], uid: uid, in: "INBOX") }
    let two = servers.add("imap.two.test", password: "secret")
    two.addMailbox(FakeMailServer.mailbox("INBOX/Receipts"))
    two.addMailbox(FakeMailServer.mailbox("Work"))
    two.addMailbox(FakeMailServer.mailbox("Work/2026"))
    two.appendMessages(3, to: "INBOX")
    two.appendMessages(4, to: "Work/2026")

    let model = await openModel()
    let first = try await add(model, "alice@one.test", at: "imap.one.test")
    let second = try await add(model, "alice@two.test", at: "imap.two.test")
    #expect(model.mailboxes[first.id, default: []].isEmpty)
    await model.startSync()
    await passes(model, first.id, atLeast: 1)
    await passes(model, second.id, atLeast: 1)
    _ = try await inbox(model, first.id, holding: 5)
    _ = try await inbox(model, second.id, holding: 3)
    await until { model.mailboxes[second.id]?.contains { $0.totalCount == 4 } == true }

    let firstItems = try #require(model.mailboxes[first.id])
    let secondItems = try #require(model.mailboxes[second.id])
    // Each account's mailboxes are its own, under it.
    #expect(firstItems.allSatisfy { $0.accountID == first.id })
    #expect(secondItems.allSatisfy { $0.accountID == second.id })
    #expect(Set(firstItems.map(\.id)).isDisjoint(with: secondItems.map(\.id)))
    // The inbox (and what is inside it) first, then the others by path, nested by depth.
    #expect(
      firstItems.map(\.name) == ["Inbox", "Archive", "Drafts", "Junk", "Sent", "Trash"])
    #expect(
      secondItems.map(\.name) == [
        "Inbox", "Receipts", "Archive", "Drafts", "Junk", "Sent", "Trash", "Work", "2026",
      ])
    #expect(secondItems.map(\.depth) == [0, 1, 0, 0, 0, 0, 0, 0, 1])
    #expect(firstItems[0].role == .inbox)
    #expect(firstItems[0].unreadCount == 3)
    #expect(firstItems[0].totalCount == 5)
    #expect(secondItems[0].unreadCount == 3)
    #expect(secondItems.last?.unreadCount == 4)
    #expect(firstItems.dropFirst().allSatisfy { $0.totalCount == 0 && $0.unreadCount == 0 })

    // Reading a message on the server lowers the count at the next sync.
    one.setFlags([.seen], uid: uids[4], in: "INBOX")
    nextPeriodicSync()
    await until { model.mailboxes[first.id]?.first?.unreadCount == 2 }

    // A mailbox of the second account shows that account's messages only.
    let list = try await select(model, secondItems[0])
    #expect(subjects(list) == samples(3, through: 1))
    #expect(list.messages.allSatisfy { $0.mailboxID == secondItems[0].id })
    await model.stopSync()
  }

  // MARK: The message list

  @Test func theListReadsAPageAtATimeNewestFirst() async throws {
    let server = servers.add("imap.example.test", password: "secret")
    server.appendMessages(250, to: "INBOX")
    let model = await openModel(pageSize: 100)
    let account = try await add(model, "alice@example.test", at: "imap.example.test")
    await model.startSync()
    await passes(model, account.id, atLeast: 1)
    let list = try await select(model, try await inbox(model, account.id, holding: 250))

    #expect(subjects(list) == samples(250, through: 151))
    #expect(list.hasMore)
    await loadMore(list)
    #expect(subjects(list) == samples(250, through: 51))
    #expect(list.hasMore)
    await loadMore(list)
    #expect(subjects(list) == samples(250, through: 1))
    #expect(!list.hasMore)
    // At the end, asking for more reads nothing.
    list.loadMore()
    #expect(!list.isLoadingMore)
    #expect(list.messages.count == 250)
    await model.stopSync()
  }

  @Test func newMailAppearsAtTheTopWithoutMovingTheSelection() async throws {
    let server = servers.add("imap.example.test", password: "secret")
    server.appendMessages(250, to: "INBOX")
    let model = await openModel(pageSize: 100)
    let account = try await add(model, "alice@example.test", at: "imap.example.test")
    await model.startSync()
    await passes(model, account.id, atLeast: 1)
    let list = try await select(model, try await inbox(model, account.id, holding: 250))
    await loadMore(list)
    let before = list.messages
    #expect(before.count == 200)
    // A message of the second page, and one right at the first page's end.
    let selected = before[150].id
    list.selection = selected

    for index in 251...253 { server.append(FakeMailServer.sampleHeader(index), to: "INBOX") }
    nextPeriodicSync()
    await until { model.messageList?.messages.first?.header.subject == "Message 253" }

    // The new messages are on top; every message loaded before is still there, in the same
    // order, once, and the selection is the same message.
    #expect(subjects(list) == samples(253, through: 51))
    #expect(Array(list.messages.dropFirst(3)) == before)
    #expect(list.selection == selected)
    #expect(list.messages[153].id == selected)
    #expect(model.messageList === list)
    #expect(list.hasMore)

    // The rest still follows without gap or repetition.
    await loadMore(list)
    #expect(subjects(list) == samples(253, through: 1))
    #expect(!list.hasMore)
    #expect(list.selection == selected)
    await model.stopSync()
  }

  /// A header received `seconds` after the sample headers' base date (Message `i` is at
  /// `i * 60`).
  private func header(_ subject: String, at seconds: Double) -> MessageHeader {
    var header = FakeMailServer.sampleHeader(1)
    header.subject = subject
    header.messageIDHeader = "<\(subject.replacingOccurrences(of: " ", with: "-"))@example.test>"
    header.receivedDate = Date(timeIntervalSince1970: 1_780_000_000 + seconds)
    return header
  }

  @Test func aFirstPageOpenAtTheMailboxsEndKeepsItsRowsWhenNewMailFillsIt() async throws {
    let server = servers.add("imap.example.test", password: "secret")
    server.appendMessages(5, to: "INBOX")
    let model = await openModel(pageSize: 5)
    let account = try await add(model, "alice@example.test", at: "imap.example.test")
    await model.startSync()
    await passes(model, account.id, atLeast: 1)
    let list = try await select(model, try await inbox(model, account.id, holding: 5))
    #expect(subjects(list) == samples(5, through: 1))
    #expect(!list.hasMore)
    let oldest = try #require(list.messages.last?.id)
    list.selection = oldest

    for index in 6...7 { server.append(FakeMailServer.sampleHeader(index), to: "INBOX") }
    nextPeriodicSync()
    await until { model.messageList?.messages.first?.header.subject == "Message 7" }

    #expect(subjects(list) == samples(7, through: 1))
    #expect(list.selection == oldest)
    #expect(list.messages.last?.id == oldest)
    #expect(!list.hasMore)
    // Asking for more finds nothing older.
    list.loadMore()
    #expect(!list.isLoadingMore)
    #expect(list.messages.count == 7)
    await model.stopSync()
  }

  @Test func newMailOnAFirstPageThatHasOlderMessagesKeepsMoreAndTheNextPageThenLoads()
    async throws
  {
    let server = servers.add("imap.example.test", password: "secret")
    server.appendMessages(8, to: "INBOX")
    let model = await openModel(pageSize: 5)
    let account = try await add(model, "alice@example.test", at: "imap.example.test")
    await model.startSync()
    await passes(model, account.id, atLeast: 1)
    let list = try await select(model, try await inbox(model, account.id, holding: 8))
    #expect(subjects(list) == samples(8, through: 4))
    #expect(list.hasMore)

    // The first page grows for the new message: its query now asks for more rows than its
    // range and the older messages hold.
    server.append(FakeMailServer.sampleHeader(9), to: "INBOX")
    nextPeriodicSync()
    await until { model.messageList?.messages.first?.header.subject == "Message 9" }

    #expect(subjects(list) == samples(9, through: 4))
    #expect(list.hasMore)
    await loadMore(list)
    #expect(subjects(list) == samples(9, through: 1))
    #expect(!list.hasMore)
    await model.stopSync()
  }

  @Test func anOlderMessageStoredAfterAllWereLoadedCanBeReached() async throws {
    let server = servers.add("imap.example.test", password: "secret")
    server.appendMessages(5, to: "INBOX")
    let model = await openModel(pageSize: 5)
    let account = try await add(model, "alice@example.test", at: "imap.example.test")
    await model.startSync()
    await passes(model, account.id, atLeast: 1)
    let list = try await select(model, try await inbox(model, account.id, holding: 5))

    // New mail grows the first page to the whole mailbox, with room to spare in its query.
    var newest: UInt32 = 0
    for index in 6...17 { newest = server.append(FakeMailServer.sampleHeader(index), to: "INBOX") }
    nextPeriodicSync()
    await until { model.messageList?.messages.count == 17 }
    #expect(subjects(list) == samples(17, through: 1))
    #expect(!list.hasMore)

    // A message older than all of them is stored (another client moved it here).
    await passes(model, account.id, atLeast: 2)
    server.append(header("Older", at: 30), to: "INBOX")
    nextPeriodicSync()
    _ = try await inbox(model, account.id, holding: 18)
    // A later write that the list shows: by then it has read the store with the older message.
    await passes(model, account.id, atLeast: 3)
    server.setFlags([.seen], uid: newest, in: "INBOX")
    nextPeriodicSync()
    await until { model.messageList?.messages.first.map { !MessageList.isUnread($0) } == true }

    #expect(subjects(list) == samples(17, through: 1))
    #expect(list.hasMore)
    await loadMore(list)
    #expect(subjects(list) == samples(17, through: 1) + ["Older"])
    #expect(!list.hasMore)
    await model.stopSync()
  }

  @Test func aLastPageOpenAtTheMailboxsEndKeepsItsRowsWhenMailSortsAmongThem() async throws {
    let server = servers.add("imap.example.test", password: "secret")
    server.appendMessages(8, to: "INBOX")
    let model = await openModel(pageSize: 5)
    let account = try await add(model, "alice@example.test", at: "imap.example.test")
    await model.startSync()
    await passes(model, account.id, atLeast: 1)
    let list = try await select(model, try await inbox(model, account.id, holding: 8))
    await loadMore(list)
    #expect(subjects(list) == samples(8, through: 1))
    #expect(!list.hasMore)
    let oldest = try #require(list.messages.last?.id)
    list.selection = oldest

    // Mail dated between Message 2 and Message 3 (another client moved it here): the second
    // page, still open at the mailbox's end, now holds more than a page.
    for index in 1...3 {
      server.append(header("Between \(index)", at: 120 + Double(index) * 10), to: "INBOX")
    }
    nextPeriodicSync()
    await until {
      model.messageList?.messages.contains { $0.header.subject == "Between 1" } == true
    }

    #expect(
      subjects(list)
        == samples(8, through: 3) + ["Between 3", "Between 2", "Between 1"]
        + samples(2, through: 1))
    #expect(list.selection == oldest)
    #expect(list.messages.last?.id == oldest)
    #expect(!list.hasMore)
    await model.stopSync()
  }

  @Test func aListThatCouldNotBeReadIsReadAgain() async throws {
    let directory = TemporaryDirectory()
    defer { directory.remove() }
    let server = servers.add("imap.example.test", password: "secret")
    server.appendMessages(3, to: "INBOX")
    let model = await openModel(.directory(directory.url))
    let account = try await add(model, "alice@example.test", at: "imap.example.test")
    await model.startSync()
    await passes(model, account.id, atLeast: 1)
    let inbox = try await inbox(model, account.id, holding: 3)
    await model.stopSync()

    // Another connection takes the messages' table away, so reading the list fails.
    let file = directory.url.appendingPathComponent(MailAppEnvironment.databaseFileName)
    let other = try DatabaseQueue(path: file.path)
    try await other.write { try $0.execute(sql: "ALTER TABLE message RENAME TO message_away") }
    let list = try await select(model, inbox)
    let failure = try #require(list.failure)
    #expect(failure.hasPrefix("The messages could not be read."))
    #expect(list.messages.isEmpty)
    // Asking for more does nothing while it failed.
    list.loadMore()
    #expect(!list.isLoadingMore)

    try await other.write { try $0.execute(sql: "ALTER TABLE message_away RENAME TO message") }
    list.retry()
    #expect(list.failure == nil)
    #expect(list.isLoading)
    await until { !list.isLoading }
    #expect(list.failure == nil)
    #expect(subjects(list) == samples(3, through: 1))
    #expect(model.messageList === list)
  }

  @Test func theSelectionSurvivesUpdatesOfTheListAndTheMailboxes() async throws {
    let server = servers.add("imap.example.test", password: "secret")
    let uids = server.appendMessages(30, to: "INBOX")
    let model = await openModel()
    let account = try await add(model, "alice@example.test", at: "imap.example.test")
    await model.startSync()
    await passes(model, account.id, atLeast: 1)
    let inbox = try await inbox(model, account.id, holding: 30)
    #expect(inbox.unreadCount == 30)
    let list = try await select(model, inbox)
    let selected = list.messages[5].id
    list.selection = selected

    // Another client reads the selected message and another one, and new mail arrives: the
    // mailbox's counts and the list change.
    server.setFlags([.seen], uid: uids[24], in: "INBOX")
    server.setFlags([.seen], uid: uids[3], in: "INBOX")
    server.append(FakeMailServer.sampleHeader(31), to: "INBOX")
    nextPeriodicSync()
    await until {
      model.mailboxes[account.id]?.first?.unreadCount == 29
        && model.messageList?.messages.count == 31
        && model.messageList?.messages.contains { $0.id == selected && !MessageList.isUnread($0) }
          == true
    }

    #expect(model.selectedMailboxID == inbox.id)
    #expect(model.messageList === list)
    #expect(list.selection == selected)
    #expect(list.messages[6].id == selected)
    #expect(subjects(list) == samples(31, through: 1))

    // Selecting the selected mailbox again keeps the list; another mailbox has its own.
    model.selectMailbox(inbox.id)
    #expect(model.messageList === list)
    let sent = try #require(model.mailboxes[account.id]?.first { $0.role == .sent })
    let sentList = try await select(model, sent)
    #expect(sentList.messages.isEmpty)
    #expect(sentList.selection == nil)
    await model.stopSync()
  }

  @Test func aMailboxDeletedOnTheServerIsNoLongerSelected() async throws {
    let server = servers.add("imap.example.test", password: "secret")
    server.addMailbox(FakeMailServer.mailbox("Old"))
    server.appendMessages(2, to: "Old")
    let model = await openModel()
    let account = try await add(model, "alice@example.test", at: "imap.example.test")
    await model.startSync()
    await passes(model, account.id, atLeast: 1)
    await until { model.mailboxes[account.id]?.contains { $0.totalCount == 2 } == true }
    let old = try #require(model.mailboxes[account.id]?.first { $0.name == "Old" })
    _ = try await select(model, old)

    server.deleteMailbox("Old")
    nextPeriodicSync()
    await until { model.selectedMailboxID == nil }
    #expect(model.messageList == nil)
    #expect(model.mailboxes[account.id]?.contains { $0.name == "Old" } == false)
    await model.stopSync()
  }

  // MARK: Sync status

  @Test func theSyncStatusOfEachAccountIsShown() async throws {
    let server = servers.add("imap.example.test", password: "secret")
    server.appendMessages(3, to: "INBOX")
    let model = await openModel()
    let account = try await add(model, "alice@example.test", at: "imap.example.test")
    #expect(model.syncState == .notStarted)
    #expect(model.syncSummary(of: account.id).state == .notSyncing)
    #expect(model.syncSummary(of: account.id).text == "Not syncing")

    // Held at signing in: checking for mail.
    servers.signIns.close()
    await model.startSync()
    #expect(model.syncState == .running)
    await until { model.syncSummary(of: account.id).state == .syncing(completed: 0, total: 0) }
    #expect(model.syncSummary(of: account.id).text == "Checking for mail…")
    servers.signIns.open()
    await until { model.syncSummary(of: account.id).state == .upToDate }
    #expect(model.syncSummary(of: account.id).text == "Up to date")
    #expect(model.syncSummary(of: account.id).lastSync == servers.clock.now)

    // The server cannot be reached: sync tries again later, and says so.
    server.failNext(
      .openSession, with: MailProviderError(.transient, "connection refused", sessionEnded: true))
    nextPeriodicSync()
    await until {
      if case .retrying = model.syncSummary(of: account.id).state { true } else { false }
    }
    let retrying = model.syncSummary(of: account.id)
    #expect(retrying.text == "Could not sync; trying again soon")
    #expect(retrying.issue != nil)
    #expect(!retrying.needsPassword)
    servers.clock.advance(by: SyncPolicy().retryMaximumDelay)
    await passes(model, account.id, atLeast: 3)
    #expect(model.syncSummary(of: account.id).state == .upToDate)

    await model.stopSync()
    #expect(model.syncState == .notStarted)
    #expect(model.syncSummary(of: account.id).state == .notSyncing)
  }

  @Test func aBusyDataDirectoryIsReportedAndNothingSyncs() async throws {
    let directory = TemporaryDirectory()
    defer { directory.remove() }
    let server = servers.add("imap.example.test", password: "secret")
    server.appendMessages(3, to: "INBOX")
    let adding = await openModel(.directory(directory.url))
    let account = try await add(adding, "alice@example.test", at: "imap.example.test")
    let signInsBefore = servers.signIns.arrivals

    // Another process syncs the data directory.
    let lock = try DataDirectoryLock(directory: directory.url)
    let model = AppModel(environment: servers.environment(.directory(directory.url), syncing: true))
    await model.open()
    #expect(model.storeState == .open)
    #expect(model.accounts == [account])
    guard case .busy(let message) = model.syncState else {
      Issue.record("unexpected sync state \(model.syncState)")
      return
    }
    #expect(
      message
        == "Another copy of the app, or another program, is syncing this mail store, so this "
        + "window does not sync. It shows the mail stored so far, and tries again every 30 "
        + "seconds.")
    #expect(model.syncSummary(of: account.id).state == .notSyncing)
    // Nothing signed in; sync is tried again on the clock.
    #expect(servers.signIns.arrivals == signInsBefore)
    let retry = servers.clock.now.addingTimeInterval(AppModel.busyRetryInterval)
    await servers.clock.waitForSleepers(1)
    #expect(servers.clock.sleeperDeadlines == [retry])

    // Trying again while the other process syncs changes nothing, and so does the retry.
    await model.startSync()
    #expect(model.syncState == .busy(message))
    #expect(servers.signIns.arrivals == signInsBefore)
    await servers.clock.waitForSleepers(1)
    #expect(servers.clock.sleeperDeadlines == [retry])
    servers.clock.advance(to: retry)
    await servers.clock.waitForSleepers(1)
    #expect(model.syncState == .busy(message))
    #expect(servers.signIns.arrivals == signInsBefore)

    // Once it stopped, the next retry starts sync.
    lock.release()
    servers.clock.advance(by: .seconds(AppModel.busyRetryInterval))
    await until { model.syncState == .running }
    await passes(model, account.id, atLeast: 1)
    _ = try await inbox(model, account.id, holding: 3)
    await model.stopSync()
  }

  /// A busy data directory that is stopped, or started by hand, is no longer retried.
  @Test func aStoppedOrStartedSyncIsNotRetried() async throws {
    let directory = TemporaryDirectory()
    defer { directory.remove() }
    let lock = try DataDirectoryLock(directory: directory.url)
    let model = AppModel(environment: servers.environment(.directory(directory.url), syncing: true))
    await model.open()
    guard case .busy = model.syncState else {
      Issue.record("unexpected sync state \(model.syncState)")
      return
    }
    await servers.clock.waitForSleepers(1)
    lock.release()
    await model.startSync()
    #expect(model.syncState == .running)
    await model.stopSync()
    // The retry ended with the start: moving the clock starts nothing.
    servers.clock.advance(by: .seconds(AppModel.busyRetryInterval))
    #expect(model.syncState == .notStarted)
  }

  /// Stopping the model while it waits to retry a busy data directory ends the retry; a start
  /// that finds the directory busy again waits for a retry of its own.
  @Test func stoppingWhileBusyEndsTheRetryAndABusyStartSchedulesAnother() async throws {
    let directory = TemporaryDirectory()
    defer { directory.remove() }
    let lock = try DataDirectoryLock(directory: directory.url)
    let model = AppModel(environment: servers.environment(.directory(directory.url), syncing: true))
    await model.open()
    guard case .busy(let message) = model.syncState else {
      Issue.record("unexpected sync state \(model.syncState)")
      return
    }
    await servers.clock.waitForSleepers(1)
    #expect(
      servers.clock.sleeperDeadlines
        == [servers.clock.now.addingTimeInterval(AppModel.busyRetryInterval)])

    // Stopped while it waits: the retry no longer sleeps on the clock, so moving the clock,
    // even once the other process let go, starts nothing.
    await model.stopSync()
    #expect(servers.clock.sleeperDeadlines.isEmpty)
    lock.release()
    servers.clock.advance(by: .seconds(AppModel.busyRetryInterval))
    #expect(servers.clock.sleeperDeadlines.isEmpty)
    #expect(model.syncState == .busy(message))

    // Busy again at the next start: another retry waits on the clock, and starts sync once the
    // other process let go.
    let again = try DataDirectoryLock(directory: directory.url)
    await model.startSync()
    #expect(model.syncState == .busy(message))
    await servers.clock.waitForSleepers(1)
    let retry = servers.clock.now.addingTimeInterval(AppModel.busyRetryInterval)
    #expect(servers.clock.sleeperDeadlines == [retry])
    again.release()
    servers.clock.advance(to: retry)
    await until { model.syncState == .running }
    await model.stopSync()
  }

  // MARK: A new password

  @Test func aRejectedPasswordIsShownAndAReplacedPasswordClearsIt() async throws {
    let server = servers.add("imap.example.test", password: "secret")
    server.appendMessages(2, to: "INBOX")
    let model = await openModel()
    let account = try await add(model, "alice@example.test", at: "imap.example.test")
    await model.startSync()
    await passes(model, account.id, atLeast: 1)

    // The password was changed elsewhere.
    servers.setPassword("changed", at: "imap.example.test")
    nextPeriodicSync()
    await until { model.syncSummary(of: account.id).needsPassword }
    let attention = model.syncSummary(of: account.id)
    #expect(attention.state == .needsAttention)
    #expect(attention.text == "The server rejected the password.")

    // A wrong new password is refused by the server and not stored.
    let form = model.makePasswordForm(for: account)
    #expect(form.passwordTitle == "Password")
    #expect(!form.canSubmit)
    form.password = "wrong"
    let signInsBefore = servers.signIns.arrivals
    await form.submit()
    #expect(form.state == .failed(.passwordRejected(server: "imap.example.test:993", hint: nil)))
    #expect(servers.signIns.arrivals == signInsBefore + 1)
    #expect(servers.credentials.secrets == [account.id: .password("secret")])
    #expect(model.syncSummary(of: account.id).needsPassword)

    // The right one is checked, stored, and the account syncs again at once.
    server.append(FakeMailServer.sampleHeader(3), to: "INBOX")
    form.password = "changed"
    await form.submit()
    #expect(form.state == .updated)
    #expect(form.password.isEmpty)
    #expect(servers.credentials.secrets == [account.id: .password("changed")])
    await until { model.syncSummary(of: account.id).state == .upToDate }
    #expect(!model.syncSummary(of: account.id).needsPassword)
    _ = try await inbox(model, account.id, holding: 3)
    await model.stopSync()
  }

  // MARK: Opening

  /// The window's task is cancelled when the window closes, perhaps while the store opens or
  /// sync starts: the open goes on all the same, and nothing is shown as failed.
  @Test func anOpenWhoseCallerIsCancelledStillOpensAndStartsSync() async throws {
    let server = servers.add("imap.example.test", password: "secret")
    server.appendMessages(2, to: "INBOX")
    let model = AppModel(environment: servers.environment(syncing: true))
    let closed = Task { await model.open() }
    closed.cancel()
    await closed.value
    #expect(model.storeState == .open)
    #expect(model.syncState == .running)

    // Once an account is stored and sync was stopped, a cancelled open starts it again.
    let account = try await add(model, "alice@example.test", at: "imap.example.test")
    await model.stopSync()
    #expect(model.syncState == .notStarted)
    let closedAgain = Task { await model.open() }
    closedAgain.cancel()
    await closedAgain.value
    #expect(model.storeState == .open)
    #expect(model.syncState == .running)
    await passes(model, account.id, atLeast: 1)
    _ = try await inbox(model, account.id, holding: 2)
    await model.stopSync()
  }

  /// The open itself is proven not to hold the main actor by
  /// `AddAccountTests.openingTheStoreLeavesTheMainActorFree`; this one shows that a model that
  /// syncs opens and starts the same way, and that what it reads comes in afterwards.
  @Test func openingStartsSyncAndShowsWhatItStores() async throws {
    let directory = TemporaryDirectory()
    defer { directory.remove() }
    let server = servers.add("imap.example.test", password: "secret")
    server.appendMessages(4, to: "INBOX")
    let adding = await openModel(.directory(directory.url))
    let account = try await add(adding, "alice@example.test", at: "imap.example.test")

    let model = AppModel(environment: servers.environment(.directory(directory.url), syncing: true))
    #expect(model.storeState == .closed)
    await model.open()
    #expect(model.storeState == .open)
    #expect(model.syncState == .running)
    // A second open changes nothing.
    await model.open()
    #expect(model.syncState == .running)
    await passes(model, account.id, atLeast: 1)
    let list = try await select(model, try await inbox(model, account.id, holding: 4))
    #expect(subjects(list) == samples(4, through: 1))
    await model.stopSync()
  }
}
