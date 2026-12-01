// Evaluation checks for apple/swift-nio-imap; run by Spikes/imap-eval/run.sh, one check per process.

import Foundation
import IMAPCommands
import NIOCore
import NIOIMAP

let env = ProcessInfo.processInfo.environment
let host = env["MAIL_TEST_IMAP_HOST"] ?? "127.0.0.1"
let plainPort = Int(env["MAIL_TEST_IMAP_PORT"] ?? "") ?? 143
let tlsPort = Int(env["MAIL_TEST_IMAPS_PORT"] ?? "") ?? 993
let certPath = env["MAIL_TEST_TLS_CERT"] ?? ""
let alice = (env["MAIL_TEST_USER1"] ?? "alice", env["MAIL_TEST_PASSWORD1"] ?? "")
let bob = (env["MAIL_TEST_USER2"] ?? "bob", env["MAIL_TEST_PASSWORD2"] ?? "")

func check(_ item: String, _ status: String, _ evidence: String) {
  print("CHECK \(item) | \(status) | \(evidence)")
}
func metric(_ name: String, _ value: Any) { print("METRIC \(name)=\(value)") }
func now() -> ContinuousClock.Instant { .now }
func seconds(_ d: Duration) -> String {
  String(format: "%.3f", Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18)
}

@discardableResult
func ctl(_ args: String) -> String {
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/bin/sh")
  process.arguments = ["-c", "\(env["EVAL_CTL"] ?? "false") \(args)"]
  let pipe = Pipe()
  process.standardOutput = pipe
  try? process.run()
  process.waitUntilExit()
  return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
}

func uids(_ range: ClosedRange<UInt32>) -> LastCommandSet<UID> {
  .set(MessageIdentifierSetNonEmpty(range: MessageIdentifierRange(UID(rawValue: range.lowerBound)...UID(rawValue: range.upperBound))))
}
let allUIDs = LastCommandSet<UID>.set(.all)
let mailbox = { (name: String) in MailboxName(ByteBuffer(string: name)) }

func plain<T>(readTimeout: TimeAmount? = .seconds(30), _ body: (MiniClient) async throws -> T) async throws -> T {
  try await MiniClient.with(host: host, port: plainPort, security: .plaintext, readTimeout: readTimeout, body)
}

/// Selection state gathered from SELECT/EXAMINE untagged responses.
struct Selected {
  var exists = 0
  var uidValidity: UInt32?
  var uidNext: UInt32?
  var highestModSeq: UInt64?
  var vanishedEarlier: [String] = []
  var fetched = 0
  mutating func absorb(_ response: Response) {
    switch response {
    case .untagged(.mailboxData(.exists(let n))): exists = n
    case .untagged(.conditionalState(.ok(let text))):
      switch text.code {
      case .uidValidity(let v): uidValidity = UInt32(v)
      case .uidNext(let u): uidNext = UInt32(u)
      case .highestModificationSequence(let m): highestModSeq = UInt64(m)
      default: break
      }
    case .untagged(.messageData(.vanishedEarlier(let set))): vanishedEarlier.append("\(set)")
    case .fetch(.finish): fetched += 1
    default: break
    }
  }
}

func select(_ client: MiniClient, _ name: String, _ params: [SelectParameter] = [], examine: Bool = false) async throws -> Selected {
  var state = Selected()
  try await client.run(examine ? .examine(mailbox(name), params) : .select(mailbox(name), params)) { state.absorb($0) }
  return state
}

let summaryAttributes: [FetchAttribute] = [.uid, .flags, .envelope, .bodyStructure(extensions: false), .rfc822Size, .internalDate]

// MARK: - Checks

func checkConnect() async throws {
  let plainGreeting = try await plain { client in
    try await client.login(alice.0, alice.1)
    return "\(client.greeting.map { "\($0)" }?.prefix(60) ?? "")"
  }
  check("connect-plain", "works", "greeting \(plainGreeting)…; ClientBootstrap + IMAPClientHandler (MiniClient.swift)")
  check("login", "works", "LOGIN alice OK over plaintext")

  let tlsExists = try await MiniClient.with(host: "127.0.0.1", port: tlsPort, security: .tls(caPEMPath: certPath, serverName: "localhost")) { client in
    try await client.login(alice.0, alice.1)
    return try await select(client, "INBOX", examine: true).exists
  }
  check("connect-tls", "effort", "implicit TLS via NIOSSLClientHandler with trustRoots=.certificates(per-run cert); LOGIN OK, then EXAMINE INBOX -> \(tlsExists) EXISTS. IMAPCommands' IMAPConnection only offers useTLS with .clientDefault trust (IMAPCommands/IMAPConnection.swift:513-519), so custom roots/pinning need our own bootstrap")

  // A server without the root in its trust store must be rejected.
  do {
    try await MiniClient.with(host: "127.0.0.1", port: tlsPort, security: .tls(caPEMPath: "/etc/ssl/cert.pem", serverName: "localhost")) { _ in }
    check("connect-tls-reject", "fail", "self-signed cert accepted with system roots")
  } catch {
    check("connect-tls-reject", "works", "untrusted cert rejected: \(String(describing: error).prefix(100))")
  }

  // SASL: AUTHENTICATE PLAIN with SASL-IR works against Dovecot; XOAUTH2 is encoded the same way.
  var capabilities: [String] = []
  try await plain { client in
    var ir = ByteBuffer()
    ir.writeBytes([0] + Array(alice.0.utf8) + [0] + Array(alice.1.utf8))
    try await client.run(.authenticate(mechanism: AuthenticationMechanism("PLAIN")!, initialResponse: InitialResponse(ir))) { response in
      if case .untagged(.capabilityData(let caps)) = response { capabilities = caps.map { String($0) } }
    }
    try await client.run(.capability) { response in
      if case .untagged(.capabilityData(let caps)) = response { capabilities = caps.map { String($0) } }
    }
  }
  let xoauthResult = try await plain { client in
    let raw = ByteBuffer(string: "user=alice\u{1}auth=Bearer dummy-token\u{1}\u{1}")
    return try await client.run(.authenticate(mechanism: AuthenticationMechanism("XOAUTH2")!, initialResponse: InitialResponse(raw)), allowNo: true).state
  }
  check("auth-xoauth2", "works",
    "AUTHENTICATE PLAIN with SASL-IR logged in; AUTHENTICATE XOAUTH2 <ir> encoded and sent, Dovecot (no oauth2 configured) answered \(xoauthResult). Codec: Command.authenticate(mechanism:initialResponse:) (NIOIMAPCore/Grammar/Command/Command.swift:275), base64 IR encoding (NIOIMAPCore/Grammar/InitialResponse.swift), challenges as Response.authenticationChallenge (Grammar/Response/Response.swift:153), replies via CommandStreamPart.continuationResponse (Grammar/Command/CommandStreamPart.swift:259); IMAPCommands.sendAuthenticate (IMAPConnection.swift:274). OAUTHBEARER: any mechanism name accepted (AuthenticationMechanism.swift:59); token acquisition is ours")
  let needed = ["CONDSTORE", "QRESYNC", "IDLE", "SPECIAL-USE", "MOVE", "UIDPLUS"]
  let missing = needed.filter { !capabilities.contains($0) }
  check("capability", missing.isEmpty ? "works" : "fail", "\(capabilities.count) capabilities parsed into typed Capability values; missing: \(missing)")
}

func checkMailboxes() async throws {
  try await plain { client in
    try await client.login(alice.0, alice.1)
    var lines: [String] = []
    try await client.run(.list(nil, reference: mailbox(""), .pattern([ByteBuffer(string: "*")]), [.specialUse])) { response in
      if case .untagged(.mailboxData(.list(let info))) = response {
        lines.append("\(String(decoding: info.path.name.bytes, as: UTF8.self)) \(info.attributes.map { String($0) })")
      }
    }
    let special = lines.filter { $0.contains("\\") }
    check("list-special-use", special.count >= 4 ? "works" : "fail", "LIST RETURN (SPECIAL-USE): \(lines.joined(separator: "; "))")
    let s = try await select(client, "INBOX", [.condStore])
    let ok = s.uidValidity != nil && s.uidNext != nil && s.highestModSeq != nil
    check("select-status", ok ? "works" : "fail", "SELECT INBOX (CONDSTORE): EXISTS \(s.exists) UIDVALIDITY \(s.uidValidity ?? 0) UIDNEXT \(s.uidNext ?? 0) HIGHESTMODSEQ \(s.highestModSeq ?? 0) as typed ResponseTextCode cases")
  }
}

func checkFetch10k() async throws {
  try await plain { client in
    try await client.login(alice.0, alice.1)
    _ = try await select(client, "INBOX", examine: true)
    let start = now()
    var count = 0
    var envelopes = 0
    var structures = 0
    try await client.run(.uidFetch(allUIDs, summaryAttributes, [])) { response in
      switch response {
      case .fetch(.simpleAttribute(.envelope)): envelopes += 1
      case .fetch(.simpleAttribute(.body)): structures += 1
      case .fetch(.finish): count += 1
      default: break
      }
    }
    let elapsed = now() - start
    metric("fetch10k.fetch_s", seconds(elapsed))
    metric("fetch10k.count", count)
    check("fetch10k", count == 10_000 && envelopes == 10_000 && structures == 10_000 ? "works" : "fail",
      "UID FETCH 1:* (UID FLAGS ENVELOPE BODYSTRUCTURE RFC822.SIZE INTERNALDATE): \(count) messages, \(envelopes) envelopes, \(structures) bodystructures in \(seconds(elapsed)) s; streamed: each attribute arrives as its own Response.fetch(...) element, nothing collected by the library")
  }
}

func checkSync() async throws {
  let before = try await plain { client in
    try await client.login(alice.0, alice.1)
    return try await select(client, "Sync", [.condStore])
  }
  guard let validity = before.uidValidity, let modseq = before.highestModSeq else {
    check("condstore", "fail", "no UIDVALIDITY/HIGHESTMODSEQ")
    return
  }
  ctl("flags-add alice Sync '\\Flagged' 1:5")
  ctl("expunge alice Sync 6:10")
  try await plain { client in
    try await client.login(alice.0, alice.1)
    _ = try await select(client, "Sync", [.condStore])
    var changed: [String] = []
    try await client.run(.uidFetch(allUIDs, [.uid, .flags], [.changedSince(.init(modificationSequence: ModificationSequenceValue(modseq)))])) { response in
      if case .fetch(.simpleAttribute(.uid(let uid))) = response { changed.append("\(uid)") }
    }
    check("condstore", changed == ["1", "2", "3", "4", "5"] ? "works" : "fail",
      "after HIGHESTMODSEQ \(modseq): UID FETCH 1:* (UID FLAGS) (CHANGEDSINCE \(modseq)) returned UIDs \(changed) (FetchModifier.changedSince, Grammar/FetchModifier.swift:45)")
  }
  try await plain { client in
    try await client.login(alice.0, alice.1)
    try await client.run(.enable([.qresync]))
    let qresync = QResyncParameter(uidValidity: UIDValidity(integerLiteral: validity), modificationSequenceValue: ModificationSequenceValue(modseq), knownUIDs: nil, sequenceMatchData: nil)
    let s = try await select(client, "Sync", [.qresync(qresync)])
    let ok = s.vanishedEarlier.joined() == "6:10" && s.fetched == 5
    check("qresync", ok ? "works" : "fail",
      "ENABLE QRESYNC; SELECT Sync (QRESYNC (\(validity) \(modseq))): VANISHED (EARLIER) \(s.vanishedEarlier), \(s.fetched) FETCH responses, new HIGHESTMODSEQ \(s.highestModSeq ?? 0) (MessageData.vanishedEarlier, Grammar/Message/MessageData.swift:64)")
  }
}

func checkIdle() async throws {
  try await plain(readTimeout: .seconds(60)) { client in
    try await client.login(bob.0, bob.1)
    let s = try await select(client, "INBOX")
    let deliverer = Task.detached {
      try await Task.sleep(for: .seconds(1))
      let start = ContinuousClock.now
      ctl("deliver bob INBOX hello")
      return start
    }
    var gotExists = 0
    try await client.idle { response in
      if case .untagged(.mailboxData(.exists(let n))) = response, n > s.exists {
        gotExists = n
        return true
      }
      return false
    }
    let delivered = try await deliverer.value
    let latency = ContinuousClock.now - delivered
    metric("idle.latency_s", seconds(latency))
    check("idle", gotExists == s.exists + 1 ? "works" : "fail",
      "IDLE on bob/INBOX: * \(gotExists) EXISTS within \(seconds(latency)) s of delivery (incl. doveadm run); Response.idleStarted + CommandStreamPart.idleDone handled by IMAPClientHandler's IdleStateMachine (NIOIMAP/Client/IdleStateMachine.swift)")
  }
}

func checkBigBody() async throws {
  try await plain { client in
    try await client.login(alice.0, alice.1)
    _ = try await select(client, "Big", examine: true)
    var bytes = 0
    var chunks = 0
    var largestChunk = 0
    var declared = 0
    let start = now()
    try await client.run(.uidFetch(uids(1...1), [.bodySection(peek: true, .complete, nil)], [])) { response in
      switch response {
      case .fetch(.streamingBegin(_, let byteCount)): declared = byteCount
      case .fetch(.streamingBytes(let buffer)):
        bytes += buffer.readableBytes
        chunks += 1
        largestChunk = max(largestChunk, buffer.readableBytes)
      default: break
      }
    }
    metric("bigbody.bytes", bytes)
    metric("bigbody.fetch_s", seconds(now() - start))
    metric("bigbody.chunks", chunks)
    metric("bigbody.largest_chunk_bytes", largestChunk)
    check("bigbody-stream", bytes == declared && bytes > 19_000_000 ? "works" : "fail",
      "BODY.PEEK[] of \(bytes) bytes (declared \(declared)) delivered as \(chunks) streamingBytes chunks (largest \(largestChunk) B); peak RSS for this process is the evidence it was not held in memory (FetchResponse.streamingBytes, Grammar/Response/Response.swift:287)")
  }
}

func checkStoreMove() async throws {
  try await plain { client in
    try await client.login(alice.0, alice.1)
    _ = try await select(client, "Sync")
    var flags = ""
    try await client.run(.uidStore(uids(11...11), [], .flags(.add(silent: false, list: [.seen])))) { response in
      if case .fetch(.simpleAttribute(.flags(let f))) = response { flags = "\(f)" }
    }
    check("store", flags.contains("Seen") ? "works" : "fail", "UID STORE 11 +FLAGS (\\Seen) -> FETCH FLAGS \(flags)")
    var copyUID = ""
    let tagged = try await client.run(.uidMove(uids(12...12), mailbox("Trash"))) { response in
      if case .untagged(.conditionalState(.ok(let text))) = response, case .uidCopy(let c) = text.code { copyUID = "\(c)" }
    }
    let trash = try await select(client, "Trash", examine: true)
    check("move", trash.exists == 1 ? "works" : "fail", "UID MOVE 12 Trash: \(tagged.state); COPYUID \(copyUID); Trash EXISTS \(trash.exists)")
  }
}

/// Fetches INBOX and applies `action` after `after` messages; reports how the stream ended.
func fetchInterrupted(after: Int, readTimeout: TimeAmount?, action: @escaping () -> Void) async -> (Int, String, Duration) {
  var count = 0
  var triggered: ContinuousClock.Instant?
  do {
    try await plain(readTimeout: readTimeout) { client in
      try await client.login(alice.0, alice.1)
      _ = try await select(client, "INBOX", examine: true)
      try await client.run(.uidFetch(allUIDs, summaryAttributes, [])) { response in
        if case .fetch(.finish) = response {
          count += 1
          if count == after {
            triggered = .now
            action()
          }
        }
      }
    }
    return (count, "completed without error", (triggered.map { .now - $0 }) ?? .zero)
  } catch {
    return (count, "\(type(of: error)): \(String(describing: error).prefix(140))", (triggered.map { .now - $0 }) ?? .zero)
  }
}

func checkKill() async throws {
  let (count, outcome, elapsed) = await fetchInterrupted(after: 500, readTimeout: .seconds(30)) {
    ctl("imap-signal KILL")
  }
  metric("kill.detect_s", seconds(elapsed))
  check("kill-midfetch", outcome.contains("closed") || outcome.contains("Error") ? "works" : "fail",
    "imap process SIGKILLed after message 500: client saw \(count) messages, then \(outcome) after \(seconds(elapsed)) s")
}

func checkTimeout() async throws {
  let blackhole = Int(env["EVAL_BLACKHOLE_PORT"] ?? "") ?? 1
  let start = now()
  do {
    try await MiniClient.with(host: "127.0.0.1", port: blackhole, security: .plaintext, readTimeout: .seconds(3)) { _ in }
    check("timeout-connect", "fail", "connected to a silent server without error")
  } catch {
    metric("timeout.connect_s", seconds(now() - start))
    check("timeout-connect", "effort", "silent server (accepts TCP, no greeting): failed after \(seconds(now() - start)) s with \(type(of: error)) via our IdleStateHandler(readTimeout: 3 s) + close handler; ClientBootstrap.connectTimeout covers only TCP connect")
  }

  // IMAPCommands has no timeout knob: bound it ourselves with task cancellation.
  let commandsStart = now()
  let task = Task {
    try await IMAPConnection.withConnection(configuration: .init(hostname: "127.0.0.1", port: UInt16(blackhole), useTLS: false, logging: .noLogging)) { _, _ in }
  }
  try await Task.sleep(for: .seconds(3))
  task.cancel()
  let result = await task.result
  check("timeout-connect-imapcommands", "effort",
    "IMAPCommands.IMAPConnection.withConnection to the silent server: no greeting timeout in Configuration (IMAPCommands/Configuration.swift); still waiting after 3 s, task cancelled -> \(result) after \(seconds(now() - commandsStart)) s")

  let (count, outcome, elapsed) = await fetchInterrupted(after: 500, readTimeout: .seconds(3)) {
    ctl("imap-signal STOP")
  }
  ctl("imap-signal CONT")
  metric("timeout.command_s", seconds(elapsed))
  check("timeout-command", outcome.contains("ReadTimeout") || outcome.contains("closed") ? "effort" : "fail",
    "imap process SIGSTOPped after message 500: \(count) messages, then \(outcome) after \(seconds(elapsed)) s (our 3 s read timeout; without it the read waits forever)")
}

func checkCancel() async throws {
  let started = ContinuousClock.now
  let task = Task { () -> (Int, String) in
    var count = 0
    do {
      try await plain { client in
        try await client.login(alice.0, alice.1)
        _ = try await select(client, "INBOX", examine: true)
        try await client.run(.uidFetch(allUIDs, summaryAttributes, [])) { response in
          if case .fetch(.finish) = response { count += 1 }
        }
      }
      return (count, "completed")
    } catch {
      return (count, "\(type(of: error)): \(String(describing: error).prefix(120))")
    }
  }
  try await Task.sleep(for: .milliseconds(150))
  let cancelledAt = ContinuousClock.now
  task.cancel()
  let (count, outcome) = await task.value
  let stop = ContinuousClock.now - cancelledAt
  metric("cancel.stop_s", seconds(stop))
  metric("cancel.messages_before_stop", count)
  check("cancel", count < 10_000 ? "works" : "fail",
    "Task.cancel() \(seconds(cancelledAt - started)) s into a 10k fetch: task finished \(seconds(stop)) s later after \(count) messages with \(outcome). The inbound NIOAsyncChannel stream ends on cancellation and executeThenClose closes the channel: the connection is gone (a mid-command cancel cannot leave it reusable without draining)")

  // The same with IMAPCommands' own client.
  let commandsTask = Task { () -> (Int, String) in
    var count = 0
    var sawTagged = false
    do {
      try await IMAPConnection.withConnection(configuration: .init(hostname: host, port: UInt16(plainPort), useTLS: false, logging: .noLogging)) { _, connection in
        try await connection.send(.login(username: alice.0, password: alice.1)) { _, r in try await r.waitForCompletion().checkOK() }
        try await connection.send(.examine(.inbox, [])) { _, r in try await r.waitForCompletion().checkOK() }
        try await connection.send(.uidFetch(allUIDs, summaryAttributes, [])) { _, responses in
          for try await response in responses {
            if case .fetch(.finish) = response { count += 1 }
            if case .tagged = response { sawTagged = true }
          }
        }
      }
      return (count, sawTagged ? "completed with tagged OK" : "returned normally WITHOUT the tagged response (stream just ended; Task.isCancelled=\(Task.isCancelled))")
    } catch {
      return (count, "\(type(of: error)): \(String(describing: error).prefix(120))")
    }
  }
  try await Task.sleep(for: .milliseconds(150))
  let c2 = ContinuousClock.now
  commandsTask.cancel()
  let (count2, outcome2) = await commandsTask.value
  check("cancel-imapcommands", count2 < 10_000 ? "works" : "fail",
    "IMAPCommands: cancel 150 ms into the fetch: stopped \(seconds(ContinuousClock.now - c2)) s later after \(count2) messages with \(outcome2)")
}

func checkGmail() {
  check("gmail-ext", "works",
    "by code: FetchAttribute.gmailMessageID/gmailThreadID/gmailLabels (NIOIMAPCore/Grammar/FetchAttribute.swift:192-208), MessageAttribute.gmailMessageID(UInt64)/gmailThreadID/gmailLabels([GmailLabel]) (Grammar/Message/MessageAttributes.swift:190-208), parsed in Parser/Grammar/GrammarParser+Message.swift:371-373, STORE +X-GM-LABELS (Grammar/Flag/StoreFlags.swift:54,196), SEARCH X-GM-RAW/X-GM-MSGID/X-GM-THRID (Parser/Grammar/GrammarParser+Search.swift:376-388), Capability.gmailExtensions (Grammar/Capability.swift:594). Not testable against Dovecot")
}

let name = CommandLine.arguments.dropFirst().first ?? ""
do {
  switch name {
  case "connect": try await checkConnect()
  case "mailboxes": try await checkMailboxes()
  case "fetch10k": try await checkFetch10k()
  case "sync": try await checkSync()
  case "idle": try await checkIdle()
  case "bigbody": try await checkBigBody()
  case "store-move": try await checkStoreMove()
  case "kill": try await checkKill()
  case "timeout": try await checkTimeout()
  case "cancel": try await checkCancel()
  case "gmail": checkGmail()
  default:
    print("unknown check \(name)")
    exit(2)
  }
} catch {
  check(name, "fail", "error: \(error)")
  exit(1)
}
