import Foundation
import MailIMAP
import MailModel
import MailProvider
import Synchronization

/// How ``IMAPProviderSession`` computes changes since a sync point, from the cheapest to the most
/// expensive for the server. Tests can limit a session to a more expensive one, to exercise it
/// against a server that offers more.
enum ChangeStrategy: Int, Comparable, Sendable {
  /// No usable cursor: list every UID, and the flags of every known message.
  case fullScan
  /// CONDSTORE without QRESYNC: flags changed since the cursor; removals by listing every UID.
  case condStore
  /// QRESYNC: flags changed and UIDs removed since the cursor (`CHANGEDSINCE ... VANISHED`).
  case qresync

  static func < (lhs: ChangeStrategy, rhs: ChangeStrategy) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// One IMAP connection behind the ``MailProvider/MailProviderSession`` interface.
///
/// Every operation opens the mailbox it names with EXAMINE (read-only), so a cached selection
/// can never be stale, then checks the validity the caller's UIDs belong to.
final class IMAPProviderSession: MailProviderSession {
  private let connection: IMAPConnection
  private let changeStrategyLimit: ChangeStrategy?
  /// What may reveal the account's secret, removed from every error's detail (a server's error
  /// text may echo it).
  private let secrets: [String]
  private let state = Mutex(State())

  private struct State {
    var busy = false
    /// What the running operation does, for error details ("fetching changes in INBOX").
    var operation: String?
    var endReason: String?
  }

  init(
    connection: IMAPConnection, changeStrategyLimit: ChangeStrategy?, secrets: [String] = []
  ) {
    self.connection = connection
    self.changeStrategyLimit = changeStrategyLimit
    self.secrets = secrets
  }

  var isUsable: Bool { state.withLock { $0.endReason == nil } }

  // MARK: Operations

  func listMailboxes() async throws -> [ProviderMailbox] {
    try await perform("listing mailboxes") {
      Mapping.mailboxes(try await connection.listMailboxes())
    }
  }

  func status(of mailbox: String) async throws -> MailboxStatus {
    try await perform("fetching the status of \(mailbox)") {
      Mapping.status(try await connection.examine(Mapping.normalizedPath(mailbox)))
    }
  }

  func messageUIDs(in mailbox: String, validity: MailboxValidity) async throws -> MessageUIDSet {
    try await perform("listing the UIDs of \(mailbox)") {
      let selected = try await select(mailbox, validity: validity)
      if selected.messageCount == 0 { return MessageUIDSet() }
      return try await listUIDs(in: [1...UInt32.max])
    }
  }

  nonisolated(nonsending) func fetchHeaders<Result>(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet,
    options: HeaderFetchOptions,
    _ body: (ProviderStream<[MessageHeader]>) async throws -> Result
  ) async throws -> Result {
    try await perform("fetching headers in \(mailbox)") {
      let selected = try await select(mailbox, validity: validity)
      if selected.messageCount == 0 || uids.isEmpty { return try await call(body, .empty) }
      // Both orders: list which requested UIDs exist (only the requested ranges, so the cost
      // follows the request, not the mailbox), then fetch each batch with UID FETCH commands of
      // its own and sort it. The order never depends on the order the server answers in, and
      // nothing stays open between batches.
      let scope = Mapping.requestRanges(uids)
      let listed = try await listUIDs(in: scope)
      let present = listed.intersection(uids)
      // Within the listed scope, the UIDs not listed do not exist, and never will: new messages
      // get UIDs above every listed one. A batch's command may cover them, nothing else.
      let absent = MessageUIDSet(scope).subtracting(listed)
      let batches = present.batches(
        ofAtMost: options.batchSize, newestFirst: options.order == .newestFirst
      ).map { HeaderBatch(uids: $0, commands: Self.commands(for: $0, absent: absent)) }
      let source = HeaderBatchSource(
        session: self, connection: connection, path: selected.path,
        uidValidity: selected.uidValidity, batches: batches,
        newestFirst: options.order == .newestFirst,
        items: options.detail == .full ? .full : .minimal)
      return try await call(body, ProviderStream { try await source.next() })
    }
  }

  /// The UID ranges of the commands that fetch `batch`: the batch's UIDs, joined across gaps
  /// that hold only UIDs of `absent` (known not to exist), at most
  /// ``Mapping/maximumRangesPerCommand`` ranges per command. A command never covers a UID that
  /// might exist outside the batch, so a failure can only concern a message of the batch.
  static func commands(for batch: MessageUIDSet, absent: MessageUIDSet)
    -> [[ClosedRange<UInt32>]]
  {
    guard let span = batch.span else { return [] }
    let ranges = batch.union(absent.intersection([span])).ranges
    return stride(from: 0, to: ranges.count, by: Mapping.maximumRangesPerCommand).map {
      Array(ranges[$0..<min($0 + Mapping.maximumRangesPerCommand, ranges.count)])
    }
  }

  /// The existing UIDs within `ranges` of the selected mailbox.
  ///
  /// The IMAP layer picks a form of listing whose responses fit its size limit. Should a
  /// listing still exceed it (a server that answers with more than it was asked for), that is
  /// ``MailProviderError/Kind/permanent``, never ``MailProviderError/Kind/messageTooLarge``:
  /// that kind concerns one message's header, and its recovery recipe must not loop on a
  /// listing.
  private func listUIDs(in ranges: [ClosedRange<UInt32>]) async throws -> MessageUIDSet {
    do {
      return MessageUIDSet(try await connection.uids(in: ranges))
    } catch IMAPError.responseTooLarge(let limit, _) {
      throw MailProviderError(
        .permanent, "the server's list of UIDs exceeds the response size limit of \(limit) bytes",
        sessionEnded: true)
    }
  }

  nonisolated(nonsending) func fetchChanges<Result>(
    in mailbox: String, since: SyncPoint, known: MessageUIDSet,
    _ body: (ProviderStream<MessageChange>) async throws -> Result
  ) async throws -> Result {
    try await perform("fetching changes in \(mailbox)") {
      let selected = try await select(mailbox, validity: since.validity)
      if known.isEmpty { return try await call(body, .empty) }
      if selected.messageCount == 0 {
        return try await call(body, ProviderStream([.removed(known)]))
      }
      let cursor = since.cursor?.modSequence
      let strategy = await strategy(cursor: cursor, selected: selected)
      switch strategy {
      case .qresync:
        guard let cursor, cursor != selected.highestModSequence else {
          // With QRESYNC every flag change and every expunge raises HIGHESTMODSEQ.
          return try await call(body, .empty)
        }
        return try await streamChangedFlags(
          since: cursor, of: known, removed: MessageUIDSet(), reportVanished: true, body)
      case .condStore:
        let present = try await listUIDs(in: Mapping.requestRanges(known))
        return try await streamChangedFlags(
          since: cursor ?? 0, of: known.intersection(present),
          removed: known.subtracting(present), reportVanished: false, body)
      case .fullScan:
        let present = try await listUIDs(in: Mapping.requestRanges(known))
        return try await streamAllFlags(
          of: known.intersection(present), removed: known.subtracting(present), body)
      }
    }
  }

  nonisolated(nonsending) func fetchBody<Result>(
    in mailbox: String, validity: MailboxValidity, uid: UInt32,
    _ body: (ProviderStream<Data>) async throws -> Result
  ) async throws -> Result {
    try await perform("fetching the body of UID \(uid) in \(mailbox)") {
      _ = try await select(mailbox, validity: validity)
      let tracker = StreamTracker()
      return try await withOpenStream(tracker) {
        try await connection.fetchBody(uid: uid) { chunks in
          tracker.opened()
          let source = UpstreamSource(
            session: self, tracker: tracker,
            upstream: chunks,
            transform: { $0 },
            refine: { Self.bodyFailure($0, from: $1, uid: uid) })
          return try await call(body, ProviderStream { try await source.next() })
        }
      }
    }
  }

  /// Classifies a failure of a body's stream. The body itself is a streamed literal that no
  /// size limit applies to (``MailIMAP/IMAPConfiguration/maximumResponseSize`` bounds only what
  /// the parser holds at once), so a body of any size arrives. But the FETCH response that
  /// carries it can still hold an element too large for the limit: a body sent as a quoted
  /// string (which the parser must hold whole), or another attribute the server added. Such a
  /// response is ``MailProviderError/Kind/messageTooLarge`` naming this message only when it is
  /// known to be the body's own: the IMAP layer was reading a FETCH response whose UID it had
  /// already read, and that UID is this one. Asking again gets the same response, so a consumer
  /// gives the body up rather than retry it.
  ///
  /// Everything else stays ``MailProviderError/Kind/permanent`` with the session ended (one
  /// attempt against the body, retried after a cool-down): a response too large outside any
  /// FETCH response (an unsolicited `VANISHED` of many UIDs), a FETCH response under another UID,
  /// and a FETCH response whose oversized element came before its UID (`FLAGS` before `UID`, as
  /// a server may send them unsolicited: the IMAP layer cannot tell which message it is). The
  /// last includes the body's own response when the server puts the oversized element before
  /// the UID; that body is then retried rather than given up, the safe side, since giving a
  /// body up because of another message's response would lose its background download for
  /// good. (Data the parser cannot read in a body's response is a protocol violation,
  /// `permanent`, as before.)
  static func bodyFailure(_ failure: MailProviderError, from error: any Error, uid: UInt32)
    -> MailProviderError
  {
    guard case IMAPError.responseTooLarge(_, let reported) = error else { return failure }
    guard failure.sessionEnded, reported == uid else { return failure }
    var refined = failure
    refined.kind = .messageTooLarge
    refined.uid = uid
    return refined
  }

  func close() async {
    let wasUsable = state.withLock { state in
      defer { state.endReason = state.endReason ?? "closed by the caller" }
      return state.endReason == nil
    }
    if wasUsable {
      do {
        try await connection.logout()
        return
      } catch {
        // Another operation is running, or the connection failed: close at once.
      }
    }
    await connection.close()
  }

  // MARK: Changes

  /// Streams `removed` first (when not empty), then the flags of the messages of `known` that
  /// changed since `modSequence`, and, with `reportVanished`, the known UIDs the server reports
  /// as removed since then.
  private nonisolated(nonsending) func streamChangedFlags<Result>(
    since modSequence: UInt64, of known: MessageUIDSet, removed: MessageUIDSet,
    reportVanished: Bool,
    _ body: (ProviderStream<MessageChange>) async throws -> Result
  ) async throws -> Result {
    let prefix: [MessageChange] = removed.isEmpty ? [] : [.removed(removed)]
    guard let span = known.span else { return try await call(body, ProviderStream(prefix)) }
    let tracker = StreamTracker()
    return try await withOpenStream(tracker) {
      try await connection.fetchChanges(since: modSequence, uids: [span]) { changes in
        tracker.opened()
        let source = UpstreamSource(
          session: self, tracker: tracker, prefix: prefix,
          upstream: changes,
          transform: { change -> MessageChange? in
            switch change {
            case .flags(let uid, let flags, let keywords, _):
              return known.contains(uid) ? .flags(uid: uid, flags: flags, keywords: keywords) : nil
            case .vanished(let ranges):
              guard reportVanished else { return nil }
              let gone = MessageUIDSet(ranges).intersection(known)
              return gone.isEmpty ? nil : .removed(gone)
            }
          })
        return try await call(body, ProviderStream { try await source.next() })
      }
    }
  }

  /// Streams `removed` first (when not empty), then the current flags of every message of
  /// `present`: the fallback without a change cursor.
  private nonisolated(nonsending) func streamAllFlags<Result>(
    of present: MessageUIDSet, removed: MessageUIDSet,
    _ body: (ProviderStream<MessageChange>) async throws -> Result
  ) async throws -> Result {
    let prefix: [MessageChange] = removed.isEmpty ? [] : [.removed(removed)]
    guard !present.isEmpty else { return try await call(body, ProviderStream(prefix)) }
    let tracker = StreamTracker()
    return try await withOpenStream(tracker) {
      try await connection.fetchHeaders(uids: Mapping.requestRanges(present), items: .minimal) {
        headers in
        tracker.opened()
        let source = UpstreamSource(
          session: self, tracker: tracker, prefix: prefix,
          upstream: headers,
          transform: { fetched -> MessageChange? in
            let header = fetched.header
            guard present.contains(header.uid) else { return nil }
            return .flags(uid: header.uid, flags: header.flags, keywords: header.keywords)
          })
        return try await call(body, ProviderStream { try await source.next() })
      }
    }
  }

  private func strategy(cursor: UInt64?, selected: SelectedMailbox) async -> ChangeStrategy {
    let available: ChangeStrategy
    if let cursor, let highest = selected.highestModSequence, cursor <= highest {
      // A cursor above the server's HIGHESTMODSEQ (a server restored from a backup) would hide
      // changes: compare everything instead.
      available = await connection.reportsVanished ? .qresync : .condStore
    } else {
      available = .fullScan
    }
    return min(available, changeStrategyLimit ?? .qresync)
  }

  // MARK: Machinery

  /// Opens `mailbox` with EXAMINE and checks that its UIDs still belong to `validity`.
  private func select(_ mailbox: String, validity: MailboxValidity) async throws
    -> SelectedMailbox
  {
    let selected = try await connection.examine(Mapping.normalizedPath(mailbox))
    let current = MailboxValidity(uidValidity: selected.uidValidity)
    guard current == validity else {
      throw MailProviderError(
        .mailboxReset,
        "the UIDVALIDITY of \(selected.path) is \(current), the caller's UIDs belong to \(validity)",
        sessionEnded: false)
    }
    return selected
  }

  /// Runs one operation: refuses it when the session has ended or is busy, and classifies every
  /// failure that is not the caller's own. `name` says what the operation does, for the details
  /// of errors that need it (a response too large).
  private nonisolated(nonsending) func perform<Result>(
    _ name: String, _ operation: () async throws -> Result
  ) async throws -> Result {
    try state.withLock { state in
      if let reason = state.endReason { throw MailProviderError.sessionHasEnded(reason) }
      guard !state.busy else {
        throw MailProviderError(
          .invalidRequest, "another operation is running on this session", sessionEnded: false)
      }
      state.busy = true
      state.operation = name
    }
    defer {
      state.withLock { state in
        state.busy = false
        state.operation = nil
      }
    }
    do {
      return try await operation()
    } catch let error as CallerError {
      throw error.error
    } catch {
      throw await failure(error)
    }
  }

  /// Classifies a failure; when it ends the session, marks the session ended and closes the
  /// connection.
  ///
  /// When the session had already ended (``close()`` ran while an operation was in flight), the
  /// failure is a consequence of that, whatever the IMAP layer said (for example
  /// `commandInProgress` while LOGOUT runs), so it is reported as the session-ended error.
  func failure(_ error: any Error) async -> MailProviderError {
    let operation = state.withLock { $0.operation }
    let classified = ErrorClassification.classify(
      error, removing: secrets, during: operation, serverBye: await connection.serverBye)
    if classified.sessionEnded {
      await end(classified.description)
      return classified
    }
    if let reason = state.withLock({ $0.endReason }) {
      return MailProviderError.sessionHasEnded(reason)
    }
    return classified
  }

  private func end(_ reason: String) async {
    state.withLock { $0.endReason = $0.endReason ?? reason }
    await connection.close()
  }

  /// Runs a call whose IMAP stream stays open while the caller reads. When the caller leaves
  /// before the stream ended, the IMAP layer closes the connection, so the session ends too.
  private nonisolated(nonsending) func withOpenStream<Result>(
    _ tracker: StreamTracker, _ operation: () async throws -> Result
  ) async throws -> Result {
    let result: Result
    do {
      result = try await operation()
    } catch {
      if tracker.wasLeftOpen { await end("a streamed result was left before its end") }
      throw error
    }
    if tracker.wasLeftOpen { await end("a streamed result was left before its end") }
    return result
  }

  /// Calls the caller's closure, marking its errors so they are rethrown unchanged.
  private nonisolated(nonsending) func call<Element, Result>(
    _ body: (ProviderStream<Element>) async throws -> Result, _ stream: ProviderStream<Element>
  ) async throws -> Result {
    do {
      return try await body(stream)
    } catch {
      throw CallerError(error: error)
    }
  }
}

/// An error thrown by the caller's closure, carried through the IMAP layer unchanged.
private struct CallerError: Error {
  let error: any Error
}

/// Whether an IMAP stream was opened and whether it reached its end.
final class StreamTracker: Sendable {
  private let state = Mutex((opened: false, finished: false))

  func opened() { state.withLock { $0.opened = true } }
  func finished() { state.withLock { $0.finished = true } }

  /// Whether the stream was opened and left before its end.
  var wasLeftOpen: Bool { state.withLock { $0.opened && !$0.finished } }
}

/// Reads an open IMAP stream for a ``ProviderStream``: yields `prefix` first, then each upstream
/// element that `transform` keeps, and classifies upstream failures (ending the session when
/// they end it).
final class UpstreamSource<Upstream: AsyncSequence & Sendable, Element: Sendable>: Sendable
where Upstream.Element: Sendable {
  private let session: IMAPProviderSession
  private let tracker: StreamTracker
  private let prefix: Mutex<[Element]>
  private let stream: Upstream
  private let transform: @Sendable (Upstream.Element) -> Element?
  private let refine: (@Sendable (MailProviderError, any Error) -> MailProviderError)?

  /// - Parameter refine: Adjusts the classification of an upstream failure (given with the
  ///   error it came from) for what the stream carries.
  init(
    session: IMAPProviderSession, tracker: StreamTracker, prefix: [Element] = [],
    upstream: Upstream, transform: @escaping @Sendable (Upstream.Element) -> Element?,
    refine: (@Sendable (MailProviderError, any Error) -> MailProviderError)? = nil
  ) {
    self.session = session
    self.tracker = tracker
    self.prefix = Mutex(prefix)
    self.stream = upstream
    self.transform = transform
    self.refine = refine
  }

  /// Reads the next upstream element. IMAP streams' iterators hold no state of their own (only
  /// the connection and the stream's id), so a fresh iterator per read continues the stream.
  private func upstream() async throws -> Upstream.Element? {
    var iterator = stream.makeAsyncIterator()
    return try await iterator.next()
  }

  /// The next kept element, or `nil` at the end.
  func next() async throws -> Element? {
    if let first = prefix.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) { return first }
    do {
      while let element = try await upstream() {
        if let kept = transform(element) { return kept }
      }
      tracker.finished()
      return nil
    } catch {
      throw await fail(error)
    }
  }

  private func fail(_ error: any Error) async -> MailProviderError {
    var failure = await session.failure(error)
    if let refine { failure = refine(failure, error) }
    // The IMAP layer ended the stream (and the command) on every failure except a refused
    // concurrent read, which leaves it running.
    if failure.kind != .invalidRequest { tracker.finished() }
    return failure
  }
}

/// One batch of a header fetch: its UIDs, and the UID ranges of the commands that fetch it.
struct HeaderBatch: Sendable {
  var uids: MessageUIDSet
  var commands: [[ClosedRange<UInt32>]]
}

/// Fetches header batches, with UID FETCH commands of their own, in either order. Nothing stays
/// open between batches, so the caller can stop after any batch without ending the session.
///
/// The batches are the existing requested UIDs, split in order before the first fetch. Each
/// batch is collected whole, then sorted, so the order is built here and never depends on the
/// server's:
/// - a response for a UID outside the batch is ignored (servers send unsolicited flag updates;
///   the commands cover, besides the batch, only UIDs known not to exist);
/// - a message the server sends twice counts once; its later response wins;
/// - a UID the server does not return (removed meanwhile) is simply absent;
/// - batches are disjoint, so no message is delivered twice in one call.
///
/// A batch is delivered whole or not at all: when its fetch fails, what arrived of it is dropped
/// and the failure is thrown at once.
final class HeaderBatchSource: Sendable {
  private let session: IMAPProviderSession
  private let connection: IMAPConnection
  private let path: String
  private let uidValidity: UInt32
  private let newestFirst: Bool
  private let items: HeaderItems
  private let remaining: Mutex<ArraySlice<HeaderBatch>>

  init(
    session: IMAPProviderSession, connection: IMAPConnection, path: String, uidValidity: UInt32,
    batches: [HeaderBatch], newestFirst: Bool, items: HeaderItems
  ) {
    self.session = session
    self.connection = connection
    self.path = path
    self.uidValidity = uidValidity
    self.newestFirst = newestFirst
    self.items = items
    self.remaining = Mutex(batches[...])
  }

  /// The next non-empty batch, sorted, or `nil` at the end.
  func next() async throws -> [MessageHeader]? {
    while let batch = remaining.withLock({ $0.popFirst() }) {
      let selected = await connection.selectedMailbox
      guard selected?.path == path, selected?.uidValidity == uidValidity else {
        throw await session.failure(
          MailProviderError(
            .invalidRequest, "the mailbox \(path) is no longer open on this session",
            sessionEnded: false))
      }
      var collected: [UInt32: MessageHeader] = [:]
      do {
        for command in batch.commands {
          try await connection.fetchHeaders(uids: command, items: items) { headers in
            for try await fetched in headers where batch.uids.contains(fetched.header.uid) {
              collected[fetched.header.uid] = fetched.header
            }
          }
        }
      } catch {
        throw await failure(error, in: batch.uids)
      }
      // Every message of the batch may have been removed meanwhile; then try the next batch.
      if !collected.isEmpty {
        let newestFirst = self.newestFirst
        return collected.values.sorted { newestFirst ? $0.uid > $1.uid : $0.uid < $1.uid }
      }
    }
    return nil
  }

  /// Classifies a failed batch. Only here are a response too large and a message's unreadable
  /// FETCH data ``MailProviderError/Kind/messageTooLarge`` (everywhere else they are
  /// ``MailProviderError/Kind/permanent``): the commands cover, besides the batch, only UIDs
  /// known not to exist, so they concern the header of a message of the batch. The error names
  /// that message's UID, or none: a server may send a message's ENVELOPE or BODYSTRUCTURE before
  /// its UID, so the IMAP layer cannot always tell which message it was. In a batch of one UID
  /// that UID is the message: with a batch size of 1 the error always names it.
  private func failure(_ error: any Error, in batch: MessageUIDSet) async -> MailProviderError {
    var failure = await session.failure(error)
    let uid: UInt32?
    switch error {
    case IMAPError.responseTooLarge(_, let reported),
      IMAPError.unreadableMessageData(let reported, _):
      uid = reported
    default:
      return failure
    }
    guard failure.sessionEnded else { return failure }
    failure.kind = .messageTooLarge
    failure.uid =
      uid.flatMap { batch.contains($0) ? $0 : nil } ?? (batch.count == 1 ? batch.min : nil)
    return failure
  }
}
