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

/// The body store touches only what it made, never follows a symbolic link, and its clean-up
/// never deletes a body that a write (in this process or another) is putting in place.
@Suite(.timeLimit(.minutes(1)))
struct BodyStoreSafetyTests {
  private func server(now: Date) -> FakeMailServer {
    let server = FakeMailServer()
    server.appendBody(1, received: now - 2 * day)
    server.appendBody(2, received: now - day)
    return server
  }

  private static func write(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
  }

  private static func read(_ url: URL) -> String? {
    (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
  }

  // MARK: Only what it made

  /// A bodies directory that already holds things that are not the store's, named like
  /// account directories: nothing of them is deleted or changed, not even by the sweep of
  /// deleted accounts at start, and the directory's mode stays as it was.
  @Test func aDirectoryHoldingOtherThingsIsLeftAlone() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    try FileManager.default.createDirectory(
      at: folder.url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
    let foreignFolder = UUID().uuidString.lowercased()
    let notes = folder.url.appendingPathComponent(foreignFolder).appendingPathComponent("notes.txt")
    try Self.write("notes", to: notes)
    // Named as the store names a body, but outside the store's directory.
    let lookalike = folder.url.appendingPathComponent(foreignFolder)
      .appendingPathComponent("1.eml")
    try Self.write("not a body", to: lookalike)
    let foreignFile = folder.url.appendingPathComponent(UUID().uuidString.lowercased())
    try Self.write("a file", to: foreignFile)
    let foreignFolderURL = folder.url.appendingPathComponent(foreignFolder)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o751], ofItemAtPath: foreignFolderURL.path)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o640], ofItemAtPath: foreignFile.path)

    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now)
    let account = try await addAccount(harness, "alice", server: server)
    await harness.engine.start()
    await harness.waitForBodies(account, runs: 1)
    await harness.engine.stop()
    await harness.engine.start()
    await harness.engine.stop()

    #expect(Self.read(notes) == "notes")
    #expect(Self.read(lookalike) == "not a body")
    #expect(Self.read(foreignFile) == "a file")
    #expect(BodiesFolder.permissions(of: folder.url.path) == 0o755)
    #expect(BodiesFolder.permissions(of: foreignFolderURL.path) == 0o751)
    #expect(BodiesFolder.permissions(of: foreignFile.path) == 0o640)
    try await expectBodiesConsistent(harness.database, account, server, folder)
  }

  /// A `MailBodies.noindex` directory without the marker (not made by the store, or its marker
  /// was removed): nothing in it is deleted, even files named as the store names them, no body
  /// is stored in it, and the problem is reported.
  @Test func aStoreDirectoryWithoutItsMarkerIsNotTouched() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let database = try MailDatabase.inMemory()
    let first = try Harness(database: database, bodiesDirectory: folder.url)
    let server = server(now: first.clock.now)
    let account = try await addAccount(first, "alice", server: server)
    try await first.syncOnce(account)
    let stray = folder.accountFolder(account.id).appendingPathComponent("999.eml")
    try Self.write("stray", to: stray)
    let otherAccount = folder.store.appendingPathComponent(UUID().uuidString.lowercased())
      .appendingPathComponent("1.eml")
    try Self.write("other", to: otherAccount)
    try FileManager.default.removeItem(
      at: folder.store.appendingPathComponent(BodyStore.markerName))
    let before = folder.files

    let second = try Harness(database: database, bodiesDirectory: folder.url)
    try await addAccount(second, "alice", server: server, id: account.id)
    await #expect(throws: BodyFileError("the bodies store has no marker", .notOurs)) {
      try await second.syncOnce(account)
    }
    await second.engine.start()
    let status = await second.waitUntil {
      $0.accounts[account.id]?.bodies.storageIssue != nil
    }
    await second.engine.stop()
    #expect(status.accounts[account.id]?.bodies.storageIssue?.kind == .storageFailed)
    #expect(folder.files == before)
    #expect(Self.read(stray) == "stray")
    #expect(Self.read(otherAccount) == "other")
  }

  /// Symbolic links are never followed: a link with a body's name is deleted itself, and a
  /// link in place of an account's directory or of the store's directory is refused.
  @Test func symbolicLinksAreNeverFollowed() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let database = try MailDatabase.inMemory()
    let first = try Harness(database: database, bodiesDirectory: folder.url)
    let server = server(now: first.clock.now)
    let account = try await addAccount(first, "alice", server: server)
    try await first.syncOnce(account)

    let outside = folder.container.appendingPathComponent("outside", isDirectory: true)
    let victim = outside.appendingPathComponent("victim.eml")
    try Self.write("victim", to: victim)
    let accountFolder = folder.accountFolder(account.id)
    try FileManager.default.createSymbolicLink(
      at: accountFolder.appendingPathComponent("999.eml"), withDestinationURL: victim)
    try FileManager.default.createSymbolicLink(
      at: accountFolder.appendingPathComponent("998.\(String(repeating: "a", count: 32)).tmp"),
      withDestinationURL: victim)
    let second = try Harness(database: database, bodiesDirectory: folder.url)
    try await addAccount(second, "alice", server: server, id: account.id)
    try await second.syncOnce(account)
    #expect(Self.read(victim) == "victim")
    try await expectBodiesConsistent(database, account, server, folder)

    // The account's directory replaced by a link to a directory holding files named as the
    // store names bodies.
    let elsewhere = outside.appendingPathComponent("account", isDirectory: true)
    try Self.write("one", to: elsewhere.appendingPathComponent("1.eml"))
    try Self.write("two", to: elsewhere.appendingPathComponent("2.eml"))
    try FileManager.default.moveItem(
      at: accountFolder, to: outside.appendingPathComponent("moved", isDirectory: true))
    try FileManager.default.createSymbolicLink(at: accountFolder, withDestinationURL: elsewhere)
    let third = try Harness(database: database, bodiesDirectory: folder.url)
    try await addAccount(third, "alice", server: server, id: account.id)
    await #expect(throws: BodyFileError.self) { try await third.syncOnce(account) }
    await third.engine.remove(account.id)
    #expect(Self.read(elsewhere.appendingPathComponent("1.eml")) == "one")
    #expect(Self.read(elsewhere.appendingPathComponent("2.eml")) == "two")

    // The store's directory replaced by a link.
    let movedStore = outside.appendingPathComponent("store", isDirectory: true)
    try FileManager.default.moveItem(at: folder.store, to: movedStore)
    try FileManager.default.createSymbolicLink(at: folder.store, withDestinationURL: movedStore)
    let fourth = try Harness(database: database, bodiesDirectory: folder.url)
    try await addAccount(fourth, "alice", server: server, id: account.id)
    await #expect(throws: BodyFileError("the bodies store is not a directory", .unsafePath)) {
      try await fourth.syncOnce(account)
    }
    #expect(
      FileManager.default.fileExists(
        atPath: movedStore.appendingPathComponent(BodyStore.markerName).path))
  }

  /// Stores making the store's directory at the same moment (several accounts, several
  /// processes) all find it marked: none takes it for someone else's, and nothing is left of
  /// the ones that lost.
  @Test func storesMakingTheDirectoryAtOnceAllFindItMarked() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let database = try MailDatabase.inMemory()
    let account = AccountID()
    let directory = folder.url
    try await withThrowingTaskGroup(of: Void.self) { group in
      for index in 1...32 {
        group.addTask {
          let store = BodyStore(directory: directory, database: database)
          let writer = try store.beginWrite(MessageID(rawValue: Int64(index)), of: account)
          store.discard(writer)
        }
      }
      try await group.waitForAll()
    }
    #expect(
      try FileManager.default.contentsOfDirectory(atPath: directory.path)
        == [BodyStore.storeDirectoryName])
    #expect(folder.files.isEmpty)
  }

  // MARK: Writes in flight

  /// A write in flight (here, by another process's store on the same directory) holds its
  /// temporary file: reconciliation in the syncing process leaves it alone, and the write
  /// completes.
  @Test func cleanUpLeavesAWriteInFlightAlone() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = server(now: now)
    let old = server.appendBody(3, received: now - 400 * day)
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)
    let id = try await messageID(harness.database, account.id, old)

    let otherProcess = BodyStore(directory: folder.url, database: harness.database)
    var writer = try otherProcess.beginWrite(id, of: account.id)
    let content = try #require(server.body(uid: old, in: "INBOX"))
    try writer.append(content)
    let store = try #require(await harness.engine.bodyStore)
    try await store.reconcile(account: account.id)
    #expect(folder.temporaryFiles.count == 1)

    let body = try #require(try await otherProcess.commit(writer, at: now, opened: true))
    #expect(try body.mappedData() == content)
    try await store.reconcile(account: account.id)
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [1, 2, 3])
  }

  /// Clean-up (in the syncing process, while another one writes) takes a new temporary file
  /// for a stray one between its creation and its lock, which can happen on Linux, where a file
  /// cannot be created locked: it deletes the file, or holds its lock while it does. The write
  /// makes its file again under a new name and completes.
  @Test(arguments: [false, true])
  func aTemporaryFileTakenBeforeItIsLockedIsMadeAgain(_ holding: Bool) async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = server(now: now)
    let old = server.appendBody(3, received: now - 400 * day)
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)
    let id = try await messageID(harness.database, account.id, old)
    let store = try #require(await harness.engine.bodyStore)
    let held = Mutex<Int32?>(nil)
    let interfered = Flag()
    store.setLockHook { url in
      guard !interfered.isSet else { return }
      interfered.set()
      // What clean-up does with a temporary file: lock it without waiting, then delete it.
      let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
      guard descriptor >= 0 else { return }
      guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
        // Locked already (Apple platforms create it locked): left alone.
        _ = close(descriptor)
        return
      }
      if holding {
        held.withLock { $0 = descriptor }
      } else {
        _ = unlink(url.path)
        _ = close(descriptor)
      }
    }
    let body = try await harness.engine.body(of: id)
    held.withLock { descriptor in
      if let descriptor { _ = close(descriptor) }
    }
    #expect(interfered.isSet)
    #expect(try body.mappedData() == server.body(uid: old, in: "INBOX"))
    #expect(folder.temporaryFiles.isEmpty)
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [1, 2, old])
  }

  /// A body stored again while clean-up was about to delete its old file (an on-demand fetch
  /// right after an eviction) is kept: clean-up reads the record again before deleting.
  @Test func cleanUpKeepsABodyRecordedMeanwhile() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = server(now: now)
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)
    let id = try await messageID(harness.database, account.id, 2)
    let content = try #require(server.body(uid: 2, in: "INBOX"))
    let store = try #require(await harness.engine.bodyStore)

    // Evicted: listed for deletion, its file still there.
    try await harness.database.evictBodies(
      of: account.id, receivedBefore: now + day, keepingOpenedSince: now + day)
    let storedAgain = Flag()
    store.setCleanupHook { message in
      guard message == id, !storedAgain.isSet else { return }
      storedAgain.set()
      guard var writer = try? store.beginWrite(id, of: account.id) else { return }
      try? writer.append(content)
      _ = try? await store.commit(writer, at: now, opened: true)
    }
    try await store.collectGarbage(account: account.id)
    #expect(storedAgain.isSet)
    let body = try #require(try await store.storedBody(id, openedAt: nil))
    #expect(try body.mappedData() == content)
    #expect(
      try await store.storedBody(
        try await messageID(harness.database, account.id, 1), openedAt: nil) == nil)
  }

  /// A body stored while reconciliation runs (an on-demand fetch, after reconciliation listed
  /// the files) stays stored: reconciliation looks at its file again before recording it as
  /// missing.
  @Test func reconciliationKeepsABodyStoredWhileItRan() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let now = harness.clock.now
    let server = server(now: now)
    let old = server.appendBody(3, received: now - 400 * day)
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)
    let one = try await messageID(harness.database, account.id, 1)
    let id = try await messageID(harness.database, account.id, old)
    let content = try #require(server.body(uid: old, in: "INBOX"))
    let store = try #require(await harness.engine.bodyStore)
    // A stray temporary file: reconciliation cleans it up after it listed the files.
    let stray = folder.accountFolder(account.id)
      .appendingPathComponent("\(one.rawValue).\(String(repeating: "c", count: 32)).tmp")
    try Self.write("stray", to: stray)
    let storedMeanwhile = Flag()
    store.setCleanupHook { message in
      guard message == one, !storedMeanwhile.isSet else { return }
      storedMeanwhile.set()
      guard var writer = try? store.beginWrite(id, of: account.id) else { return }
      try? writer.append(content)
      _ = try? await store.commit(writer, at: now, opened: true)
    }
    try await store.reconcile(account: account.id)
    #expect(storedMeanwhile.isSet)
    #expect(!FileManager.default.fileExists(atPath: stray.path))
    let body = try #require(try await store.storedBody(id, openedAt: nil))
    #expect(try body.mappedData() == content)
    let downloaded = try await expectBodiesConsistent(harness.database, account, server, folder)
    #expect(downloaded["INBOX"] == [1, 2, old])
  }

  /// A body file damaged behind the store's back (here, shortened) is never served: it is
  /// fetched again.
  @Test func aDamagedBodyIsNeverServed() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now)
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)
    let id = try await messageID(harness.database, account.id, 2)
    try Data("damaged".utf8).write(to: folder.file(account.id, id))

    let body = try await harness.engine.body(of: id)
    #expect(try body.mappedData() == server.body(uid: 2, in: "INBOX"))
    #expect(server.bodyFetchCount(uid: 2) == 2)
  }

  // MARK: Several processes

  /// A process that only reads (its engine never started) deletes nothing: neither stray
  /// temporary files nor files listed for deletion.
  @Test func aProcessThatOnlyReadsDeletesNothing() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let database = try MailDatabase.inMemory()
    let syncing = try Harness(database: database, bodiesDirectory: folder.url)
    let now = syncing.clock.now
    let server = server(now: now)
    let account = try await addAccount(syncing, "alice", server: server)
    try await syncing.syncOnce(account)
    let one = try await messageID(database, account.id, 1)
    let two = try await messageID(database, account.id, 2)
    let stray = folder.accountFolder(account.id)
      .appendingPathComponent("\(one.rawValue).\(String(repeating: "b", count: 32)).tmp")
    try Self.write("stray", to: stray)
    try await database.evictBodies(
      of: account.id, receivedBefore: now - day - 1, keepingOpenedSince: now + day)
    #expect(try await database.bodyGarbage(of: account.id).count == 1)

    let reader = try Harness(database: database, bodiesDirectory: folder.url)
    try await addAccount(reader, "alice", server: server, id: account.id)
    let body = try await reader.engine.body(of: two)
    #expect(try body.mappedData() == server.body(uid: 2, in: "INBOX"))
    // The evicted one, fetched on demand.
    let fetched = try await reader.engine.body(of: one)
    #expect(try fetched.mappedData() == server.body(uid: 1, in: "INBOX"))
    #expect(server.bodyFetchCount(uid: 1) == 2)
    #expect(Self.read(stray) == "stray")
    #expect(FileManager.default.fileExists(atPath: folder.file(account.id, one).path))
    #expect(try await database.bodyGarbage(of: account.id).count == 1)
  }

  // MARK: Reading a body

  /// A body value whose file went (its body evicted): a mapping made before stays readable; a
  /// later read fails as "gone", never as something else.
  @Test func aBodyReadAfterItsFileWentIsReportedGone() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let harness = try Harness(bodiesDirectory: folder.url)
    let server = server(now: harness.clock.now)
    let account = try await addAccount(harness, "alice", server: server)
    try await harness.syncOnce(account)
    let id = try await messageID(harness.database, account.id, 2)
    let body = try await harness.engine.body(of: id)
    let mapped = try body.mappedData()
    let handle = try body.openForReading()
    try FileManager.default.removeItem(at: body.fileURL)

    #expect(mapped == server.body(uid: 2, in: "INBOX"))
    #expect(try handle.readToEnd() == server.body(uid: 2, in: "INBOX"))
    #expect(throws: BodyReadError(.gone, code: ENOENT)) { _ = try body.mappedData() }
    #expect(throws: BodyReadError(.gone, code: ENOENT)) { _ = try body.openForReading() }
  }
}
