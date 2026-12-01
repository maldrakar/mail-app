import Foundation
import MailModel
import NIOCore
import NIOIMAP

// MARK: - Authentication

extension IMAPConnection {
  /// Signs in, then reads the capabilities again (servers announce more after sign-in).
  ///
  /// The mechanism is chosen from the capabilities: see ``IMAPCredentials``. A refusal throws
  /// ``IMAPError/authenticationFailed(_:)`` and leaves the connection usable, unauthenticated.
  ///
  /// - Throws: ``IMAPError/authenticationFailed(_:)``,
  ///   ``IMAPError/noUsableAuthenticationMechanism(_:)``, or a connection error.
  public func authenticate(_ credentials: IMAPCredentials) async throws {
    let text: ResponseText
    switch credentials {
    case .password(let username, let password):
      if capabilities.contains("AUTH=PLAIN") {
        text = try await sasl(
          "PLAIN", initialResponse: SASL.plain(username: username, password: password),
          failureReply: [])
      } else if !capabilities.contains("LOGINDISABLED") {
        text = try await login(username: username, password: password)
      } else {
        throw IMAPError.noUsableAuthenticationMechanism(
          "the server disables LOGIN and does not offer AUTH=PLAIN")
      }
    case .oauth2(let username, let accessToken):
      if capabilities.contains("AUTH=OAUTHBEARER") {
        let response = SASL.oauthBearer(
          username: username, accessToken: accessToken, host: configuration.host,
          port: configuration.port)
        text = try await sasl("OAUTHBEARER", initialResponse: response, failureReply: [0x01])
      } else if capabilities.contains("AUTH=XOAUTH2") {
        let response = SASL.xoauth2(username: username, accessToken: accessToken)
        text = try await sasl("XOAUTH2", initialResponse: response, failureReply: [])
      } else {
        throw IMAPError.noUsableAuthenticationMechanism(
          "the server offers neither AUTH=OAUTHBEARER nor AUTH=XOAUTH2")
      }
    }
    isAuthenticated = true
    if case .capability = text.code {
      // The tagged OK carried the new capabilities.
    } else {
      try await refreshCapabilities()
    }
  }

  private func login(username: String, password: String) async throws -> ResponseText {
    do {
      return try await run(.login(username: username, password: password), name: "LOGIN")
    } catch IMAPError.commandFailed(_, let response) {
      throw IMAPError.authenticationFailed(response)
    }
  }

  /// Runs AUTHENTICATE with an initial response (sent inline with SASL-IR, otherwise after the
  /// server's first empty challenge). A later challenge means the server refused (it carries an
  /// error description); it is answered with `failureReply` so the server can end the exchange.
  private func sasl(
    _ mechanism: String, initialResponse: [UInt8], failureReply: [UInt8]
  ) async throws -> ResponseText {
    let inline = capabilities.contains("SASL-IR")
    let initial = InitialResponse(ByteBuffer(bytes: initialResponse))
    let tag = try send(
      .authenticate(
        mechanism: AuthenticationMechanism(mechanism)!, initialResponse: inline ? initial : nil))
    var sentInitial = inline
    while true {
      let response = try await nextResponse()
      switch response {
      case .authenticationChallenge:
        let reply = sentInitial ? failureReply : initialResponse
        sentInitial = true
        write(.continuationResponse(ByteBuffer(bytes: reply)))
      case .tagged(let tagged):
        do {
          return try complete(tagged, tag: tag, name: "AUTHENTICATE \(mechanism)")
        } catch IMAPError.commandFailed(_, let response) where response.status == .no {
          throw IMAPError.authenticationFailed(response)
        }
      default:
        continue
      }
    }
  }
}

/// SASL initial responses (raw bytes; the codec Base64-encodes them).
enum SASL {
  /// RFC 4616: `authzid NUL authcid NUL password`, with an empty authorization identity.
  static func plain(username: String, password: String) -> [UInt8] {
    [0] + Array(username.utf8) + [0] + Array(password.utf8)
  }

  /// Google's and Microsoft's XOAUTH2: `user=<user>^Aauth=Bearer <token>^A^A`.
  static func xoauth2(username: String, accessToken: String) -> [UInt8] {
    Array("user=\(username)\u{1}auth=Bearer \(accessToken)\u{1}\u{1}".utf8)
  }

  /// RFC 7628 OAUTHBEARER: a GS2 header with the user name, then host, port and bearer token as
  /// ^A-separated key-value pairs.
  static func oauthBearer(username: String, accessToken: String, host: String, port: Int)
    -> [UInt8]
  {
    // RFC 5801 saslname: "," and "=" are escaped.
    let name = username.replacingOccurrences(of: "=", with: "=3D")
      .replacingOccurrences(of: ",", with: "=2C")
    return Array(
      "n,a=\(name),\u{1}host=\(host)\u{1}port=\(port)\u{1}auth=Bearer \(accessToken)\u{1}\u{1}"
        .utf8)
  }
}

// MARK: - Mailboxes

extension IMAPConnection {
  /// Lists every mailbox (`LIST "" "*"`, with `RETURN (SPECIAL-USE)` when the server has
  /// SPECIAL-USE and LIST-EXTENDED; servers with SPECIAL-USE return the attributes in a plain
  /// LIST too).
  ///
  /// Names are decoded from modified UTF-7 to Unicode; the name `INBOX` is normalised to upper
  /// case in any spelling (only the mailbox itself, not its children). Roles come from the
  /// SPECIAL-USE attributes (`\Sent`, `\Drafts`, `\Trash`, `\Junk`, `\Archive`, `\All`,
  /// `\Flagged`); INBOX gets ``MailModel/MailboxRole/inbox``.
  public func listMailboxes() async throws -> [IMAPMailbox] {
    let specialUse =
      capabilities.contains("SPECIAL-USE") && capabilities.contains("LIST-EXTENDED")
    var result: [IMAPMailbox] = []
    var raw: [String: [UInt8]] = [:]
    try await run(
      .list(
        nil, reference: MailboxName(ByteBuffer()),
        .mailbox(ByteBuffer(string: "*")), specialUse ? [.specialUse] : []),
      name: "LIST"
    ) { response in
      guard case .untagged(.mailboxData(.list(let info))) = response else { return }
      let mailbox = Self.mailbox(info)
      raw[mailbox.descriptor.path] = info.path.name.bytes
      result.append(mailbox)
    }
    rawMailboxNames = raw
    return result
  }

  static func mailbox(_ info: MailboxInfo) -> IMAPMailbox {
    let bytes = info.path.name.bytes
    var path = ModifiedUTF7.decodeLeniently(bytes)
    let isInbox = path.uppercased() == "INBOX"
    if isInbox { path = "INBOX" }
    let attributes = Set(info.attributes.map { String($0) })
    let lowered = Set(attributes.map { $0.lowercased() })
    let role: MailboxRole =
      if isInbox {
        .inbox
      } else if lowered.contains("\\sent") {
        .sent
      } else if lowered.contains("\\drafts") {
        .drafts
      } else if lowered.contains("\\trash") {
        .trash
      } else if lowered.contains("\\junk") {
        .junk
      } else if lowered.contains("\\archive") {
        .archive
      } else if lowered.contains("\\all") {
        .allMail
      } else if lowered.contains("\\flagged") {
        .flagged
      } else {
        .none
      }
    let selectable = !lowered.contains("\\noselect") && !lowered.contains("\\nonexistent")
    return IMAPMailbox(
      descriptor: MailboxDescriptor(
        path: path, delimiter: info.path.pathSeparator.map { String($0) }, role: role),
      attributes: attributes, isSelectable: selectable)
  }

  /// Opens a mailbox read-only (EXAMINE) and returns its state.
  ///
  /// Before the first EXAMINE on a connection, QRESYNC is enabled when the server advertises it
  /// (which also enables CONDSTORE), otherwise CONDSTORE when advertised. A failed EXAMINE leaves
  /// no mailbox selected.
  ///
  /// - Parameter path: The mailbox path as returned by ``listMailboxes()``.
  public func examine(_ path: String) async throws -> SelectedMailbox {
    try await enableExtensionsIfNeeded()
    let name = mailboxName(path)
    var parameters: [SelectParameter] = []
    if capabilities.contains("CONDSTORE"), !enabledExtensions.contains("CONDSTORE"),
      !enabledExtensions.contains("QRESYNC")
    {
      parameters.append(.condStore)
    }
    var count = 0
    var uidValidity: UInt32?
    var uidNext: UInt32?
    var highestModSequence: UInt64?
    func handle(_ response: Response) {
      switch response {
      case .untagged(.mailboxData(.exists(let value))):
        count = value
      case .untagged(.conditionalState(.ok(let text))):
        switch text.code {
        case .uidValidity(let value)?: uidValidity = UInt32(value)
        case .uidNext(let value)?: uidNext = value.rawValue
        case .highestModificationSequence(let value)?: highestModSequence = UInt64(value)
        default: break
        }
      default:
        break
      }
    }
    // The server deselects its mailbox once EXAMINE is sent, even when EXAMINE fails.
    try await run(
      .examine(name, parameters), name: "EXAMINE", onSent: { selectedMailbox = nil }, handle)
    guard let uidValidity else {
      throw fail(IMAPError.protocolViolation("EXAMINE \(path) returned no UIDVALIDITY"))
    }
    let selected = SelectedMailbox(
      path: path, uidValidity: uidValidity, uidNext: uidNext,
      highestModSequence: highestModSequence, messageCount: count)
    selectedMailbox = selected
    return selected
  }

  private func mailboxName(_ path: String) -> MailboxName {
    if path == "INBOX" { return .inbox }
    if let raw = rawMailboxNames[path] { return MailboxName(raw) }
    return MailboxName(ModifiedUTF7.encode(path))
  }

  /// Sends ENABLE once per connection. The flag is set only once ENABLE was sent (or is not
  /// needed), so a call refused before sending tries again next time. A NO to ENABLE is not
  /// fatal: the connection continues without the extension.
  private func enableExtensionsIfNeeded() async throws {
    guard !didEnableExtensions, isAuthenticated else { return }
    let capability: Capability
    if capabilities.contains("ENABLE"), capabilities.contains("QRESYNC") {
      capability = .qresync
    } else if capabilities.contains("ENABLE"), capabilities.contains("CONDSTORE") {
      capability = .condStore
    } else {
      didEnableExtensions = true
      return
    }
    do {
      try await run(.enable([capability]), name: "ENABLE", onSent: { didEnableExtensions = true })
    } catch IMAPError.commandFailed {
      // Continue without the extension.
    }
  }

  private var hasCondStore: Bool {
    capabilities.contains("CONDSTORE") || enabledExtensions.contains("CONDSTORE")
      || enabledExtensions.contains("QRESYNC")
  }

  /// Whether the selected mailbox keeps mod-sequences: CONDSTORE, and EXAMINE returned
  /// HIGHESTMODSEQ (a mailbox answered with NOMODSEQ refuses MODSEQ and CHANGEDSINCE).
  private var selectedMailboxHasModSequences: Bool {
    hasCondStore && selectedMailbox?.highestModSequence != nil
  }

  private func requireSelection() throws -> SelectedMailbox {
    guard let selectedMailbox else { throw IMAPError.noMailboxSelected }
    return selectedMailbox
  }
}

// MARK: - Fetching

extension IMAPConnection {
  /// Fetches the headers of the messages with the given UIDs in the selected mailbox and hands
  /// them to `body` as a stream, in the order the server sends them (ascending UID on common
  /// servers).
  ///
  /// The stream yields each message as soon as all its requested attributes have arrived (a
  /// server may split them over several FETCH responses; they are merged); nothing else is
  /// collected, and a consumer that reads slowly slows the server down (back-pressure) instead of
  /// making the client buffer. UIDs that no longer exist are skipped by the server. FETCH
  /// responses that carry only flags for a message that is not otherwise in the result
  /// (flag updates caused by other sessions) are ignored. When the command ends while a message
  /// has some but not all of its header data, the stream throws
  /// ``IMAPError/protocolViolation(_:)`` naming its UID instead of dropping it.
  ///
  /// `MODSEQ` is requested (and ``FetchedHeader/modSequence`` set) when the selected mailbox
  /// keeps mod-sequences.
  ///
  /// The stream throws instead of ending early when anything goes wrong; in particular a
  /// connection dropped mid-fetch throws ``IMAPError/connectionClosed(_:)``, and a message whose
  /// ENVELOPE or BODYSTRUCTURE exceeds ``IMAPConfiguration/maximumResponseSize`` throws
  /// ``IMAPError/responseTooLarge(limit:uid:)`` after every message before it was delivered
  /// (fetch that message again with ``HeaderItems/minimal``, and the rest of the range on a new
  /// connection).
  ///
  /// - Parameters:
  ///   - uids: UID ranges; `UInt32.max` as an upper bound means "up to the last message".
  ///   - items: ``HeaderItems/full`` (default) or ``HeaderItems/minimal``.
  ///   - body: Reads the stream, from one task at a time (a second task asking for the next
  ///     element while one waits gets ``IMAPError/streamReadConcurrently``). The stream must not
  ///     be used after `body` returns. If `body` returns or throws before the stream ended, the
  ///     connection is closed.
  public nonisolated(nonsending) func fetchHeaders<Result>(
    uids: [ClosedRange<UInt32>],
    items: HeaderItems = .full,
    _ body: (HeaderStream) async throws -> Result
  ) async throws -> Result {
    let id = try await startHeaderFetch(uids: uids, items: items)
    return try await withStream(id) { try await body(HeaderStream(connection: self, id: id)) }
  }

  private func startHeaderFetch(uids: [ClosedRange<UInt32>], items: HeaderItems) throws -> Int {
    _ = try requireSelection()
    var attributes: [FetchAttribute] = [.uid, .flags, .internalDate, .rfc822Size]
    let withModSequence = selectedMailboxHasModSequences
    if withModSequence { attributes.append(.modificationSequence) }
    if items == .full {
      attributes += [
        .envelope, .bodyStructure(extensions: true),
        .bodySection(peek: true, SectionSpecifier(kind: .headerFields(["References"])), nil),
      ]
    }
    return try startStream(
      .uidFetch(try Self.uidSet(uids), attributes, []), name: "UID FETCH",
      payload: .headers(HeaderFetch(items: items, withModSequence: withModSequence)))
  }

  /// Fetches what changed in the selected mailbox since `modSequence` (CONDSTORE/QRESYNC), as a
  /// stream: ``MailboxChange/flags(uid:flags:keywords:modSequence:)`` for every message whose
  /// flags changed (new messages too), and, when QRESYNC is enabled,
  /// ``MailboxChange/vanished(_:)`` with the UIDs removed since then.
  ///
  /// Sends `UID FETCH <uids> (UID FLAGS) (CHANGEDSINCE <modseq> VANISHED)` (without `VANISHED`
  /// when QRESYNC is not enabled). Without QRESYNC, detect removals with ``allUIDs()``.
  ///
  /// Streaming, errors and closing work as in ``fetchHeaders(uids:items:_:)``.
  ///
  /// - Parameter modSequence: At most `Int64.max` (RFC 7162's limit); larger values throw
  ///   ``IMAPError/invalidArgument(_:)``.
  /// - Throws: ``IMAPError/unsupportedByServer(_:)`` when the server has no CONDSTORE or the
  ///   selected mailbox keeps no mod-sequences (NOMODSEQ), ``IMAPError/noMailboxSelected``,
  ///   ``IMAPError/invalidArgument(_:)``, or a connection error.
  public nonisolated(nonsending) func fetchChanges<Result>(
    since modSequence: UInt64,
    uids: [ClosedRange<UInt32>] = [1...UInt32.max],
    _ body: (ChangeStream) async throws -> Result
  ) async throws -> Result {
    let id = try await startChangeFetch(since: modSequence, uids: uids)
    return try await withStream(id) { try await body(ChangeStream(connection: self, id: id)) }
  }

  /// Whether ``fetchChanges(since:uids:_:)`` reports removed messages (QRESYNC is
  /// enabled).
  public var reportsVanished: Bool { enabledExtensions.contains("QRESYNC") }

  private func startChangeFetch(since modSequence: UInt64, uids: [ClosedRange<UInt32>]) throws
    -> Int
  {
    _ = try requireSelection()
    guard hasCondStore else {
      throw IMAPError.unsupportedByServer("CONDSTORE is needed for changes since a mod-sequence")
    }
    guard selectedMailboxHasModSequences else {
      throw IMAPError.unsupportedByServer("the selected mailbox keeps no mod-sequences (NOMODSEQ)")
    }
    guard modSequence <= UInt64(Int64.max) else {
      throw IMAPError.invalidArgument("a mod-sequence is at most \(Int64.max), not \(modSequence)")
    }
    var modifiers: [FetchModifier] = [
      .changedSince(
        ChangedSinceModifier(modificationSequence: ModificationSequenceValue(modSequence)))
    ]
    if reportsVanished {
      modifiers.append(.other(KeyValue(key: "VANISHED", value: nil)))
    }
    return try startStream(
      .uidFetch(try Self.uidSet(uids), [.uid, .flags], modifiers), name: "UID FETCH",
      payload: .changes)
  }

  /// Every UID in the selected mailbox, as sorted, merged ranges: the fallback for finding
  /// removed messages on servers without QRESYNC. The same as ``uids(in:)`` for every UID.
  public func allUIDs() async throws -> [ClosedRange<UInt32>] {
    try await uids(in: [1...UInt32.max])
  }

  /// The UIDs of the selected mailbox that lie in `ranges`, as sorted, merged ranges.
  ///
  /// The listing never exceeds ``IMAPConfiguration/maximumResponseSize``, however many messages
  /// match. It is `UID SEARCH RETURN (ALL)` (ESEARCH: one response line of compact ranges) only
  /// when the server has ESEARCH and that line cannot exceed the limit, counting 11 bytes for
  /// each UID it could hold (at most the mailbox's message count, and at most the number of UIDs
  /// in `ranges`). Otherwise it streams `UID FETCH <ranges> (UID)`, one small response per
  /// message, and merges as it goes.
  ///
  /// Only UIDs inside `ranges` are returned (in IMAP, `N:*` also matches the highest UID when
  /// that is below N).
  ///
  /// - Parameter ranges: UID ranges, starting at 1 or above; `UInt32.max` as an upper bound
  ///   means "up to the last message". Empty `ranges` throw ``IMAPError/invalidArgument(_:)``.
  public func uids(in ranges: [ClosedRange<UInt32>]) async throws -> [ClosedRange<UInt32>] {
    let selected = try requireSelection()
    let set = try Self.uidSet(ranges)
    var requested = UIDRangeBuilder()
    for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) { requested.insert(range) }
    var builder = UIDRangeBuilder()
    if Self.listsUIDsWithSearch(
      hasESearch: capabilities.contains("ESEARCH"), messageCount: selected.messageCount,
      requested: requested.ranges, limit: limit)
    {
      let key: SearchKey = requested.ranges == [1...UInt32.max] ? .all : .uid(set)
      try await run(.uidSearch(key: key, returnOptions: [.all]), name: "UID SEARCH") {
        response in
        if case .untagged(.mailboxData(.extendedSearch(let result))) = response,
          let set = result.matchedUIDs
        {
          for range in Self.ranges(set) { builder.insert(range) }
        }
      }
    } else {
      try await run(.uidFetch(set, [.uid], []), name: "UID FETCH") { response in
        if case .fetch(.simpleAttribute(.uid(let uid))) = response {
          builder.insert(uid.rawValue...uid.rawValue)
        }
      }
    }
    return Self.clip(builder.ranges, to: requested.ranges)
  }

  /// Whether a UID listing can use ESEARCH's single response line within `limit` bytes: at most
  /// 11 bytes per listed UID (10 digits and a separator), for at most `messageCount` UIDs and
  /// at most the number of UIDs `requested`, plus 512 bytes for the rest of the line.
  static func listsUIDsWithSearch(
    hasESearch: Bool, messageCount: Int, requested: [ClosedRange<UInt32>], limit: Int
  ) -> Bool {
    guard hasESearch else { return false }
    let requestedCount = requested.reduce(0) { $0 + Int($1.upperBound - $1.lowerBound) + 1 }
    return min(messageCount, requestedCount) * 11 + 512 <= limit
  }

  /// The parts of `ranges` inside `allowed`; both sorted, merged and non-adjacent.
  static func clip(_ ranges: [ClosedRange<UInt32>], to allowed: [ClosedRange<UInt32>])
    -> [ClosedRange<UInt32>]
  {
    var result: [ClosedRange<UInt32>] = []
    var left = 0
    var right = 0
    while left < ranges.count, right < allowed.count {
      let lower = max(ranges[left].lowerBound, allowed[right].lowerBound)
      let upper = min(ranges[left].upperBound, allowed[right].upperBound)
      if lower <= upper { result.append(lower...upper) }
      if ranges[left].upperBound < allowed[right].upperBound { left += 1 } else { right += 1 }
    }
    return result
  }

  /// Streams one message's full content (`UID FETCH <uid> BODY.PEEK[]`, which does not set
  /// `\Seen`) as byte chunks of at most 64 KiB, with the same back-pressure as header fetches:
  /// memory stays bounded whatever the message size.
  ///
  /// The stream throws ``IMAPError/messageNotFound(uid:)`` at its end when the server returned
  /// no such message, ``IMAPError/protocolViolation(_:)`` when the server sends the body of
  /// another UID or without its UID, and ``IMAPError/connectionClosed(_:)`` when the connection
  /// drops before the end. Closing works as in ``fetchHeaders(uids:items:_:)``.
  ///
  /// - Parameter uid: A UID from 1 to `UInt32.max - 1` (`UInt32.max` would be sent as `*`, which
  ///   means "the last message"); others throw ``IMAPError/invalidArgument(_:)``.
  public nonisolated(nonsending) func fetchBody<Result>(
    uid: UInt32,
    _ body: (BodyStream) async throws -> Result
  ) async throws -> Result {
    let id = try await startBodyFetch(uid: uid)
    return try await withStream(id) { try await body(BodyStream(connection: self, id: id)) }
  }

  private func startBodyFetch(uid: UInt32) throws -> Int {
    guard uid != 0, uid != UInt32.max else {
      throw IMAPError.invalidArgument("UID \(uid) does not name one message")
    }
    _ = try requireSelection()
    return try startStream(
      .uidFetch(
        try Self.uidSet([uid...uid]), [.uid, .bodySection(peek: true, SectionSpecifier(), nil)], []),
      name: "UID FETCH", payload: .body(BodyFetch(uid: uid)))
  }

  private nonisolated(nonsending) func withStream<Result>(
    _ id: Int,
    _ body: () async throws -> Result
  ) async throws -> Result {
    let result: Result
    do {
      result = try await body()
    } catch {
      await endStream(id)
      throw error
    }
    await endStream(id)
    return result
  }
}

/// Merges UIDs and UID ranges into sorted, non-overlapping, non-adjacent ranges. Appending in
/// ascending order (the usual case) is O(1).
struct UIDRangeBuilder {
  private(set) var ranges: [ClosedRange<UInt32>] = []

  mutating func insert(_ range: ClosedRange<UInt32>) {
    guard let last = ranges.last else {
      ranges.append(range)
      return
    }
    if range.lowerBound > last.upperBound, range.lowerBound - last.upperBound > 1 {
      ranges.append(range)
    } else if range.lowerBound >= last.lowerBound {
      ranges[ranges.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
    } else {
      // Out of order: rebuild.
      var all = ranges + [range]
      all.sort { $0.lowerBound < $1.lowerBound }
      ranges = []
      for item in all {
        if let tail = ranges.last,
          item.lowerBound <= tail.upperBound || item.lowerBound - tail.upperBound <= 1
        {
          ranges[ranges.count - 1] = tail.lowerBound...max(tail.upperBound, item.upperBound)
        } else {
          ranges.append(item)
        }
      }
    }
  }
}

// MARK: - Streams

/// The headers of a fetch, in arrival order. Valid only inside the closure it was passed to, and
/// read by one task at a time (see ``IMAPError/streamReadConcurrently``).
public struct HeaderStream: AsyncSequence, Sendable {
  public typealias Element = FetchedHeader
  let connection: IMAPConnection
  let id: Int

  public struct AsyncIterator: AsyncIteratorProtocol {
    let connection: IMAPConnection
    let id: Int

    public mutating func next() async throws -> FetchedHeader? {
      try await connection.nextHeader(id)
    }
  }

  public func makeAsyncIterator() -> AsyncIterator {
    AsyncIterator(connection: connection, id: id)
  }
}

/// Changes since a mod-sequence, in arrival order. Valid only inside the closure it was passed
/// to, and read by one task at a time (see ``IMAPError/streamReadConcurrently``).
public struct ChangeStream: AsyncSequence, Sendable {
  public typealias Element = MailboxChange
  let connection: IMAPConnection
  let id: Int

  public struct AsyncIterator: AsyncIteratorProtocol {
    let connection: IMAPConnection
    let id: Int

    public mutating func next() async throws -> MailboxChange? {
      try await connection.nextChange(id)
    }
  }

  public func makeAsyncIterator() -> AsyncIterator {
    AsyncIterator(connection: connection, id: id)
  }
}

/// A message's bytes as chunks, in order. Valid only inside the closure it was passed to, and
/// read by one task at a time (see ``IMAPError/streamReadConcurrently``).
public struct BodyStream: AsyncSequence, Sendable {
  public typealias Element = Data
  let connection: IMAPConnection
  let id: Int

  public struct AsyncIterator: AsyncIteratorProtocol {
    let connection: IMAPConnection
    let id: Int

    public mutating func next() async throws -> Data? {
      try await connection.nextBodyChunk(id)
    }
  }

  public func makeAsyncIterator() -> AsyncIterator {
    AsyncIterator(connection: connection, id: id)
  }
}
