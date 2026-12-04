import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import Testing

@testable import MailSync

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// The store's directory is named so that Spotlight does not index it (`MailBodies.noindex`,
/// 0022); a store made by an earlier version (`MailBodies`, marked) is renamed to it on first
/// use, with its bodies, and nothing else of that name is touched.
@Suite(.timeLimit(.minutes(1)))
struct BodyStoreRenameTests {
  private static func write(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
  }

  private static func read(_ url: URL) -> String? {
    (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }
  }

  private static func legacy(_ folder: BodiesFolder) -> URL {
    folder.url.appendingPathComponent(BodyStore.legacyStoreDirectoryName, isDirectory: true)
  }

  private static func names(_ url: URL) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []).sorted()
  }

  private static func exists(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0
  }

  /// Every relative path below `url` with its content (directories with none).
  private static func snapshot(_ url: URL) -> [String: String] {
    var result: [String: String] = [:]
    for path in (try? FileManager.default.subpathsOfDirectory(atPath: url.path)) ?? [] {
      result[path] = read(url.appendingPathComponent(path)) ?? ""
    }
    return result
  }

  /// A store as an earlier version left it: bodies downloaded by a sync pass, in a marked
  /// `MailBodies`.
  private struct OldStore {
    let folder: BodiesFolder
    let database: MailDatabase
    let server: FakeMailServer
    let account: Account
    let messages: [MessageID]

    init() async throws {
      let folder = BodiesFolder()
      let database = try MailDatabase.inMemory()
      let harness = try Harness(database: database, bodiesDirectory: folder.url)
      let server = FakeMailServer()
      let now = harness.clock.now
      server.appendBody(1, received: now - 2 * day)
      server.appendBody(2, received: now - day)
      let account = try await addAccount(harness, "alice", server: server)
      try await harness.syncOnce(account)
      messages = [
        try await messageID(database, account.id, 1), try await messageID(database, account.id, 2),
      ]
      #expect(folder.files.count == 2)
      try FileManager.default.moveItem(at: folder.store, to: BodyStoreRenameTests.legacy(folder))
      self.folder = folder
      self.database = database
      self.server = server
      self.account = account
    }

    func store() -> BodyStore { BodyStore(directory: folder.url, database: database) }
  }

  // MARK: A new store

  /// A new store is made as `MailBodies.noindex`, owner-only and marked.
  @Test func aNewStoreIsNamedNotToBeIndexed() throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let store = BodyStore(directory: folder.url, database: try MailDatabase.inMemory())
    #expect(BodyStore.storeDirectoryName == "MailBodies.noindex")
    #expect(store.root == folder.store)
    store.discard(try store.beginWrite(MessageID(rawValue: 1), of: AccountID()))
    #expect(Self.names(folder.url) == ["MailBodies.noindex"])
    #expect(folder.permissions("") == 0o700)
    #expect(folder.permissions(BodyStore.markerName) == 0o600)
  }

  // MARK: Renaming an earlier version's store

  /// A marked `MailBodies` holding bodies is renamed on first use (here a read by a process
  /// that does not sync): every body is read back, and a sync pass afterwards fetches none
  /// again.
  @Test func anEarlierStoreIsRenamedWithItsBodies() async throws {
    let old = try await OldStore()
    defer { old.folder.remove() }
    let fetches = old.server.bodyFetches.count
    let reader = old.store()
    for (index, message) in old.messages.enumerated() {
      let body = try #require(try await reader.storedBody(message, openedAt: nil))
      #expect(try body.mappedData() == old.server.body(uid: UInt32(index + 1), in: "INBOX"))
      #expect(body.fileURL.path.hasPrefix(old.folder.store.path + "/"))
    }
    #expect(Self.names(old.folder.url) == [BodyStore.storeDirectoryName])
    #expect(old.folder.permissions("") == 0o700)
    #expect(old.folder.permissions(BodyStore.markerName) == 0o600)

    let harness = try Harness(database: old.database, bodiesDirectory: old.folder.url)
    try await addAccount(harness, "alice", server: old.server, id: old.account.id)
    try await harness.syncOnce(old.account)
    #expect(old.server.bodyFetches.count == fetches)
    let stored = try await expectBodiesConsistent(
      old.database, old.account, old.server, old.folder)
    #expect(stored["INBOX"] == [1, 2])
  }

  /// The syncing process renames it too, at its first pass, without fetching any body again.
  @Test func anEarlierStoreIsRenamedBySync() async throws {
    let old = try await OldStore()
    defer { old.folder.remove() }
    let fetches = old.server.bodyFetches.count
    let harness = try Harness(database: old.database, bodiesDirectory: old.folder.url)
    try await addAccount(harness, "alice", server: old.server, id: old.account.id)
    try await harness.syncOnce(old.account)
    #expect(old.server.bodyFetches.count == fetches)
    #expect(Self.names(old.folder.url) == [BodyStore.storeDirectoryName])
    try await expectBodiesConsistent(old.database, old.account, old.server, old.folder)
  }

  /// Stores in several processes (here, instances) using an earlier store at the same moment:
  /// one renames it, the others find it renamed, and every one reads every body.
  @Test func storesRenamingAtOnceAllReadEveryBody() async throws {
    let old = try await OldStore()
    defer { old.folder.remove() }
    let folder = old.folder
    let database = old.database
    let messages = old.messages
    let read = try await withThrowingTaskGroup(of: Int.self) { group in
      for _ in 1...32 {
        group.addTask {
          let store = BodyStore(directory: folder.url, database: database)
          var count = 0
          for message in messages {
            if try await store.storedBody(message, openedAt: nil) != nil { count += 1 }
          }
          return count
        }
      }
      return try await group.reduce(0, +)
    }
    #expect(read == 32 * messages.count)
    #expect(Self.names(folder.url) == [BodyStore.storeDirectoryName])
    #expect(folder.files.count == 2)
  }

  /// Both names exist: the store uses `MailBodies.noindex` and leaves `MailBodies` as it is,
  /// marked or not (an earlier version run after this one, say).
  @Test(arguments: [false, true])
  func bothNamesExistTheOldOneIsLeftAlone(oldMarked: Bool) async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let database = try MailDatabase.inMemory()
    let first = try Harness(database: database, bodiesDirectory: folder.url)
    let server = FakeMailServer()
    server.appendBody(1, received: first.clock.now - day)
    let account = try await addAccount(first, "alice", server: server)
    try await first.syncOnce(account)
    let fetches = server.bodyFetches.count
    let legacy = Self.legacy(folder)
    try Self.write("old", to: legacy.appendingPathComponent(UUID().uuidString.lowercased()))
    try Self.write(
      "old body",
      to: legacy.appendingPathComponent(account.id.rawValue.uuidString.lowercased())
        .appendingPathComponent("1.eml"))
    if oldMarked {
      try FileManager.default.copyItem(
        at: folder.store.appendingPathComponent(BodyStore.markerName),
        to: legacy.appendingPathComponent(BodyStore.markerName))
    }
    let before = Self.snapshot(legacy)

    let second = try Harness(database: database, bodiesDirectory: folder.url)
    try await addAccount(second, "alice", server: server, id: account.id)
    try await second.syncOnce(account)
    try #require(await second.engine.bodyStore).removeAccount(account.id)
    #expect(Self.snapshot(legacy) == before)
    #expect(server.bodyFetches.count == fetches)
    #expect(folder.entries.isEmpty)
    #expect(Self.names(folder.url) == ["MailBodies", "MailBodies.noindex"])
  }

  /// `MailBodies.noindex` exists without its marker and a marked `MailBodies` too: nothing is
  /// renamed or touched, and every operation refuses as for any unmarked store.
  @Test func anUnmarkedStoreIsNotReplacedByTheEarlierOne() async throws {
    let old = try await OldStore()
    defer { old.folder.remove() }
    let notOurs = old.folder.store.appendingPathComponent("notes.txt")
    try Self.write("notes", to: notOurs)
    let legacy = Self.legacy(old.folder)
    let before = Self.snapshot(legacy)
    let store = old.store()
    let refused = BodyFileError("the bodies store has no marker", .notOurs)
    await #expect(throws: refused) { try await store.storedBody(old.messages[0], openedAt: nil) }
    #expect(throws: refused) { try store.beginWrite(MessageID(rawValue: 99), of: old.account.id) }
    await #expect(throws: refused) { try await store.reconcile(account: old.account.id) }
    #expect(throws: refused) { try store.removeAccounts(notIn: []) }
    #expect(Self.snapshot(legacy) == before)
    #expect(Self.names(old.folder.store) == ["notes.txt"])
  }

  enum Lookalike: CaseIterable, Sendable {
    /// A directory without the marker, holding what looks like bodies.
    case unmarkedDirectory
    /// A symbolic link to a marked store elsewhere.
    case link
    /// A regular file.
    case file
  }

  /// Something named `MailBodies` that is not the store's (no marker, a link, a file), and no
  /// `MailBodies.noindex`: it is left as it is and never looked into; clean-up finds no store,
  /// and the first write makes a new one beside it.
  @Test(arguments: Lookalike.allCases)
  func somethingElseWithTheOldNameIsLeftAlone(_ kind: Lookalike) async throws {
    let old = try await OldStore()
    defer { old.folder.remove() }
    let legacy = Self.legacy(old.folder)
    let elsewhere = old.folder.container.appendingPathComponent("elsewhere", isDirectory: true)
    switch kind {
    case .unmarkedDirectory:
      try FileManager.default.removeItem(at: legacy.appendingPathComponent(BodyStore.markerName))
    case .link:
      try FileManager.default.moveItem(at: legacy, to: elsewhere)
      try FileManager.default.createSymbolicLink(at: legacy, withDestinationURL: elsewhere)
    case .file:
      try FileManager.default.moveItem(at: legacy, to: elsewhere)
      try Self.write("not a directory", to: legacy)
    }
    let before = Self.snapshot(legacy)
    let beforeElsewhere = Self.snapshot(elsewhere)
    let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: legacy.path)

    let store = old.store()
    #expect(try await store.storedBody(old.messages[0], openedAt: nil) == nil)
    try store.removeAccounts(notIn: [])
    try store.removeAccount(old.account.id)
    try await store.reconcile(account: old.account.id)
    #expect(!Self.exists(old.folder.store))
    store.discard(try store.beginWrite(MessageID(rawValue: 99), of: old.account.id))
    #expect(old.folder.permissions(BodyStore.markerName) == 0o600)
    #expect(Self.names(old.folder.url) == ["MailBodies", "MailBodies.noindex"])
    #expect(Self.snapshot(legacy) == before)
    #expect(Self.snapshot(elsewhere) == beforeElsewhere)
    let destinationAfter = try? FileManager.default.destinationOfSymbolicLink(atPath: legacy.path)
    #expect(destinationAfter == destination)
    if kind == .file { #expect(Self.read(legacy) == "not a directory") }
  }

  /// The rename fails (the caller's directory is read-only): the operation fails, the earlier
  /// store is left as it is, nothing is made beside it, and no body is recorded as missing.
  /// Once the directory is writable again, the next use renames it. Root ignores file
  /// permissions, so the test does not run as root.
  @Test(.enabled(if: geteuid() != 0, "file permissions do not apply to root"))
  func aFailedRenameChangesNothing() async throws {
    let old = try await OldStore()
    defer { old.folder.remove() }
    let legacy = Self.legacy(old.folder)
    let before = Self.snapshot(legacy)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o500], ofItemAtPath: old.folder.url.path)
    let harness = try Harness(database: old.database, bodiesDirectory: old.folder.url)
    try await addAccount(harness, "alice", server: old.server, id: old.account.id)
    let failed = BodyFileError("moving the bodies store", EACCES)
    let store = old.store()
    await #expect(throws: failed) { try await store.storedBody(old.messages[0], openedAt: nil) }
    #expect(throws: failed) { try store.beginWrite(MessageID(rawValue: 99), of: old.account.id) }
    await #expect(throws: failed) { try await harness.syncOnce(old.account) }
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o700], ofItemAtPath: old.folder.url.path)
    #expect(Self.snapshot(legacy) == before)
    #expect(Self.names(old.folder.url) == ["MailBodies"])
    for message in old.messages {
      #expect(try await old.database.bodyRecord(of: message)?.state == .downloaded)
    }

    #expect(try await store.storedBody(old.messages[1], openedAt: nil) != nil)
    #expect(Self.names(old.folder.url) == [BodyStore.storeDirectoryName])
    try await expectBodiesConsistent(old.database, old.account, old.server, old.folder)
  }

  /// The earlier store's marker cannot be read (here its mode is 0000): whether the directory
  /// is the store's is not known, so every use fails, nothing is made beside it, and no body is
  /// recorded as missing. Once the marker is readable again, the next use renames it. Root
  /// ignores file permissions, so the test does not run as root.
  @Test(.enabled(if: geteuid() != 0, "file permissions do not apply to root"))
  func anUnreadableEarlierMarkerChangesNothing() async throws {
    let old = try await OldStore()
    defer { old.folder.remove() }
    let legacy = Self.legacy(old.folder)
    let before = Self.snapshot(legacy)
    let fetches = old.server.bodyFetches.count
    let marker = legacy.appendingPathComponent(BodyStore.markerName)
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: marker.path)
    let harness = try Harness(database: old.database, bodiesDirectory: old.folder.url)
    try await addAccount(harness, "alice", server: old.server, id: old.account.id)
    let failed = BodyFileError("reading the earlier bodies store's marker", EACCES)
    let store = old.store()
    await #expect(throws: failed) { try await store.storedBody(old.messages[0], openedAt: nil) }
    await #expect(throws: failed) { try await store.reconcile(account: old.account.id) }
    for message in old.messages {
      #expect(try await old.database.bodyRecord(of: message)?.state == .downloaded)
    }
    #expect(throws: failed) { try store.removeAccounts(notIn: []) }
    #expect(throws: failed) { try store.beginWrite(MessageID(rawValue: 99), of: old.account.id) }
    await #expect(throws: failed) { try await harness.syncOnce(old.account) }
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
    #expect(Self.snapshot(legacy) == before)
    #expect(Self.names(old.folder.url) == ["MailBodies"])
    for message in old.messages {
      #expect(try await old.database.bodyRecord(of: message)?.state == .downloaded)
    }
    #expect(old.server.bodyFetches.count == fetches)

    for (index, message) in old.messages.enumerated() {
      let body = try #require(try await store.storedBody(message, openedAt: nil))
      #expect(try body.mappedData() == old.server.body(uid: UInt32(index + 1), in: "INBOX"))
    }
    #expect(Self.names(old.folder.url) == [BodyStore.storeDirectoryName])
    try await harness.syncOnce(old.account)
    #expect(old.server.bodyFetches.count == fetches)
    try await expectBodiesConsistent(old.database, old.account, old.server, old.folder)
  }

  // MARK: Clean-up under the new name

  /// Clean-up refuses a `MailBodies.noindex` without the marker (and no earlier store beside
  /// it), and leaves everything in it.
  @Test func cleanUpRefusesAnUnmarkedStore() async throws {
    let folder = BodiesFolder()
    defer { folder.remove() }
    let account = AccountID()
    let stray = folder.accountFolder(account).appendingPathComponent("1.eml")
    try Self.write("stray", to: stray)
    let other = folder.accountFolder(AccountID()).appendingPathComponent("2.eml")
    try Self.write("other", to: other)
    let store = BodyStore(directory: folder.url, database: try MailDatabase.inMemory())
    let refused = BodyFileError("the bodies store has no marker", .notOurs)
    #expect(throws: refused) { try store.removeAccounts(notIn: []) }
    #expect(throws: refused) { try store.removeAccount(account) }
    await #expect(throws: refused) { try await store.reconcile(account: account) }
    #expect(throws: refused) { try store.beginWrite(MessageID(rawValue: 3), of: account) }
    #expect(Self.read(stray) == "stray")
    #expect(Self.read(other) == "other")
    #expect(Self.names(folder.url) == [BodyStore.storeDirectoryName])
  }
}
