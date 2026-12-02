import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import Synchronization
import Testing

@testable import MailSync

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// Files and records agree under every interruption, and every way a message, mailbox or
/// account goes away deletes its body files.
@Suite(.timeLimit(.minutes(1)))
struct BodyConsistencyTests {
  /// A server with three recent messages, the newest with a body of three chunks.
  private func server(now: Date) -> FakeMailServer {
    let server = FakeMailServer()
    server.appendBody(1, received: now - 3 * day)
    server.appendBody(2, received: now - 2 * day)
    server.appendBody(3, received: now - day, size: 40_000)
    return server
  }

  // MARK: Interruptions

  /// The connection drops in the middle of a body: nothing of it is left, the pass is not
  /// affected, and the download tries again after the retry delay, on a new session.
  @Test func aConnectionDroppedMidBodyLeavesNothingAndTheRetryCompletes() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now)
    server.failNext(.fetchBody, with: transient(), afterElements: 1)
    let account = try await addAccount(harness, "alice", server: server)
    await harness.engine.start()
    let first = await harness.waitUntil {
      $0.accounts[account.id]?.finishedPasses == 1
        && $0.accounts[account.id]?.bodies.isDownloading == false
        && server.bodyFetches.count == 1
    }
    #expect(first.accounts[account.id]?.activity == .idle)
    let afterFailure = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(afterFailure.isEmpty)
    #expect(server.sessionCount == 1)

    await harness.clock.waitForSleepers(1)
    #expect(harness.clock.sleeperDeadlines == [harness.clock.now + 5])
    harness.clock.advance(by: .seconds(5))
    let done = await harness.waitForBodies(account, runs: 1)
    #expect(done.finishedPasses == 1)
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [1, 2, 3])
    #expect(server.sessionCount == 2)
    await harness.engine.stop()
  }

  @Test func aStopMidBodyLeavesNothingAndTheNextStartCompletes() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now)
    server.hangNext(.fetchBody, afterElements: 1)
    let account = try await addAccount(harness, "alice", server: server)
    await harness.engine.start()
    await server.waitForHangingCalls(1)
    #expect(folder.temporaryFiles.count == 1)
    await harness.engine.stop()
    let stopped = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(stopped.isEmpty)

    await harness.engine.start()
    await harness.waitUntil { $0.accounts[account.id]?.bodies.downloadedCount == 3 }
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [1, 2, 3])
    await harness.engine.stop()
  }

  /// The process dies at each step of writing the first body: a new engine on the same store
  /// and directory reconciles (deleting what the dead one left) and ends complete.
  @Test(arguments: BodyStore.WritePoint.allCases)
  func aCrashAtAnyStepOfAWriteIsRepairedByTheNextEngine(_ point: BodyStore.WritePoint)
    async throws
  {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let database = try MailDatabase.inMemory()
    let first = try Harness(database: database, bodiesDirectory: folder.url)
    let server = server(now: first.clock.now)
    let account = try await addAccount(first, "alice", server: server)
    let store = try #require(await first.engine.bodyStore)
    let crashed = Flag()
    store.setTestHook { at, _ in
      if at == point && !crashed.isSet {
        crashed.set()
        throw SimulatedCrash()
      }
    }
    await #expect(throws: SimulatedCrash.self) { try await first.syncOnce(account) }
    // What the dead process left: a temporary file, a final file the store does not record,
    // or a complete body.
    let recorded = try await expectBodiesConsistentIgnoringFiles(database, account)
    switch point {
    case .temporaryCreated, .writing, .beforeFlush, .beforeRename:
      #expect(folder.temporaryFiles.count == 1)
      #expect(recorded.isEmpty)
    case .afterRename:
      #expect(folder.temporaryFiles.isEmpty)
      #expect(folder.files.count == 1)
      #expect(recorded.isEmpty)
    case .afterRecord:
      #expect(folder.files.count == 1)
      #expect(recorded == [3])
    }

    let second = try Harness(database: database, bodiesDirectory: folder.url)
    try await addAccount(second, "alice", server: server, id: account.id)
    try await second.syncOnce(account)
    let downloaded = try await expectBodiesConsistent(database, account, server, folder)
    #expect(downloaded["INBOX"] == [1, 2, 3])
    // Fetched again unless the crash came before the fetch or after the body was recorded.
    let fetchedAgain = point != .temporaryCreated && point != .afterRecord
    #expect(server.bodyFetchCount(uid: 3) == (fetchedAgain ? 2 : 1))
  }

  /// The device is full at each step of a write: nothing of the body is left (no temporary
  /// file, no final file, no record), the failure is reported as "out of space", and the next
  /// pass completes.
  @Test(arguments: BodyStore.WritePoint.allCases.filter { $0 != .afterRecord })
  func aFullDeviceAtAnyStepLeavesNothingAndIsReported(_ point: BodyStore.WritePoint)
    async throws
  {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now)
    let account = try await addAccount(harness, "alice", server: server)
    let store = try #require(await harness.engine.bodyStore)
    let failed = Flag()
    store.setTestHook { at, _ in
      if at == point && !failed.isSet {
        failed.set()
        throw BodyFileError("writing a body file", ENOSPC)
      }
    }
    await #expect(throws: BodyFileError("writing a body file", ENOSPC)) {
      try await harness.syncOnce(account)
    }
    #expect(folder.files.isEmpty)
    #expect(try await expectBodiesConsistentIgnoringFiles(harness.database, account).isEmpty)
    let issue = harness.engine.status.accounts[account.id]?.bodies.storageIssue
    #expect(issue?.kind == .outOfSpace)
    #expect(issue?.detail?.contains("/") == false, "no path")

    try await harness.syncOnce(account)
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [1, 2, 3])
    #expect(harness.engine.status.accounts[account.id]?.bodies.storageIssue == nil)
  }

  /// A body file deleted or damaged behind the store's back is downloaded again; a stray file
  /// named as the store names bodies is deleted; anything else is left alone.
  @Test func reconciliationRepairsMissingDamagedAndStrayFiles() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let database = try MailDatabase.inMemory()
    let first = try Harness(database: database, bodiesDirectory: folder.url)
    let server = server(now: first.clock.now)
    let account = try await addAccount(first, "alice", server: server)
    try await first.syncOnce(account)
    let one = try await messageID(database, account.id, 1)
    let two = try await messageID(database, account.id, 2)
    try FileManager.default.removeItem(at: folder.file(account.id, one))
    try Data("damaged".utf8).write(to: folder.file(account.id, two))
    let stray = folder.accountFolder(account.id).appendingPathComponent("999.eml")
    try Data("stray".utf8).write(to: stray)
    let notOurs = folder.accountFolder(account.id).appendingPathComponent("notes.txt")
    try Data("someone's".utf8).write(to: notOurs)

    let second = try Harness(database: database, bodiesDirectory: folder.url)
    try await addAccount(second, "alice", server: server, id: account.id)
    try await second.syncOnce(account)
    #expect(!FileManager.default.fileExists(atPath: stray.path))
    #expect(try Data(contentsOf: notOurs) == Data("someone's".utf8))
    try FileManager.default.removeItem(at: notOurs)
    let downloaded = try await expectBodiesConsistent(database, account, server, folder)
    #expect(downloaded["INBOX"] == [1, 2, 3])
    #expect(server.bodyFetchCount(uid: 1) == 2)
    #expect(server.bodyFetchCount(uid: 2) == 2)
    #expect(server.bodyFetchCount(uid: 3) == 1)
  }

  // MARK: Messages, mailboxes and accounts going away

  @Test func anExpungedMessagesBodyIsDeleted() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now)
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)
    let gone = try await messageID(harness.database, account.id, 2)
    #expect(FileManager.default.fileExists(atPath: folder.file(account.id, gone).path))

    server.remove([2...2], from: "INBOX")
    try await harness.syncOnce(account)
    #expect(!FileManager.default.fileExists(atPath: folder.file(account.id, gone).path))
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [1, 3])
  }

  @Test func aRemovedMailboxsBodiesAreDeleted() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = server(now: now)
    server.appendBody(10, received: now - day, to: "Archive")
    server.appendBody(11, received: now - day, to: "Archive")
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)
    #expect(folder.files.count == 5)

    server.deleteMailbox("Archive")
    try await harness.syncOnce(account)
    #expect(folder.files.count == 3)
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded == ["INBOX": [1, 2, 3]])
  }

  @Test func aRemovedAccountsBodiesAreDeletedAndTheOtherAccountsKept() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let removedServer = server(now: harness.clock.now)
    let keptServer = server(now: harness.clock.now)
    let removed = try await addAccount(harness, "removed", server: removedServer)
    let kept = try await addAccount(harness, "kept", server: keptServer)
    try await harness.syncOnce(removed)
    try await harness.syncOnce(kept)
    #expect(folder.files.count == 6)

    let database = harness.database
    try await harness.engine.remove(
      removed.id, deletingWhileStopped: { try await database.deleteAccount(removed.id) })
    #expect(folder.entries.allSatisfy { $0.hasPrefix(kept.id.rawValue.uuidString.lowercased()) })
    let downloaded = try await expectBodiesConsistent(database, kept, keptServer, folder)
    #expect(downloaded["INBOX"] == [1, 2, 3])
  }

  /// A crash between deleting an account's rows and its files: the next start deletes them.
  @Test func bodiesOfAnAccountDeletedBeforeACrashAreDeletedOnStart() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now)
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)
    await harness.engine.remove(account.id)
    try await harness.database.deleteAccount(account.id)
    #expect(folder.files.count == 3)
    await harness.engine.start()
    #expect(folder.entries.isEmpty)
    await harness.engine.stop()
  }

  /// UIDVALIDITY changed and UIDs were reused: the old incarnation's files are deleted, and
  /// the new message with an old UID never gets the old body.
  @Test func aMailboxResetWithReusedUIDsNeverServesAnOldBody() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now)
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)
    let oldFirst = try await messageID(harness.database, account.id, 1)
    let oldBody = try Data(contentsOf: folder.file(account.id, oldFirst))

    // UID 1 now names what was UID 2, with another body.
    server.remove([1...1], from: "INBOX")
    server.resetValidity(of: "INBOX")
    #expect(server.body(uid: 1, in: "INBOX") != oldBody)
    try await harness.syncOnce(account)

    let newFirst = try await messageID(harness.database, account.id, 1)
    #expect(newFirst != oldFirst)
    #expect(!FileManager.default.fileExists(atPath: folder.file(account.id, oldFirst).path))
    let body = try await harness.engine.body(of: newFirst)
    #expect(try body.mappedData() == server.body(uid: 1, in: "INBOX"))
    await #expect(throws: BodyFetchError(.messageNotFound)) {
      try await harness.engine.body(of: oldFirst)
    }
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [1, 2])
  }

  // MARK: Privacy

  @Test func directoriesAndFilesAreOwnerOnlyFromTheFirstByte() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now)
    let account = try await addAccount(harness, "alice", server: server)
    let store = try #require(await harness.engine.bodyStore)
    let temporaryModes = Mutex<[Int]>([])
    store.setTestHook { point, url in
      guard point == .temporaryCreated else { return }
      let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
      let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
      temporaryModes.withLock { $0.append(mode) }
    }
    try await harness.syncOnce(account)
    #expect(temporaryModes.withLock { $0 } == [0o600, 0o600, 0o600])
    // Made by the store, so owner-only too.
    #expect(BodiesFolder.permissions(of: folder.url.path) == 0o700)
    #expect(folder.permissions("") == 0o700)
    #expect(folder.permissions(BodyStore.markerName) == 0o600)
    let accountFolder = account.id.rawValue.uuidString.lowercased()
    #expect(folder.permissions(accountFolder) == 0o700)
    #expect(folder.files.count == 3)
    for file in folder.files { #expect(folder.permissions(file) == 0o600, "\(file)") }
  }

  /// Mailbox names, Message-IDs and subjects that look like paths never reach a file name.
  @Test func fileNamesHoldOnlyTheStoresOwnIdentifiers() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let hostile = "../../escape"
    let server = FakeMailServer(
      mailboxes: FakeMailServer.standardMailboxes + [FakeMailServer.mailbox(hostile)])
    server.appendBody(1, received: now - day, to: hostile, messageID: "<../../../etc/passwd>")
    server.appendBody(2, received: now - day, messageID: "<../x/../y.eml>")
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)

    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded == ["INBOX": [1], hostile: [1]])
    let accountFolder = account.id.rawValue.uuidString.lowercased()
    for entry in folder.entries where entry != accountFolder {
      let name = entry.dropFirst(accountFolder.count + 1)
      #expect(entry.hasPrefix(accountFolder + "/"), "\(entry)")
      #expect(name.hasSuffix(".eml") && name.dropLast(4).allSatisfy(\.isNumber), "\(entry)")
    }
    let container = try FileManager.default.contentsOfDirectory(atPath: folder.container.path)
    #expect(container == ["Bodies"])
    let bodies = try FileManager.default.contentsOfDirectory(atPath: folder.url.path)
    #expect(bodies == [BodyStore.storeDirectoryName])
  }
}

/// The UIDs of the messages the store records as having a body (without looking at files).
private func expectBodiesConsistentIgnoringFiles(_ database: MailDatabase, _ account: Account)
  async throws -> [UInt32]
{
  var uids: [UInt32] = []
  for summary in try await database.mailboxes(of: account.id) {
    let page = try await database.messages(in: summary.id, limit: 1_000_000)
    uids += page.messages.filter { $0.bodyState == .downloaded }.map(\.header.uid)
  }
  return uids
}
