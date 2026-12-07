import Foundation
import MailCredentials
import MailModel
import MailProviderTestSupport
import MailSync
import Testing

@testable import MailEngine
@testable import MailStore

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#elseif canImport(Musl)
  import Musl
#endif

/// One syncing engine per data directory (0024): a start takes the directory's lock, which
/// engines that only read do not need. Each engine here has a database connection of its own on
/// the directory's database file, as two processes would.
@Suite(.timeLimit(.minutes(1)))
struct SyncLockTests {
  /// Engines on one data directory, with one fake account on it.
  private struct Directory {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "MailEngineSyncLock-\(UUID().uuidString)", isDirectory: true)
    let credentials = InMemoryCredentialStore()
    let clock = ManualSyncClock()
    let accounts = FakeAccounts()
    let account = Account(
      displayName: "alice", emailAddress: "alice@example.test", providerKind: .genericIMAP,
      incoming: ServerSettings(
        host: "imap.example.test", port: 993, security: .tls, username: "alice"),
      outgoing: ServerSettings(
        host: "smtp.example.test", port: 465, security: .tls, username: "alice"))

    var database: URL { url.appendingPathComponent("mail.sqlite") }

    /// Stores the account (through an engine that is not started).
    func addAccount() async throws {
      let server = FakeMailServer()
      server.appendMessages(12, to: "INBOX")
      accounts.add(account.id, server: server, password: "pw")
      try await engine().addAccount(account, secret: .password("pw"))
    }

    /// A new engine on the directory, with a database connection of its own.
    func engine() throws -> MailEngine {
      MailEngine(
        database: try MailDatabase.open(at: database), credentialStore: credentials,
        providerFactory: accounts.factory(credentials), clock: clock, random: { 0 },
        policy: SyncPolicy(batchSize: 10), reportBug: { Issue.record("bug: \($0)") },
        bodiesDirectory: url)
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
  }

  private static func waitForPasses(_ engine: MailEngine, _ id: AccountID, _ count: Int) async {
    for await status in engine.statusUpdates()
    where (status.accounts[id]?.finishedPasses ?? 0) >= count { return }
  }

  @Test func aSecondEngineCannotStartWhileTheFirstSyncs() async throws {
    let directory = Directory()
    defer { directory.remove() }
    try await directory.addAccount()
    let first = try directory.engine()
    try await first.start()
    await Self.waitForPasses(first, directory.account.id, 1)

    let second = try directory.engine()
    await #expect(throws: DataDirectoryLockError.busy(directory: directory.url)) {
      try await second.start()
    }
    await #expect(throws: DataDirectoryLockError.busy(directory: directory.url)) {
      try await second.start(only: [directory.account.id])
    }
    // The second engine syncs nothing; the first goes on.
    #expect(await second.sync.accountIDs.isEmpty)
    await first.syncNow(directory.account.id)
    await Self.waitForPasses(first, directory.account.id, 2)
    await first.stop()
  }

  @Test func anEngineThatDoesNotSyncStillReadsWhileAnotherSyncs() async throws {
    let directory = Directory()
    defer { directory.remove() }
    try await directory.addAccount()
    let syncing = try directory.engine()
    try await syncing.start()
    await Self.waitForPasses(syncing, directory.account.id, 1)

    let reading = try directory.engine()
    #expect(try await reading.accounts() == [directory.account])
    let mailboxes = try await reading.database.mailboxes(of: directory.account.id)
    #expect(mailboxes.reduce(0) { $0 + $1.totalCount } == 12)
    _ = try await reading.bodyDownloadStatus(of: directory.account.id)
    // And fetches a body on demand.
    let inbox = try await reading.database.unifiedMessages(role: .inbox, limit: 1)
    let message = try #require(inbox.messages.first)
    _ = try await reading.body(of: message.id)
    await #expect(throws: DataDirectoryLockError.busy(directory: directory.url)) {
      try await reading.start()
    }
    await syncing.stop()
  }

  @Test func stoppingReleasesTheLockAndASecondEngineThenStarts() async throws {
    let directory = Directory()
    defer { directory.remove() }
    try await directory.addAccount()
    let first = try directory.engine()
    try await first.start()
    await first.stop()

    let second = try directory.engine()
    try await second.start()
    await Self.waitForPasses(second, directory.account.id, 1)
    // Now the first one is the second engine.
    await #expect(throws: DataDirectoryLockError.busy(directory: directory.url)) {
      try await first.start()
    }
    await second.stop()
    try await first.start()
    await first.stop()
  }

  /// An engine that goes away while it syncs releases the lock once its accounts have stopped.
  /// The test waits for the release itself: a thread blocks in `flock` on the lock file until
  /// the system hands the lock over (no polling, no clock).
  ///
  /// Before it goes away, its sync is asleep on the clock until the next pass. Stopping cancels
  /// that sleep, so once the lock is released nothing may be asleep on the clock any more: a
  /// sync that still ran would be (an engine whose deinit only dropped the lock fails here).
  @Test func anEngineThatGoesAwayWithoutStoppingReleasesTheLock() async throws {
    let directory = Directory()
    defer { directory.remove() }
    try await directory.addAccount()
    var first: MailEngine? = try directory.engine()
    weak let gone = first
    try await first?.start()
    if let first { await Self.waitForPasses(first, directory.account.id, 1) }
    let second = try directory.engine()
    await #expect(throws: DataDirectoryLockError.busy(directory: directory.url)) {
      try await second.start()
    }
    await directory.clock.waitForSleepers(1)

    first = nil
    #expect(gone == nil)
    await Self.waitUntilUnlocked(directory.url)
    // Released only after its sync stopped: nothing waits for a next pass, and nothing signs
    // in any more, however far the clock moves.
    #expect(directory.clock.sleeperDeadlines.isEmpty)
    let signIns = directory.accounts.signIns(directory.account.id)
    directory.clock.advance(by: .seconds(20 * 3_600))
    #expect(directory.accounts.signIns(directory.account.id) == signIns)

    try await second.start()
    await Self.waitForPasses(second, directory.account.id, 1)
    await second.stop()
  }

  @Test func enginesOnDifferentDataDirectoriesBothStart() async throws {
    let one = Directory()
    let other = Directory()
    defer {
      one.remove()
      other.remove()
    }
    try await one.addAccount()
    try await other.addAccount()
    let first = try one.engine()
    let second = try other.engine()
    try await first.start()
    try await second.start()
    await Self.waitForPasses(first, one.account.id, 1)
    await Self.waitForPasses(second, other.account.id, 1)
    await first.stop()
    await second.stop()
  }

  /// Returns once the lock file in `directory` can be locked, and leaves it unlocked: a thread
  /// of its own waits in `flock` until the holder releases it.
  private static func waitUntilUnlocked(_ directory: URL) async {
    let path = directory.appendingPathComponent(DataDirectoryLock.fileName).path
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      Thread {
        let descriptor = open(path, O_RDWR)
        if descriptor >= 0 {
          _ = flock(descriptor, LOCK_EX)
          close(descriptor)
        }
        continuation.resume()
      }.start()
    }
  }
}

/// Opening the store without blocking the caller's thread or actor, while another connection
/// (another process, say) holds a write transaction on the database file. No test sleeps: the
/// busy timeouts are either milliseconds or longer than the suite's time limit.
@Suite(.timeLimit(.minutes(1)))
struct BackgroundOpenTests {
  /// A busy timeout that outlasts the suite's time limit: an open that waits for it can only
  /// finish when the other connection's transaction ends.
  private static let longerThanTheTest: TimeInterval = 600

  /// How the test proves it: the open runs from the main actor, and `willOpen` reports, from
  /// the opening thread, that it has begun. While it cannot finish (the other connection holds
  /// its write transaction, and the busy timeout outlasts the test), this test, which runs on
  /// the main actor too, goes on: it could not if the open held the main actor. Only then is
  /// the other transaction ended, from the main actor, and the open completes.
  @MainActor
  @Test func openingInTheBackgroundLeavesTheCallingActorFree() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("mail.sqlite")
    _ = try MailDatabase.open(at: url)
    let holder = try await WriteHolder(url)

    let (began, beginning) = AsyncStream<Void>.makeStream()
    let opened = Flag()
    let opening = Task { @MainActor in
      let database = try await MailDatabase.openInBackground(
        at: url, busyTimeout: Self.longerThanTheTest, willOpen: { beginning.yield() })
      opened.set()
      return database
    }
    for await _ in began { break }
    // On the main actor, while the open is under way and cannot end.
    MainActor.assertIsolated()
    #expect(!opened.isSet)

    await holder.release()
    let database = try await opening.value
    #expect(opened.isSet)
    // The engine over it is made without blocking too, and reads.
    let credentials = InMemoryCredentialStore()
    let engine = MailEngine(
      database: database, credentialStore: credentials,
      providerFactory: FakeAccounts().factory(credentials))
    #expect(try await engine.accounts().isEmpty)
  }

  /// The open returns to its caller while the other transaction still runs: with a short busy
  /// timeout, as a failure that ``MailStore/MailDatabase/isBusy(_:)`` recognises.
  @MainActor
  @Test func openingInTheBackgroundReturnsBusyWhileAnotherConnectionWrites() async throws {
    let directory = temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("mail.sqlite")
    _ = try MailDatabase.open(at: url)
    let holder = try await WriteHolder(url)

    await #expect {
      _ = try await MailDatabase.openInBackground(at: url, busyTimeout: 0.02)
    } throws: { MailDatabase.isBusy($0) }

    await holder.release()
    let database = try await MailDatabase.openInBackground(at: url)
    #expect(try await database.accounts().isEmpty)
  }

  private func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(
      "MailEngineOpen-\(UUID().uuidString)", isDirectory: true)
  }
}

/// Another connection (as another process would hold it) inside a write transaction until
/// ``release()``, on the writer queue of a store of its own: that queue (GRDB's, not a thread of
/// the tasks' pool) waits while the transaction is held.
private final class WriteHolder: Sendable {
  private let finish = DispatchSemaphore(value: 0)
  private let ended: Task<Void, Never>

  init(_ url: URL) async throws {
    let other = try MailDatabase.open(at: url, busyTimeout: 60)
    let finish = finish
    let (began, beginning) = AsyncStream<Bool>.makeStream()
    ended = Task {
      let began = Flag()
      try? await other.writer.writeWithoutTransaction { db in
        // An empty write-ahead log, as after a checkpoint: opening the database then needs the
        // write lock too (GRDB writes to an empty log when it opens a pool).
        try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        try db.execute(sql: "BEGIN IMMEDIATE")
        began.set()
        beginning.yield(true)
        finish.wait()
        try db.execute(sql: "ROLLBACK")
      }
      if !began.isSet { beginning.yield(false) }
    }
    var result = false
    for await value in began {
      result = value
      break
    }
    try #require(result, "the other connection could not begin a write transaction")
  }

  /// Ends the other connection's transaction, and returns once it has ended.
  func release() async {
    finish.signal()
    await ended.value
  }
}
