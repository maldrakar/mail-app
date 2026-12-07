import Foundation
import MailCredentials
import MailEngine
import MailModel
import MailProvider
import MailProviderIMAP
import MailStore
import MailSync
import Synchronization
import Testing

#if canImport(Darwin)
  import Darwin
#endif

/// Message bodies against the real test server, through the IMAP provider. In an extension of
/// the serialized suite: one test kills the server's IMAP sessions, which must not hit another
/// test's connections.
extension EngineServerTests {
  private static let bodyPolicy = SyncPolicy(
    batchSize: 200, retryBaseDelay: .milliseconds(200), retryMaximumDelay: .seconds(2),
    periodicInterval: .seconds(3_600))

  /// Bodies inside the retention period download in the background and are byte for byte what
  /// the server holds (8-bit Cyrillic text, a multi-megabyte message); a connection killed in
  /// the middle of a body is resumed; an old message is fetched on demand; a new UIDVALIDITY
  /// deletes the old incarnation's files.
  @Test func bodiesDownloadByteForByteAndSurviveAKillAndAReset() async throws {
    let server = EngineTestServer.current!
    let mailbox = EngineTestServer.uniqueMailbox("EngineBodies")
    let now = Date()
    let fixtures = try server.writeBodies(
      to: mailbox, of: server.alice,
      [
        .cyrillic(received: now - 86_400),
        .plain(received: now - 2 * 86_400),
        .large(megabytes: 12, received: now - 3 * 86_400),
        .plain(received: now - 400 * 86_400),
      ])
    let observer = BodyObserver(killing: (mailbox, 3)) { server.killIMAPSessions() }
    let setup = try await BodySetup(server: server, observer: observer, policy: Self.bodyPolicy)
    defer { setup.remove() }
    let alice = setup.account
    try await setup.engine.start()
    // The killed connection makes the download wait and try again; the pass is not affected.
    for await status in setup.engine.statusUpdates() {
      guard let account = status.accounts[alice.id] else { continue }
      if account.bodies.completedRuns >= 1 && account.bodies.queuedCount == 0 { break }
    }
    #expect(setup.engine.status.accounts[alice.id]?.finishedPasses == 1)

    // The killed body was fetched twice, the others once; all are identical to the server's.
    #expect(observer.fetches(of: 3, in: mailbox) == 2)
    #expect(observer.fetches(of: 1, in: mailbox) == 1)
    let downloaded = try await setup.storedBodies(in: mailbox)
    #expect(downloaded.keys.sorted() == [1, 2, 3])
    for (uid, body) in downloaded {
      #expect(try filesEqual(body.fileURL, fixtures[Int(uid) - 1]), "UID \(uid)")
    }
    #expect(setup.temporaryFiles.isEmpty)
    let stats = observer.completedStatistics
    print(
      "TIMING engine bodies: \(stats.count) bodies, "
        + String(
          format: "%.2f MB in %.2f s, %.1f bodies per second, %.1f MB per second",
          stats.megabytes, stats.seconds, Double(stats.count) / stats.seconds,
          stats.megabytes / stats.seconds))

    // An old message, on demand.
    let old = try await setup.messageID(uid: 4, in: mailbox)
    let opened = try await setup.engine.body(of: old)
    #expect(try filesEqual(opened.fileURL, fixtures[3]))
    let oldFiles = try await setup.storedBodies(in: mailbox).values.map(\.fileURL)
    #expect(oldFiles.count == 4)

    // A new UIDVALIDITY: every stored message of the mailbox is a new one.
    let validity = try server.uidValidity(of: mailbox, of: server.alice)
    try server.doveadm([
      "mailbox", "update", "-u", server.alice.name, "--uid-validity", String(validity + 1_000),
      mailbox,
    ])
    let runs = setup.engine.status.accounts[alice.id]?.bodies.completedRuns ?? 0
    await setup.engine.syncNow(alice.id)
    for await status in setup.engine.statusUpdates() {
      guard let account = status.accounts[alice.id] else { continue }
      if account.bodies.completedRuns > runs { break }
    }
    for file in oldFiles {
      #expect(!FileManager.default.fileExists(atPath: file.path), "\(file.lastPathComponent)")
    }
    let renewed = try await setup.storedBodies(in: mailbox)
    #expect(renewed.keys.sorted() == [1, 2, 3])
    for (uid, body) in renewed {
      #expect(!oldFiles.contains(body.fileURL))
      #expect(try filesEqual(body.fileURL, fixtures[Int(uid) - 1]), "UID \(uid)")
    }
    #expect(setup.temporaryFiles.isEmpty)
    await setup.engine.stop()
  }

  /// A 50 MB message fetched on demand streams to its file: the process's memory footprint
  /// grows by a small fraction of its size, and reading it mapped costs no more.
  @Test func aFiftyMegabyteBodyOnDemandDoesNotCostItsSizeInMemory() async throws {
    let server = EngineTestServer.current!
    let mailbox = EngineTestServer.uniqueMailbox("EngineHuge")
    let fixtures = try server.writeBodies(
      to: mailbox, of: server.alice, [.large(megabytes: 50, received: Date() - 400 * 86_400)])
    let observer = BodyObserver(killing: nil) {}
    let setup = try await BodySetup(server: server, observer: observer, policy: Self.bodyPolicy)
    defer { setup.remove() }
    try await setup.engine.start()
    for await status in setup.engine.statusUpdates() {
      // The background download after the pass is done too, so only the fetch is measured.
      if let account = status.accounts[setup.account.id], account.bodies.completedRuns >= 1 {
        break
      }
    }
    let id = try await setup.messageID(uid: 1, in: mailbox)

    let sampler = FootprintSampler()
    let started = ContinuousClock.now
    let body = try await setup.engine.body(of: id)
    let elapsed = ContinuousClock.now - started
    let hash = try fnv1a(body.mappedData())
    let peak = sampler.stop()
    let size = Double(body.size) / 1_048_576
    let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    print(
      "TIMING engine on-demand body: "
        + String(format: "%.1f MB in %.2f s, %.1f MB per second", size, seconds, size / seconds))
    if let peak {
      print(
        "MEMORY engine on-demand body of "
          + String(
            format: "%.1f MB: footprint %.1f MB before, peak %.1f MB (+%.1f MB)", size,
            peak.baseline, peak.peak, peak.peak - peak.baseline))
      #expect(peak.peak - peak.baseline < 8, "a body is streamed, never held in memory")
    }
    #expect(body.size == (try fileSize(fixtures[0])))
    #expect(try hash == fnv1a(Data(contentsOf: fixtures[0], options: .alwaysMapped)))
    await setup.engine.stop()
  }
}

// MARK: Fixtures

/// A message to write into a Maildir folder.
private enum BodyFixture {
  case cyrillic(received: Date)
  case plain(received: Date)
  case large(megabytes: Int, received: Date)

  var received: Date {
    switch self {
    case .cyrillic(let date), .plain(let date), .large(_, let date): date
    }
  }
}

extension EngineTestServer {
  /// Writes messages into a new Maildir++ folder of `user` (message `i` gets UID `i`), each
  /// received at its date, and returns the files written: what the server holds, byte for
  /// byte.
  fileprivate func writeBodies(to mailbox: String, of user: User, _ fixtures: [BodyFixture])
    throws -> [URL]
  {
    let folder = URL(fileURLWithPath: user.maildir).appendingPathComponent(".\(mailbox)")
    for sub in ["cur", "new", "tmp"] {
      try FileManager.default.createDirectory(
        at: folder.appendingPathComponent(sub), withIntermediateDirectories: true)
    }
    var urls: [URL] = []
    let staging = folder.appendingPathComponent("tmp/staging")
    for (offset, fixture) in fixtures.enumerated() {
      let index = offset + 1
      let header =
        "From: Sender <sender@example.test>\r\nTo: Alice <alice@example.test>\r\n"
        + "Subject: \(mailbox) body \(index)\r\nMessage-ID: <body-\(index)-\(UUID().uuidString)@example.test>\r\n"
        + "Date: Tue, 01 Dec 2026 12:00:00 +0000\r\nMIME-Version: 1.0\r\n"
      _ = FileManager.default.createFile(atPath: staging.path, contents: nil)
      let handle = try FileHandle(forWritingTo: staging)
      switch fixture {
      case .cyrillic:
        handle.write(
          Data(
            (header
              + "Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: 8bit\r\n\r\n"
              + "Привет! Это письмо в восьмибитной кодировке: ёжик, щука, ъ.\r\n"
              + "Ünïcödé ∑ ✓ 漢字\r\n").utf8))
      case .plain:
        handle.write(
          Data(
            (header + "Content-Type: text/plain; charset=us-ascii\r\n\r\nPlain body \(index).\r\n")
              .utf8))
      case .large(let megabytes, _):
        handle.write(
          Data(
            (header + "Content-Type: multipart/mixed; boundary=\"b\"\r\n\r\n--b\r\n"
              + "Content-Type: text/plain; charset=utf-8\r\n\r\nSee the attachment.\r\n--b\r\n"
              + "Content-Type: application/octet-stream\r\n"
              + "Content-Transfer-Encoding: base64\r\n\r\n").utf8))
        let alphabet = Array(
          "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
        var chunk = Data()
        var line = 0
        let lines = megabytes * 1_048_576 / 78
        while line < lines {
          var bytes = [UInt8](repeating: 0, count: 78)
          for column in 0..<76 { bytes[column] = alphabet[(line &* 31 &+ column &* 7) % 64] }
          bytes[76] = 13
          bytes[77] = 10
          chunk.append(contentsOf: bytes)
          line += 1
          if chunk.count >= 1_048_576 {
            handle.write(chunk)
            chunk.removeAll(keepingCapacity: true)
          }
        }
        chunk.append(contentsOf: Array("--b--\r\n".utf8))
        handle.write(chunk)
      }
      try handle.close()
      let size = try fileSize(staging)
      let stamp = 1_790_000_000 + index
      let name =
        "\(stamp).M\(index)P\(ProcessInfo.processInfo.processIdentifier).bodies,S=\(size):2,"
      let url = folder.appendingPathComponent("cur/\(name)")
      try FileManager.default.moveItem(at: staging, to: url)
      try FileManager.default.setAttributes(
        [.modificationDate: fixture.received], ofItemAtPath: url.path)
      urls.append(url)
    }
    return urls
  }
}

private func fileSize(_ url: URL) throws -> Int64 {
  let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
  return (attributes[.size] as? NSNumber)?.int64Value ?? -1
}

/// Whether two files hold the same bytes, compared in chunks.
private func filesEqual(_ first: URL, _ second: URL) throws -> Bool {
  let a = try FileHandle(forReadingFrom: first)
  let b = try FileHandle(forReadingFrom: second)
  defer {
    try? a.close()
    try? b.close()
  }
  while true {
    let left = try a.read(upToCount: 1_048_576) ?? Data()
    let right = try b.read(upToCount: 1_048_576) ?? Data()
    if left != right { return false }
    if left.isEmpty { return true }
  }
}

private func fnv1a(_ data: Data) -> UInt64 {
  var hash: UInt64 = 0xcbf2_9ce4_8422_2325
  data.withUnsafeBytes { buffer in
    for byte in buffer {
      hash ^= UInt64(byte)
      hash = hash &* 0x0000_0100_0000_01b3
    }
  }
  return hash
}

// MARK: Engine

/// An engine on a store file and bodies directory of their own, signed in as alice.
private struct BodySetup {
  let container: URL
  let engine: MailEngine
  let account: Account

  init(server: EngineTestServer, observer: BodyObserver, policy: SyncPolicy) async throws {
    container = FileManager.default.temporaryDirectory.appendingPathComponent(
      "engine-bodies-\(UUID().uuidString)")
    let database = try MailDatabase.open(at: container.appendingPathComponent("mail.sqlite"))
    let credentials = InMemoryCredentialStore()
    let imap = MailEngine.imapProviderFactory(
      credentialStore: credentials,
      options: IMAPProvider.Options(
        connectTimeout: .seconds(10), commandInactivityTimeout: .seconds(30)))
    engine = MailEngine(
      database: database, credentialStore: credentials,
      providerFactory: { BodyObservedProvider(base: imap($0), observer: observer) },
      policy: policy, bodiesDirectory: container.appendingPathComponent("Bodies"))
    account = server.account(server.alice)
    try await engine.addAccount(account, secret: .password(server.alice.password))
  }

  func remove() { try? FileManager.default.removeItem(at: container) }

  var temporaryFiles: [String] {
    let bodies = container.appendingPathComponent("Bodies")
    let paths = (try? FileManager.default.subpathsOfDirectory(atPath: bodies.path)) ?? []
    return paths.filter { $0.hasSuffix(".tmp") }
  }

  func messageID(uid: UInt32, in mailbox: String) async throws -> MessageID {
    let summary = try #require(
      try await engine.database.mailboxes(of: account.id).first { $0.mailbox.path == mailbox })
    let page = try await engine.database.messages(in: summary.id, limit: 100)
    return try #require(page.messages.first { $0.header.uid == uid }).id
  }

  /// The stored bodies of a mailbox, by UID (asked for through the engine: stored ones only).
  func storedBodies(in mailbox: String) async throws -> [UInt32: MessageBody] {
    let summary = try #require(
      try await engine.database.mailboxes(of: account.id).first { $0.mailbox.path == mailbox })
    let page = try await engine.database.messages(in: summary.id, limit: 100)
    var bodies: [UInt32: MessageBody] = [:]
    for message in page.messages where message.bodyState == .downloaded {
      bodies[message.header.uid] = try await engine.body(of: message.id)
    }
    return bodies
  }
}

// MARK: Observing body fetches

/// Counts body fetches and their bytes, and kills the server's sessions once, after the first
/// chunk of a chosen message's body.
private final class BodyObserver: Sendable {
  private struct State {
    var fetches: [String] = []
    var completed = 0
    var bytes: Int64 = 0
    var first: ContinuousClock.Instant?
    var last: ContinuousClock.Instant?
    var killed = false
  }

  private let state = Mutex(State())
  private let target: (mailbox: String, uid: UInt32)?
  private let kill: @Sendable () -> Void

  init(killing target: (String, UInt32)?, _ kill: @escaping @Sendable () -> Void) {
    self.target = target.map { (mailbox: $0.0, uid: $0.1) }
    self.kill = kill
  }

  func fetches(of uid: UInt32, in mailbox: String) -> Int {
    state.withLock { $0.fetches.filter { $0 == "\(mailbox) \(uid)" }.count }
  }

  /// The body fetches that completed: how many, their megabytes, and the time from the start
  /// of the first to the end of the last.
  var completedStatistics: (count: Int, megabytes: Double, seconds: Double) {
    state.withLock { state in
      let elapsed = state.first.flatMap { first in state.last.map { $0 - first } } ?? .zero
      let seconds =
        Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
      return (state.completed, Double(state.bytes) / 1_048_576, max(seconds, 0.001))
    }
  }

  fileprivate func started(_ mailbox: String, _ uid: UInt32) {
    state.withLock { state in
      state.fetches.append("\(mailbox) \(uid)")
      if state.first == nil { state.first = .now }
    }
  }

  fileprivate func chunk(_ mailbox: String, _ uid: UInt32) {
    let killNow = state.withLock { state -> Bool in
      guard let target, target.mailbox == mailbox, target.uid == uid, !state.killed else {
        return false
      }
      state.killed = true
      return true
    }
    if killNow { kill() }
  }

  fileprivate func completed(_ bytes: Int64) {
    state.withLock { state in
      state.completed += 1
      state.bytes += bytes
      state.last = .now
    }
  }
}

private struct BodyObservedProvider: MailProvider {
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

  let base: any MailProvider
  let observer: BodyObserver

  func openSession() async throws -> any MailProviderSession {
    BodyObservedSession(base: try await base.openSession(), observer: observer)
  }
}

private final class ChunkIterator: @unchecked Sendable {
  private var iterator: ProviderStream<Data>.AsyncIterator

  init(_ iterator: ProviderStream<Data>.AsyncIterator) { self.iterator = iterator }

  // Read by one task at a time, as the stream contract requires.
  func next() async throws -> Data? {
    var current = iterator
    defer { iterator = current }
    return try await current.next()
  }
}

private struct BodyObservedSession: MailProviderSession {
  func appendMessage(
    from file: URL, to mailbox: String, flags: MessageFlags, receivedDate: Date?
  ) async throws -> NewUID {
    try await base.appendMessage(
      from: file, to: mailbox, flags: flags, receivedDate: receivedDate)
  }

  let base: any MailProviderSession
  let observer: BodyObserver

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
    observer.started(mailbox, uid)
    let observer = observer
    let bytes = Mutex<Int64>(0)
    let result = try await base.fetchBody(in: mailbox, validity: validity, uid: uid) { stream in
      let chunks = ChunkIterator(stream.makeAsyncIterator())
      let watched = ProviderStream<Data> {
        let chunk = try await chunks.next()
        if let chunk {
          bytes.withLock { $0 += Int64(chunk.count) }
          observer.chunk(mailbox, uid)
        }
        return chunk
      }
      return try await body(watched)
    }
    observer.completed(bytes.withLock { $0 })
    return result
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

// MARK: Memory

/// Samples the process's memory footprint on a thread of its own until stopped.
private final class FootprintSampler: @unchecked Sendable {
  private let lock = NSLock()
  private var running = true
  private var peak: UInt64 = 0
  private let baseline: UInt64?
  private let done = DispatchSemaphore(value: 0)

  init() {
    baseline = Self.footprint()
    guard baseline != nil else {
      done.signal()
      return
    }
    let thread = Thread { [self] in
      while lock.withLock({ running }) {
        if let value = Self.footprint() { lock.withLock { peak = max(peak, value) } }
        usleep(2_000)
      }
      done.signal()
    }
    thread.start()
  }

  /// Stops sampling; the footprint before and at its peak, in megabytes, when it can be read.
  func stop() -> (baseline: Double, peak: Double)? {
    lock.withLock { running = false }
    done.wait()
    guard let baseline else { return nil }
    if let value = Self.footprint() { lock.withLock { peak = max(peak, value) } }
    let top = lock.withLock { peak }
    return (Double(baseline) / 1_048_576, Double(max(top, baseline)) / 1_048_576)
  }

  private static func footprint() -> UInt64? {
    #if canImport(Darwin)
      var info = task_vm_info_data_t()
      var count = mach_msg_type_number_t(
        MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
      let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
          task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
      }
      return result == KERN_SUCCESS ? info.phys_footprint : nil
    #else
      return nil
    #endif
  }
}
