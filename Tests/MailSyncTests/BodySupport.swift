import Foundation
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import Synchronization
import Testing

@testable import MailSync

let day: TimeInterval = 86_400

/// A new, not yet existing bodies directory inside a temporary directory of its own.
struct BodiesFolder {
  /// The directory holding only the bodies directory.
  let container: URL
  /// The bodies directory given to the engine.
  let url: URL
  /// The store's own directory inside it.
  let store: URL

  init() {
    container = FileManager.default.temporaryDirectory.appendingPathComponent(
      "MailSyncBodies-\(UUID().uuidString)", isDirectory: true)
    url = container.appendingPathComponent("Bodies", isDirectory: true)
    store = url.appendingPathComponent(BodyStore.storeDirectoryName, isDirectory: true)
  }

  func remove() { try? FileManager.default.removeItem(at: container) }

  /// Every file and directory below the store's directory but its marker, by relative path.
  var entries: [String] {
    let paths = (try? FileManager.default.subpathsOfDirectory(atPath: store.path)) ?? []
    return paths.filter { $0 != BodyStore.markerName }.sorted()
  }

  /// The regular files below the store's directory but its marker, by relative path.
  var files: [String] {
    entries.filter { path in
      let attributes = try? FileManager.default.attributesOfItem(
        atPath: store.appendingPathComponent(path).path)
      return attributes?[.type] as? FileAttributeType == .typeRegular
    }
  }

  /// The temporary files of writes.
  var temporaryFiles: [String] { files.filter { $0.hasSuffix(".tmp") } }

  func accountFolder(_ account: AccountID) -> URL {
    store.appendingPathComponent(account.rawValue.uuidString.lowercased(), isDirectory: true)
  }

  func file(_ account: AccountID, _ message: MessageID) -> URL {
    accountFolder(account).appendingPathComponent("\(message.rawValue).eml")
  }

  /// The permissions of a path relative to the store's directory (the directory itself for "").
  func permissions(_ relativePath: String) -> Int? {
    let path = relativePath.isEmpty ? store.path : store.appendingPathComponent(relativePath).path
    return Self.permissions(of: path)
  }

  static func permissions(of path: String) -> Int? {
    let attributes = try? FileManager.default.attributesOfItem(atPath: path)
    return (attributes?[.posixPermissions] as? NSNumber)?.intValue
  }
}

/// Raw message content for body tests: a header naming `index`, then `size` bytes in all,
/// with 8-bit (UTF-8 Cyrillic) text in it.
func bodyContent(_ index: Int, size: Int = 300) -> Data {
  var data = Data("Subject: Body \(index)\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n".utf8)
  let line = Data("Привет, \(index)! Body line of message \(index).\r\n".utf8)
  while data.count < size { data.append(line) }
  return data.prefix(size)
}

extension FakeMailServer {
  /// Adds a message with a body of its own (``bodyContent(_:size:)``), received at `received`,
  /// whose header declares `declaredSize` (by default its real size). Returns its UID.
  @discardableResult
  func appendBody(
    _ index: Int, received: Date, size: Int = 300, declaredSize: Int? = nil,
    to path: String = "INBOX", messageID: String? = nil
  ) -> UInt32 {
    let content = bodyContent(index, size: size)
    let header = MessageHeader(
      uid: 1, messageIDHeader: messageID ?? "<body\(index)@example.test>",
      subject: "Body \(index)", receivedDate: received,
      size: Int64(declaredSize ?? content.count))
    return append(header, body: content, to: path)
  }

  /// The body fetches among the calls, in order.
  var bodyFetches: [(path: String, uid: UInt32)] {
    calls.compactMap { call in
      if case .fetchBody(let path, let uid) = call { return (path, uid) }
      return nil
    }
  }

  func bodyFetchCount(uid: UInt32, in path: String = "INBOX") -> Int {
    bodyFetches.filter { $0.path == path && $0.uid == uid }.count
  }
}

extension Harness {
  /// Waits until the background download of an account went through its whole queue `count`
  /// times.
  @discardableResult
  func waitForBodies(_ account: Account, runs count: Int) async -> AccountSyncStatus {
    let status = await waitUntil { ($0.accounts[account.id]?.bodies.completedRuns ?? 0) >= count }
    return status.accounts[account.id] ?? AccountSyncStatus()
  }
}

/// Stores an account with `retention`, served by `server`, and gives it to the engine.
@discardableResult
func addAccount(
  _ harness: Harness, _ name: String, server: FakeMailServer,
  retention: BodyRetention = .default, id: AccountID = AccountID()
) async throws -> Account {
  var account = makeAccount(name)
  account.id = id
  account.bodyRetention = retention
  if try await harness.database.accounts().contains(where: { $0.id == id }) {
    try await harness.database.updateAccount(account)
  } else {
    try await harness.database.createAccount(account)
  }
  harness.servers.set(server, for: account.id)
  await harness.engine.add(account)
  return account
}

/// The stored message with this UID.
func storedMessage(
  _ database: MailDatabase, _ account: AccountID, _ path: String, _ uid: UInt32
) async throws -> Message? {
  for summary in try await database.mailboxes(of: account) where summary.mailbox.path == path {
    let page = try await database.messages(in: summary.id, limit: 1_000_000)
    return page.messages.first { $0.header.uid == uid }
  }
  return nil
}

func messageID(
  _ database: MailDatabase, _ account: AccountID, _ uid: UInt32, in path: String = "INBOX",
  sourceLocation: SourceLocation = #_sourceLocation
) async throws -> MessageID {
  try #require(
    await storedMessage(database, account, path, uid)?.id, sourceLocation: sourceLocation)
}

/// Checks that files and records agree: every message recorded as downloaded has a file with
/// exactly the server's bytes, every file is such a message's, and no temporary file is left.
///
/// - Returns: The UIDs with a stored body, by mailbox path.
@discardableResult
func expectBodiesConsistent(
  _ database: MailDatabase, _ account: Account, _ server: FakeMailServer, _ folder: BodiesFolder,
  sourceLocation: SourceLocation = #_sourceLocation
) async throws -> [String: Set<UInt32>] {
  var downloaded: [String: Set<UInt32>] = [:]
  var expectedFiles = Set<String>()
  let prefix = account.id.rawValue.uuidString.lowercased()
  for summary in try await database.mailboxes(of: account.id) {
    let path = summary.mailbox.path
    let page = try await database.messages(in: summary.id, limit: 1_000_000)
    for message in page.messages where message.bodyState == .downloaded {
      downloaded[path, default: []].insert(message.header.uid)
      expectedFiles.insert("\(prefix)/\(message.id.rawValue).eml")
      let stored = try? Data(contentsOf: folder.file(account.id, message.id))
      #expect(
        stored != nil && stored == server.body(uid: message.header.uid, in: path),
        "body of \(path) UID \(message.header.uid)", sourceLocation: sourceLocation)
    }
  }
  let files = Set(folder.files.filter { $0.hasPrefix(prefix + "/") })
  #expect(files == expectedFiles, "body files", sourceLocation: sourceLocation)
  #expect(
    folder.temporaryFiles.filter { $0.hasPrefix(prefix + "/") }.isEmpty, "temporary files",
    sourceLocation: sourceLocation)
  return downloaded
}

// MARK: Gated body fetches

/// A provider whose sessions hold chosen body fetches at gates: the `n`th body fetch of any of
/// its sessions (counted from 1) waits at `gates[n]` before it starts.
final class GatedBodyProvider: MailProvider {
  var filesSentMessagesItself: Bool { base.filesSentMessagesItself }

  func submit(
    _ message: OutgoingMessageFile, envelope: SubmissionEnvelope,
    beforeCommitting: @Sendable () async throws -> Void
  ) async -> SubmissionResult {
    await base.submit(message, envelope: envelope, beforeCommitting: beforeCommitting)
  }

  func checkOutgoingServer() async throws(OutgoingFailure) -> OutgoingServerInfo {
    try await base.checkOutgoingServer()
  }

  let base: FakeMailProvider
  let gates: [Int: Gate]
  private let count = Mutex(0)

  init(server: FakeMailServer, gating calls: [Int]) {
    base = FakeMailProvider(server: server)
    gates = Dictionary(uniqueKeysWithValues: calls.map { ($0, Gate()) })
  }

  func openSession() async throws -> any MailProviderSession {
    GatedSession(base: try await base.openSession(), owner: self)
  }

  /// The body fetches started so far (including those waiting at a gate).
  var fetchesStarted: Int { count.withLock { $0 } }

  fileprivate func nextBodyFetch() -> Gate? {
    let number = count.withLock { count in
      count += 1
      return count
    }
    return gates[number]
  }
}

private struct GatedSession: MailProviderSession {
  func appendMessage(
    from file: URL, to mailbox: String, flags: MessageFlags, receivedDate: Date?
  ) async throws -> NewUID {
    try await base.appendMessage(
      from: file, to: mailbox, flags: flags, receivedDate: receivedDate)
  }

  let base: any MailProviderSession
  let owner: GatedBodyProvider

  var isUsable: Bool { base.isUsable }
  func listMailboxes() async throws -> [ProviderMailbox] { try await base.listMailboxes() }
  func status(of mailbox: String) async throws -> MailboxStatus {
    try await base.status(of: mailbox)
  }
  func messageUIDs(in mailbox: String, validity: MailboxValidity) async throws -> MessageUIDSet {
    try await base.messageUIDs(in: mailbox, validity: validity)
  }
  nonisolated(nonsending) func fetchHeaders<Result>(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet,
    options: HeaderFetchOptions,
    _ body: (ProviderStream<[MessageHeader]>) async throws -> Result
  ) async throws -> Result {
    try await base.fetchHeaders(in: mailbox, validity: validity, uids: uids, options: options, body)
  }
  nonisolated(nonsending) func fetchChanges<Result>(
    in mailbox: String, since: SyncPoint, known: MessageUIDSet,
    _ body: (ProviderStream<MessageChange>) async throws -> Result
  ) async throws -> Result {
    try await base.fetchChanges(in: mailbox, since: since, known: known, body)
  }
  nonisolated(nonsending) func fetchBody<Result>(
    in mailbox: String, validity: MailboxValidity, uid: UInt32,
    _ body: (ProviderStream<Data>) async throws -> Result
  ) async throws -> Result {
    if let gate = owner.nextBodyFetch() { await gate.enter() }
    return try await base.fetchBody(in: mailbox, validity: validity, uid: uid, body)
  }
  var writeSupport: WriteSupport { base.writeSupport }

  func changeFlags(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet, _ change: FlagEdit
  ) async throws {
    try await base.changeFlags(in: mailbox, validity: validity, uids: uids, change)
  }

  func moveMessages(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet, to target: String
  ) async throws -> MoveResult {
    try await base.moveMessages(in: mailbox, validity: validity, uids: uids, to: target)
  }

  func copyMessages(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet, to target: String
  ) async throws -> NewUIDs {
    try await base.copyMessages(in: mailbox, validity: validity, uids: uids, to: target)
  }

  func removeMessages(in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet)
    async throws
  {
    try await base.removeMessages(in: mailbox, validity: validity, uids: uids)
  }

  func close() async { await base.close() }
}

/// A provider whose session openings can be held at a gate and rejected: the `n`th opening
/// (counted from 1) waits at `gates[n]`, and the openings in `rejecting` fail with `failure`
/// (by default, a rejected password).
final class GatedSignInProvider: MailProvider {
  var filesSentMessagesItself: Bool { base.filesSentMessagesItself }

  func submit(
    _ message: OutgoingMessageFile, envelope: SubmissionEnvelope,
    beforeCommitting: @Sendable () async throws -> Void
  ) async -> SubmissionResult {
    await base.submit(message, envelope: envelope, beforeCommitting: beforeCommitting)
  }

  func checkOutgoingServer() async throws(OutgoingFailure) -> OutgoingServerInfo {
    try await base.checkOutgoingServer()
  }

  let base: FakeMailProvider
  let gates: [Int: Gate]
  private let rejecting: Set<Int>
  private let failure: MailProviderError
  private let count = Mutex(0)

  init(
    server: FakeMailServer, gating: [Int], rejecting: Set<Int>,
    failure: MailProviderError = MailProviderError(
      .authenticationRejected, "wrong password", sessionEnded: true)
  ) {
    base = FakeMailProvider(server: server)
    gates = Dictionary(uniqueKeysWithValues: gating.map { ($0, Gate()) })
    self.rejecting = rejecting
    self.failure = failure
  }

  var openings: Int { count.withLock { $0 } }

  func openSession() async throws -> any MailProviderSession {
    let number = count.withLock { count in
      count += 1
      return count
    }
    if let gate = gates[number] { await gate.enter() }
    if rejecting.contains(number) { throw failure }
    return try await base.openSession()
  }
}

/// A provider whose body fetches fail, before any byte, as `failure` decides from the mailbox
/// path, the UID and how many times that body was asked for (from 1); a failure that ends the
/// session leaves it unusable. `statusFailure` can fail the status of a mailbox (a pass that
/// does not complete). Records when each body fetch was asked for, on `clock`.
final class FailingBodyProvider: MailProvider {
  var filesSentMessagesItself: Bool { base.filesSentMessagesItself }

  func submit(
    _ message: OutgoingMessageFile, envelope: SubmissionEnvelope,
    beforeCommitting: @Sendable () async throws -> Void
  ) async -> SubmissionResult {
    await base.submit(message, envelope: envelope, beforeCommitting: beforeCommitting)
  }

  func checkOutgoingServer() async throws(OutgoingFailure) -> OutgoingServerInfo {
    try await base.checkOutgoingServer()
  }

  typealias Failure =
    @Sendable (_ path: String, _ uid: UInt32, _ attempt: Int) -> MailProviderError?

  let base: FakeMailProvider
  private let clock: ManualSyncClock
  fileprivate let failure: Failure
  fileprivate let statusFailure: @Sendable (String) -> MailProviderError?
  private let state = Mutex<(attempts: [String: Int], times: [(uid: UInt32, at: Date)])>(([:], []))

  init(
    server: FakeMailServer, clock: ManualSyncClock, failure: @escaping Failure,
    statusFailure: @escaping @Sendable (String) -> MailProviderError? = { _ in nil }
  ) {
    base = FakeMailProvider(server: server)
    self.clock = clock
    self.failure = failure
    self.statusFailure = statusFailure
  }

  func openSession() async throws -> any MailProviderSession {
    FailingBodySession(base: try await base.openSession(), owner: self)
  }

  /// How many times the body of `uid` in `path` was asked for.
  func fetches(uid: UInt32, in path: String = "INBOX") -> Int {
    state.withLock { $0.attempts["\(path) \(uid)"] ?? 0 }
  }

  /// When each body fetch was asked for (the clock's time then), of `uid` or of every body.
  func fetchTimes(uid: UInt32? = nil) -> [Date] {
    state.withLock { $0.times.filter { uid == nil || $0.uid == uid }.map(\.at) }
  }

  fileprivate func recordFetch(_ path: String, _ uid: UInt32) -> Int {
    let now = clock.now
    return state.withLock { state in
      state.times.append((uid, now))
      state.attempts["\(path) \(uid)", default: 0] += 1
      return state.attempts["\(path) \(uid)"]!
    }
  }
}

private final class FailingBodySession: MailProviderSession {
  func appendMessage(
    from file: URL, to mailbox: String, flags: MessageFlags, receivedDate: Date?
  ) async throws -> NewUID {
    try await base.appendMessage(
      from: file, to: mailbox, flags: flags, receivedDate: receivedDate)
  }

  let base: any MailProviderSession
  let owner: FailingBodyProvider
  private let broken = Mutex(false)

  init(base: any MailProviderSession, owner: FailingBodyProvider) {
    self.base = base
    self.owner = owner
  }

  var isUsable: Bool { !broken.withLock { $0 } && base.isUsable }
  func listMailboxes() async throws -> [ProviderMailbox] { try await base.listMailboxes() }
  func status(of mailbox: String) async throws -> MailboxStatus {
    if let error = owner.statusFailure(mailbox) { throw error }
    return try await base.status(of: mailbox)
  }
  func messageUIDs(in mailbox: String, validity: MailboxValidity) async throws -> MessageUIDSet {
    try await base.messageUIDs(in: mailbox, validity: validity)
  }
  nonisolated(nonsending) func fetchHeaders<Result>(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet,
    options: HeaderFetchOptions,
    _ body: (ProviderStream<[MessageHeader]>) async throws -> Result
  ) async throws -> Result {
    try await base.fetchHeaders(in: mailbox, validity: validity, uids: uids, options: options, body)
  }
  nonisolated(nonsending) func fetchChanges<Result>(
    in mailbox: String, since: SyncPoint, known: MessageUIDSet,
    _ body: (ProviderStream<MessageChange>) async throws -> Result
  ) async throws -> Result {
    try await base.fetchChanges(in: mailbox, since: since, known: known, body)
  }
  nonisolated(nonsending) func fetchBody<Result>(
    in mailbox: String, validity: MailboxValidity, uid: UInt32,
    _ body: (ProviderStream<Data>) async throws -> Result
  ) async throws -> Result {
    let attempt = owner.recordFetch(mailbox, uid)
    if let error = owner.failure(mailbox, uid, attempt) {
      if error.sessionEnded { broken.withLock { $0 = true } }
      throw error
    }
    return try await base.fetchBody(in: mailbox, validity: validity, uid: uid, body)
  }
  var writeSupport: WriteSupport { base.writeSupport }

  func changeFlags(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet, _ change: FlagEdit
  ) async throws {
    try await base.changeFlags(in: mailbox, validity: validity, uids: uids, change)
  }

  func moveMessages(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet, to target: String
  ) async throws -> MoveResult {
    try await base.moveMessages(in: mailbox, validity: validity, uids: uids, to: target)
  }

  func copyMessages(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet, to target: String
  ) async throws -> NewUIDs {
    try await base.copyMessages(in: mailbox, validity: validity, uids: uids, to: target)
  }

  func removeMessages(in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet)
    async throws
  {
    try await base.removeMessages(in: mailbox, validity: validity, uids: uids)
  }

  func close() async { await base.close() }
}

/// Collects progress reports.
final class ProgressLog: Sendable {
  private let values = Mutex<[BodyProgress]>([])
  var handler: @Sendable (BodyProgress) -> Void { { [self] in record($0) } }
  private func record(_ value: BodyProgress) { values.withLock { $0.append(value) } }
  var all: [BodyProgress] { values.withLock { $0 } }
}
