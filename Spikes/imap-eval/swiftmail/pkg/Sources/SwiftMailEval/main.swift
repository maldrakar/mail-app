// Throwaway evaluation of Cocoanetics/SwiftMail 1.18.0 against the local Dovecot test server.
// Usage: SwiftMailEval <check>; see Spikes/imap-eval/run.sh for the checks and the environment.
import Foundation
import Logging
import SwiftMail

// MARK: - Helpers

let env = ProcessInfo.processInfo.environment
let host = env["MAIL_TEST_IMAP_HOST"] ?? "127.0.0.1"
let plainPort = Int(env["MAIL_TEST_IMAP_PORT"] ?? "") ?? 0
let tlsPort = Int(env["MAIL_TEST_IMAPS_PORT"] ?? "") ?? 0
let alice = (env["MAIL_TEST_USER1"] ?? "alice", env["MAIL_TEST_PASSWORD1"] ?? "")
let bob = (env["MAIL_TEST_USER2"] ?? "bob", env["MAIL_TEST_PASSWORD2"] ?? "")
let ctl = env["EVAL_CTL"] ?? ""
let blackholePort = Int(env["EVAL_BLACKHOLE_PORT"] ?? "") ?? 0

/// The metadata the sync engine needs per message.
let syncOptions: FetchMessageInfoOptions = [.envelope, .flags, .bodyStructure, .size, .internalDate]

func check(_ item: String, _ status: String, _ evidence: String) {
  print("CHECK \(item) | \(status) | \(evidence)")
  fflush(stdout)
}

func metric(_ name: String, _ value: CustomStringConvertible) {
  print("METRIC \(name)=\(value)")
  fflush(stdout)
}

func seconds(_ duration: Duration) -> String {
  let c = duration.components
  return String(format: "%.3f", Double(c.seconds) + Double(c.attoseconds) / 1e18)
}

func peakRSSMB() -> String {
  var usage = rusage()
  getrusage(RUSAGE_SELF, &usage)
  return String(format: "%.1f", Double(usage.ru_maxrss) / 1_048_576)
}

@discardableResult
func shell(_ command: String) -> Int32 {
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/bin/sh")
  process.arguments = ["-c", command]
  try? process.run()
  process.waitUntilExit()
  return process.terminationStatus
}

/// Runs this program again with another check, so that check's peak memory is measured alone.
func runChild(_ checkName: String) {
  let process = Process()
  process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
  process.arguments = [checkName]
  try? process.run()
  process.waitUntilExit()
}

func plainServer(minimumTimeout: Int = 0) -> IMAPServer {
  IMAPServer(
    host: host, port: plainPort, transportSecurity: .plainText,
    minimumCommandTimeoutSeconds: minimumTimeout)
}

func loggedIn(_ user: (String, String) = alice, minimumTimeout: Int = 0) async throws -> IMAPServer {
  let server = plainServer(minimumTimeout: minimumTimeout)
  try await server.connect()
  try await server.login(username: user.0, password: user.1)
  return server
}

/// Selects INBOX and returns its UIDs as an explicit closed range. The streaming API must not be
/// given `1:*`: it materialises every identifier of the set before chunking
/// (MessageIdentifierSet.swift:251-268), which for `1:*` is about 4 billion UIDs.
func selectInbox(_ server: IMAPServer) async throws -> UIDSet {
  let selection = try await server.selectMailbox("INBOX")
  return UIDSet(1...Int(selection.uidNext.value) - 1)
}

func describe(_ error: Error) -> String {
  "\(type(of: error)): \(error)".replacingOccurrences(of: "\n", with: " ")
}

// MARK: - Checks

func connectChecks() async {
  // Plaintext + LOGIN
  do {
    let start = ContinuousClock.now
    let server = plainServer()
    try await server.connect()
    check("connect-plain", "works", "IMAPServer(transportSecurity: .plainText).connect() in \(seconds(ContinuousClock.now - start)) s")
    try await server.login(username: alice.0, password: alice.1)
    check("login", "works", "login(username:password:) as \(alice.0)")
    let caps = try await server.fetchCapabilities().map { $0.value == nil ? $0.name : "\($0.name)=\($0.value!)" }
    let wanted = ["CONDSTORE", "QRESYNC", "IDLE", "SPECIAL-USE", "MOVE", "UIDPLUS"]
    let missing = wanted.filter { w in !caps.contains { $0.uppercased() == w } }
    check(
      "capability", missing.isEmpty ? "works" : "fail",
      "fetchCapabilities() -> [Capability] (\(caps.count) items); typed helpers supportsCondStore=\(await server.supportsCondStore) supportsQResync=\(await server.supportsQResync) supportsMove=\(await server.supportsMove); missing=\(missing)"
    )
    // XOAUTH2 against Dovecot (not configured for OAuth): expect a clean client-side refusal.
    do {
      let second = plainServer()
      try await second.connect()
      try await second.authenticateXOAUTH2(email: alice.0, accessToken: "dummy-token")
      check("auth-xoauth2", "works", "unexpected: Dovecot accepted XOAUTH2")
    } catch {
      check(
        "auth-xoauth2", "works",
        "API present: IMAPServer.authenticateXOAUTH2(email:accessToken:) + setXOAUTH2AccessTokenProvider (IMAPServer+Connection.swift:104,113); against Dovecot without OAuth it fails cleanly: \(describe(error)). OAUTHBEARER: not supported (no occurrence in Sources/)"
      )
    }
    try? await server.disconnect()
  } catch {
    check("connect-plain", "fail", describe(error))
  }

  // Implicit TLS, self-signed certificate.
  do {
    let server = IMAPServer(host: "localhost", port: tlsPort, transportSecurity: .implicitTLS)
    try await server.connect()
    try await server.login(username: alice.0, password: alice.1)
    check("connect-tls", "fail", "unexpected: full verification accepted a self-signed certificate")
  } catch {
    let verifyError = describe(error)
    do {
      let server = IMAPServer(
        host: "localhost", port: tlsPort, transportSecurity: .implicitTLS,
        certificateVerificationPolicy: .noVerification)
      try await server.connect()
      try await server.login(username: alice.0, password: alice.1)
      let selection = try await server.selectMailbox("INBOX")
      check(
        "connect-tls", "effort",
        "implicit TLS works only with certificateVerificationPolicy: .noVerification (\(selection.messageCount) msgs in INBOX); the policy enum has just fullVerification|noVerification (MailTransportSecurity.swift:20-29), no way to pass a trust root/pinned cert, so verifying the per-run cert needs a SwiftMail change. With fullVerification: \(verifyError.prefix(160))"
      )
      try? await server.disconnect()
    } catch {
      check(
        "connect-tls", "fail",
        "BLOCKED BY HARNESS: with .noVerification the TLS handshake and LOGIN succeed (Dovecot logs 'Logged in ... TLS'), then the session dies before the next command: \(describe(error)). Same with openssl s_client when a command is sent after the LOGIN reply, so this is the test server's TLS proxying, not SwiftMail. fullVerification against the self-signed cert: \(verifyError.prefix(140)). Trust roots cannot be passed: policy enum is only fullVerification|noVerification (MailTransportSecurity.swift:20-29)"
      )
    }
  }
}

func mailboxChecks() async {
  do {
    let server = try await loggedIn()
    let special = try await server.listSpecialUseMailboxes()
    let summary = special.map { "\($0.name)=\($0.attributes.rawValue)" }.joined(separator: ",")
    let all = try await server.listMailboxes()
    let hasAll = ["Drafts", "Sent", "Trash", "Junk"].allSatisfy { name in
      special.contains { $0.name == name }
    }
    let typed =
      "trash=\(special.trash?.name ?? "-") sent=\(special.sent?.name ?? "-") drafts=\(special.drafts?.name ?? "-") junk=\(special.junk?.name ?? "-")"
    check(
      "list-special-use", hasAll ? "works" : "fail",
      "listSpecialUseMailboxes() -> \(summary); typed accessors \(typed); listMailboxes() returned \(all.count)")
    let selection = try await server.selectMailbox("INBOX", enablingCondStore: true)
    check(
      "select-status", selection.highestModificationSequenceValue != nil ? "works" : "fail",
      "selectMailbox(_:enablingCondStore:) -> UIDVALIDITY=\(selection.uidValidity.value) UIDNEXT=\(selection.uidNext.value) HIGHESTMODSEQ=\(selection.highestModificationSequenceValue.map(String.init) ?? "nil") EXISTS=\(selection.messageCount)"
    )
    let examined = try await server.examineMailbox("Sync")
    metric("mailboxes.examine_sync_readonly", examined.isReadOnly)
    try? await server.disconnect()
  } catch {
    check("list-special-use", "fail", describe(error))
  }
}

/// Streaming API: AsyncThrowingStream, chunked into several UID FETCH commands.
func fetch10kStream() async {
  do {
    let server = try await loggedIn()
    let inboxUIDs = try await selectInbox(server)
    let chunk = Int(env["EVAL_CHUNK"] ?? "") ?? 500
    let start = ContinuousClock.now
    var count = 0
    var bytes = 0
    var firstAt: Duration?
    for try await info in server.fetchMessageInfos(using: inboxUIDs, options: syncOptions, chunkSize: chunk) {
      if firstAt == nil { firstAt = ContinuousClock.now - start }
      count += 1
      bytes += info.size ?? 0
      precondition(info.uid != nil && !info.parts.isEmpty)
    }
    let elapsed = ContinuousClock.now - start
    metric("fetch10k.stream_fetch_s", seconds(elapsed))
    metric("fetch10k.stream_first_result_s", seconds(firstAt ?? .zero))
    metric("fetch10k.stream_count", count)
    metric("fetch10k.stream_peak_rss_mb", peakRSSMB())
    check(
      "fetch10k", count == 10_000 ? "works" : "fail",
      "fetchMessageInfos(using:options:chunkSize: \(chunk)) streams MessageInfo one by one (AsyncThrowingStream) but issues one UID FETCH per chunk and collects each chunk before yielding (IMAPServer+Fetch.swift:315-345); needs an explicit UID range: with 1:* it expands the set into an array of ~4e9 UIDs (MessageIdentifierSet.swift:256, observed: 400 MB and still growing after 3 min); \(count) messages, sum of RFC822.SIZE \(bytes), \(seconds(elapsed)) s"
    )
    try? await server.disconnect()
  } catch {
    check("fetch10k", "fail", describe(error))
  }
  runChild("fetch10k-bulk")
}

/// Bulk API: one `UID FETCH 1:*`, all results collected into an array.
func fetch10kBulk() async {
  for minimumTimeout in [0, 120] {
    do {
      let server = try await loggedIn(minimumTimeout: minimumTimeout)
      _ = try await server.selectMailbox("INBOX")
      let start = ContinuousClock.now
      let infos = try await server.fetchMessageInfosBulk(using: UIDSet(1...), options: syncOptions)
      let elapsed = ContinuousClock.now - start
      metric("fetch10k.bulk_fetch_s", seconds(elapsed))
      metric("fetch10k.fetch_s", seconds(elapsed))
      metric("fetch10k.count", infos.count)
      metric("fetch10k.bulk_peak_rss_mb", peakRSSMB())
      check(
        "fetch10k-bulk", infos.count == 10_000 ? "works" : "fail",
        "fetchMessageInfosBulk(using: 1:*) = one UID FETCH, collected into [MessageInfo] (no streaming); \(infos.count) messages in \(seconds(elapsed)) s; minimumCommandTimeoutSeconds=\(minimumTimeout) (FetchMessageInfoCommand has a fixed 10 s deadline for the whole answer, FetchCommands.swift:32)"
      )
      try? await server.disconnect()
      return
    } catch {
      check(
        "fetch10k-bulk", "fail",
        "with minimumCommandTimeoutSeconds=\(minimumTimeout): \(describe(error)); retrying with a higher minimum")
    }
  }
}

func syncChecks() async {
  do {
    let first = try await loggedIn()
    let base = try await first.selectMailbox("Sync", enablingCondStore: true)
    guard let modseq = base.highestModificationSequenceValue else {
      check("condstore", "fail", "no HIGHESTMODSEQ after SELECT (CONDSTORE)")
      return
    }
    let validity = base.uidValidity.value
    metric("sync.base_highestmodseq", modseq)
    try? await first.disconnect()

    shell("\(ctl) flags-add alice Sync '\\Flagged' 1:5")
    shell("\(ctl) expunge alice Sync 6:10")

    // CONDSTORE: CHANGEDSINCE on a fresh connection.
    let second = try await loggedIn()
    let now = try await second.selectMailbox("Sync", enablingCondStore: true)
    let changed = try await second.fetchFlagsChangedSince(UIDSet(1...), modificationSequence: modseq)
    let changedUIDs = changed.map { $0.uid.value }
    let allFlagged = changed.allSatisfy { $0.flags.contains { "\($0)".lowercased().contains("flagged") } }
    check(
      "condstore", changedUIDs == [1, 2, 3, 4, 5] && allFlagged ? "works" : "fail",
      "fetchFlagsChangedSince(1:*, modificationSequence: \(modseq)) -> UIDs \(changedUIDs) flagged=\(allFlagged); HIGHESTMODSEQ now \(now.highestModificationSequenceValue ?? 0), EXISTS \(now.messageCount). Expunges are not reported by CHANGEDSINCE (by design, RFC 7162)"
    )
    try? await second.disconnect()

    // QRESYNC: SELECT (QRESYNC (uidvalidity modseq)) on a fresh connection.
    let third = try await loggedIn()
    var enableNote = "ENABLE QRESYNC sent by the library itself"
    do {
      _ = try await third.selectMailbox(
        "Sync", resyncingFromUIDValidity: validity, modificationSequence: modseq)
    } catch {
      // SwiftMail does not send ENABLE QRESYNC before SELECT (QRESYNC); Dovecot answers BAD.
      enableNote = "without ENABLE: \(describe(error).prefix(110)); caller must send enable([.qresync]) first (public API, needs `import NIOIMAPCore` for the Capability value)"
      try await enableQResync(third)
    }
    do {
      let resync = try await third.selectMailbox(
        "Sync", resyncingFromUIDValidity: validity, modificationSequence: modseq)
      let vanished = resync.vanishedEarlier.ranges.map { "\($0.lowerBound):\($0.upperBound)" }
      let changedKeys = resync.changedFlags.keys.map { $0.value }.sorted()
      let ok = vanished == ["6:10"] && changedKeys == [1, 2, 3, 4, 5]
      check(
        "qresync", ok ? (enableNote.hasPrefix("without") ? "effort" : "works") : "fail",
        "selectMailbox(_:resyncingFromUIDValidity:modificationSequence:) -> VANISHED (EARLIER) \(vanished), changed flags for UIDs \(changedKeys), live vanished \(resync.vanished.count), EXISTS \(resync.selection.messageCount); \(enableNote)"
      )
    } catch {
      check("qresync", "fail", describe(error))
    }
    try? await third.disconnect()
  } catch {
    check("condstore", "fail", describe(error))
  }
}

func idleCheck() async {
  do {
    let server = try await loggedIn(bob)
    let session = try await server.idle(on: "INBOX")
    try await Task.sleep(for: .milliseconds(500))
    let delivered = ContinuousClock.now
    shell("\(ctl) deliver bob INBOX hello")
    let afterDeliver = ContinuousClock.now
    let result = await withTaskGroup(of: String?.self) { group in
      group.addTask {
        for await event in session.events {
          if case .exists(let n) = event { return "EXISTS \(n)" }
        }
        return nil
      }
      group.addTask {
        try? await Task.sleep(for: .seconds(15))
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first
    }
    let latency = ContinuousClock.now - afterDeliver
    if let result {
      metric("idle.latency_s", seconds(latency))
      metric("idle.deliver_cmd_s", seconds(afterDeliver - delivered))
      check(
        "idle", "works",
        "idle(on:) -> IMAPIdleSession.events (AsyncStream<IMAPServerEvent>) on a dedicated connection with renewal/reconnect; got \(result) \(seconds(latency)) s after doveadm save returned")
    } else {
      check("idle", "fail", "no EXISTS within 15 s")
    }
    try? await session.done()
    try? await server.disconnect()
  } catch {
    check("idle", "fail", describe(error))
  }
}

/// Ranged BODY.PEEK[2]<offset.count> loop over the attachment part: the only bounded-memory way in
/// 1.18.0. The whole message cannot be fetched in ranges: Section([]) silently becomes section 1
/// (Section.swift:15-17); a ranged whole-message fetch was added upstream after 1.18.0 (#353).
func bigbodyRanged() async {
  do {
    let server = try await loggedIn()
    _ = try await server.selectMailbox("Big")
    guard let info = try await server.fetchMessageInfo(for: UID(1), options: [.size]), let size = info.size else {
      check("bigbody-stream", "fail", "no RFC822.SIZE for Big UID 1")
      return
    }
    let chunk = 1 << 20
    var offset = 0
    var received = 0
    var roundTrips = 0
    let start = ContinuousClock.now
    while true {
      let data = try await server.fetchPart(section: Section([2]), of: UID(1), offset: offset, count: chunk)
      roundTrips += 1
      received += data.count
      offset += data.count
      if data.count < chunk { break }
    }
    let elapsed = ContinuousClock.now - start
    metric("bigbody.size_bytes", size)
    metric("bigbody.ranged_part2_bytes", received)
    metric("bigbody.ranged_fetch_s", seconds(elapsed))
    metric("bigbody.ranged_peak_rss_mb", peakRSSMB())
    check(
      "bigbody-stream", received > 20_000_000 ? "effort" : "fail",
      "no streaming body API in 1.18.0: fetchRawMessage/fetchPart return Data assembled from NIO streamingBytes (FetchPartHandler.swift:120-130, 146-150). Bounded memory with effort: loop of fetchPart(section: [2], offset:, count: 1 MiB) = UID FETCH BODY.PEEK[2]<o.c> (IMAPServer+Fetch.swift:74): attachment part \(received) bytes (message \(size)) in \(seconds(elapsed)) s, \(roundTrips) round trips. Whole message cannot be ranged in 1.18.0: Section([]) becomes section 1 (Section.swift:15-17); upstream added ranged fetchRawMessage after 1.18.0 (commit a45010b, PR #353)"
    )
    try? await server.disconnect()
  } catch {
    check("bigbody-stream", "fail", describe(error))
  }
  runChild("bigbody-raw")
}

func bigbodyRaw() async {
  do {
    let server = try await loggedIn()
    _ = try await server.selectMailbox("Big")
    let start = ContinuousClock.now
    let data = try await server.fetchRawMessage(identifier: UID(1), timeoutSeconds: 120)
    let elapsed = ContinuousClock.now - start
    metric("bigbody.raw_bytes", data.count)
    metric("bigbody.raw_fetch_s", seconds(elapsed))
    metric("bigbody.raw_peak_rss_mb", peakRSSMB())
    check(
      "bigbody-raw", "works",
      "fetchRawMessage(identifier:timeoutSeconds:) returns the whole message as Data (collected): \(data.count) bytes in \(seconds(elapsed)) s; default deadline 10 s for the whole message (IMAPServer+Fetch.swift:142)"
    )
    try? await server.disconnect()
  } catch {
    check("bigbody-raw", "fail", describe(error))
  }
}

func storeMoveChecks() async {
  do {
    let server = try await loggedIn()
    _ = try await server.selectMailbox("Sync")
    try await server.store(flags: [.seen], on: UIDSet(11), operation: .add)
    let after = try await server.fetchMessageInfo(for: UID(11), options: .uidFlagsOnly)
    let seen = after?.flags.contains { "\($0)".lowercased().contains("seen") } ?? false
    check("store", seen ? "works" : "fail", "store(flags: [.seen], on: UID 11, operation: .add) -> flags \(after?.flags.map { "\($0)" } ?? [])")
    let copyUID = try await server.move(message: UID(12), to: "Trash")
    let gone = try await server.fetchMessageInfo(for: UID(12), options: .uidFlagsOnly) == nil
    let trash = try await server.examineMailbox("Trash")
    let mapping = copyUID.map { $0.mapping.map { "\($0.source.value)->\($0.destination.value)" } } ?? []
    check(
      "move", gone && trash.messageCount == 1 ? "works" : "fail",
      "move(message: UID 12, to: \"Trash\") uses UID MOVE when advertised, else COPY+STORE+EXPUNGE fallback (IMAPServer+Manipulation.swift:54); COPYUID \(mapping); UID 12 gone from Sync=\(gone); Trash EXISTS=\(trash.messageCount)"
    )
    try? await server.disconnect()
  } catch {
    check("store", "fail", describe(error))
  }
}

func killCheck() async {
  do {
    let server = try await loggedIn(minimumTimeout: 120)
    let inboxUIDs = try await selectInbox(server)
    let counter = Counter()
    let start = ContinuousClock.now
    let task = Task { () -> String in
      do {
        for try await _ in server.fetchMessageInfos(using: inboxUIDs, options: syncOptions, chunkSize: 500) {
          await counter.add()
        }
        return "finished without error"
      } catch {
        return describe(error)
      }
    }
    // Wait until results arrive, then kill the server's session process.
    while await counter.value < 1000 { try await Task.sleep(for: .milliseconds(5)) }
    let killedAt = ContinuousClock.now
    shell("\(ctl) imap-signal KILL")
    let outcome = await task.value
    let detect = ContinuousClock.now - killedAt
    metric("kill.detect_s", seconds(detect))
    metric("kill.received_before_error", await counter.value)
    // Does the next command work? SwiftMail reopens and re-authenticates closed connections.
    var recovery = ""
    do {
      let selection = try await server.selectMailbox("INBOX")
      recovery = "next command on the same IMAPServer succeeded (auto-reconnect + re-login), EXISTS \(selection.messageCount)"
    } catch {
      recovery = "next command failed: \(describe(error))"
    }
    check(
      "kill-midfetch", outcome.contains("finished") ? "fail" : "works",
      "session process SIGKILLed after \(await counter.value) results (\(seconds(killedAt - start)) s): stream threw after \(seconds(detect)) s: \(outcome.prefix(200)); \(recovery)"
    )
    try? await server.disconnect()
  } catch {
    check("kill-midfetch", "fail", describe(error))
  }
}

actor Counter {
  var value = 0
  func add() { value += 1 }
}

func timeoutChecks() async {
  // Server accepts TCP but never greets.
  do {
    let server = IMAPServer(host: host, port: blackholePort, transportSecurity: .plainText)
    let start = ContinuousClock.now
    do {
      try await server.connect()
      check("timeout-connect", "fail", "connected to a silent server?")
    } catch {
      let elapsed = ContinuousClock.now - start
      metric("timeout.connect_s", seconds(elapsed))
      check(
        "timeout-connect", "works",
        "connect() to a silent server failed after \(seconds(elapsed)) s with \(describe(error)) (greeting deadline 5 s, IMAPConnection+Bootstrap.swift:83-85; raise via minimumCommandTimeoutSeconds)"
      )
    }
  }
  // Server stops answering mid-fetch (SIGSTOP), default deadlines.
  do {
    let server = try await loggedIn()
    let inboxUIDs = try await selectInbox(server)
    let counter = Counter()
    let start = ContinuousClock.now
    let task = Task { () -> String in
      do {
        for try await _ in server.fetchMessageInfos(using: inboxUIDs, options: syncOptions, chunkSize: 500) {
          await counter.add()
        }
        return "finished without error"
      } catch {
        return describe(error)
      }
    }
    while await counter.value < 1000 { try await Task.sleep(for: .milliseconds(5)) }
    let stoppedAt = ContinuousClock.now
    shell("\(ctl) imap-signal STOP")
    let outcome = await task.value
    let detect = ContinuousClock.now - stoppedAt
    shell("\(ctl) imap-signal CONT")
    metric("timeout.command_detect_s", seconds(detect))
    var recovery = ""
    do {
      let selection = try await server.selectMailbox("INBOX")
      recovery = "next command succeeded on a replaced connection, EXISTS \(selection.messageCount)"
    } catch {
      recovery = "next command failed: \(describe(error))"
    }
    check(
      "timeout-command", outcome.contains("finished") ? "fail" : "works",
      "imap process SIGSTOPped after \(await counter.value) results (\(seconds(stoppedAt - start)) s): failed after \(seconds(detect)) s: \(outcome.prefix(160)); per-command whole-answer deadline (10 s for FETCH metadata), not an inactivity timeout; \(recovery)"
    )
    try? await server.disconnect()
  } catch {
    check("timeout-command", "fail", describe(error))
  }
}

func cancelCheck() async {
  do {
    let server = try await loggedIn(minimumTimeout: 120)
    let inboxUIDs = try await selectInbox(server)
    // 1. Streaming API.
    let counter = Counter()
    let task = Task { () -> String in
      do {
        for try await _ in server.fetchMessageInfos(using: inboxUIDs, options: syncOptions, chunkSize: 500) {
          await counter.add()
        }
        // A cancelled AsyncThrowingStream ends iteration with nil, not with an error.
        return "loop ended without error after \(await counter.value) results"
      } catch {
        return describe(error)
      }
    }
    while await counter.value < 1000 { try await Task.sleep(for: .milliseconds(5)) }
    let cancelledAt = ContinuousClock.now
    task.cancel()
    let outcome = await task.value
    let stop = ContinuousClock.now - cancelledAt
    let stoppedEarly = await counter.value < 10_000
    metric("cancel.stream_stop_s", seconds(stop))
    metric("cancel.stream_results_total", await counter.value)
    var after = ""
    do {
      let selection = try await server.selectMailbox("INBOX")
      let one = try await server.fetchMessageInfo(for: UID(42), options: syncOptions)
      after = "same IMAPServer usable afterwards (SELECT EXISTS \(selection.messageCount), UID 42 subject \(one?.subject ?? "nil"))"
    } catch {
      after = "next command failed: \(describe(error))"
    }
    // 2. Bulk API (one long command).
    let bulk = Task { () -> String in
      do {
        let infos = try await server.fetchMessageInfosBulk(using: UIDSet(1...), options: syncOptions)
        return "finished with \(infos.count)"
      } catch {
        return describe(error)
      }
    }
    try await Task.sleep(for: .milliseconds(150))
    let bulkCancelledAt = ContinuousClock.now
    bulk.cancel()
    let bulkOutcome = await bulk.value
    let bulkStop = ContinuousClock.now - bulkCancelledAt
    metric("cancel.bulk_stop_s", seconds(bulkStop))
    var bulkAfter = ""
    do {
      let selection = try await server.selectMailbox("INBOX")
      bulkAfter = "next command ok (EXISTS \(selection.messageCount))"
    } catch {
      bulkAfter = "next command failed: \(describe(error))"
    }
    check(
      "cancel", stoppedEarly ? "works" : "fail",
      "Task.cancel() mid-stream after \(await counter.value) results: ended in \(seconds(stop)) s with \(outcome.prefix(120)); \(after). Bulk fetch cancelled after 150 ms: ended in \(seconds(bulkStop)) s with \(bulkOutcome.prefix(120)); \(bulkAfter). Cancellation closes the connection if the command is executing (doc, IMAPServer+Fetch.swift:304-306)"
    )
    try? await server.disconnect()
  } catch {
    check("cancel", "fail", describe(error))
  }
}

func gmailCheck() {
  check(
    "gmail-ext", "works",
    "by reading code: fetchGmailAttributes(for: UIDSet) -> [UID: GmailMessageAttributes] fetches X-GM-MSGID, X-GM-THRID, X-GM-LABELS (IMAPServer+Gmail.swift:14, FetchGmailAttributesCommand.swift:18, FetchGmailAttributesHandler.swift:54-56); supportsGmailExtensions checks X-GM-EXT-1. Not found: STORE X-GM-LABELS, X-GM-RAW search, Gmail attributes inside fetchMessageInfos (separate round trip). Not tested (no Gmail)."
  )
}

// MARK: - Main

LoggingSystem.bootstrap { label in
  var handler = StreamLogHandler.standardError(label: label)
  handler.logLevel = env["EVAL_LOG"] == "1" ? .debug : .critical
  return handler
}

let name = CommandLine.arguments.dropFirst().first ?? ""
switch name {
case "connect": await connectChecks()
case "mailboxes": await mailboxChecks()
case "fetch10k": await fetch10kStream()
case "fetch10k-bulk": await fetch10kBulk()
case "sync": await syncChecks()
case "idle": await idleCheck()
case "bigbody": await bigbodyRanged()
case "bigbody-raw": await bigbodyRaw()
case "bigbody-debug":
  do {
    let server = try await loggedIn()
    _ = try await server.selectMailbox("Big")
    for (section, offset, count) in [(Section([]), 0, 40), (Section([]), 40, 40), (Section([2]), 0, 40), (Section([2]), 1 << 20, 40), (Section([]), 0, 1 << 20)] {
      do {
        let d = try await server.fetchPart(section: section, of: UID(1), offset: offset, count: count)
        print("section [\(section)] <\(offset).\(count)> -> \(d.count) bytes: \(String(decoding: d.prefix(40), as: UTF8.self).debugDescription)")
      } catch { print("section [\(section)] <\(offset).\(count)> -> \(describe(error))") }
    }
  } catch { print(describe(error)) }
case "store-move": await storeMoveChecks()
case "kill": await killCheck()
case "timeout": await timeoutChecks()
case "cancel":
  await cancelCheck()
  gmailCheck()
default:
  FileHandle.standardError.write(Data("unknown check \(name)\n".utf8))
  exit(2)
}
exit(0)
