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
/// Every operation opens the mailbox it names, so a cached selection can never be stale, then
/// checks the validity the caller's UIDs belong to before sending anything else. Reads and
/// copies open it with EXAMINE (read-only); changes to it with SELECT. One exception: a body
/// fetch in the mailbox already selected with the caller's validity sends NOOP instead, which
/// brings the selection's view up to date as well (see `refreshOrSelect`).
final class IMAPProviderSession: MailProviderSession {
  private let connection: IMAPConnection
  private let changeStrategyLimit: ChangeStrategy?
  let writeSupport: WriteSupport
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
    connection: IMAPConnection, changeStrategyLimit: ChangeStrategy?,
    writeSupport: WriteSupport, secrets: [String] = []
  ) {
    self.connection = connection
    self.changeStrategyLimit = changeStrategyLimit
    self.writeSupport = writeSupport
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
      try await refreshOrSelect(mailbox, validity: validity)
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

  // MARK: Changing messages

  func changeFlags(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet, _ change: FlagEdit
  ) async throws {
    try Self.check(change)
    if uids.isEmpty || change.isEmpty { return }
    try await perform("changing flags in \(mailbox)") {
      let selected = try await openForWriting(mailbox, validity: validity)
      guard let ranges = try await existingRanges(of: uids, in: selected) else { return }
      if !change.addFlags.isEmpty || !change.addKeywords.isEmpty {
        try await connection.storeFlags(
          .add, flags: change.addFlags, keywords: change.addKeywords, uids: ranges)
      }
      if !change.removeFlags.isEmpty || !change.removeKeywords.isEmpty {
        try await connection.storeFlags(
          .remove, flags: change.removeFlags, keywords: change.removeKeywords, uids: ranges)
      }
    }
  }

  func moveMessages(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet, to target: String
  ) async throws -> MoveResult {
    try Self.check(source: mailbox, target: target)
    let nothing = MoveResult(newUIDs: .notReported, sources: .removed)
    if uids.isEmpty { return nothing }
    return try await perform("moving messages from \(mailbox) to \(target)") {
      let selected = try await openForWriting(mailbox, validity: validity)
      guard let ranges = try await existingRanges(of: uids, in: selected) else { return nothing }
      let targetPath = Mapping.normalizedPath(target)
      switch writeSupport.move {
      case .singleStep:
        let moved = try await naming(target) {
          try await connection.moveMessages(uids: ranges, to: targetPath)
        }
        return MoveResult(newUIDs: Self.newUIDs(moved), sources: .removed)
      case .copyThenRemove:
        let copied = try await naming(target) {
          try await connection.copyMessages(uids: ranges, to: targetPath)
        }
        // Proof before removal (0020): only the sources a trusted COPYUID names are marked and
        // removed. Without one (no UIDPLUS, a bare OK, or an answer that does not add up) the
        // source is left untouched for the layer above to settle.
        guard writeSupport.removesChosenMessages, let copied, !copied.destinationUIDs.isEmpty
        else { return MoveResult(newUIDs: .notReported, sources: .untouched) }
        let sources = MessageUIDSet(uids: copied.destinationUIDs.keys)
        try await connection.storeFlags(.add, flags: .deleted, uids: sources.ranges)
        try await connection.expunge(uids: sources.ranges)
        return MoveResult(newUIDs: Self.newUIDs(copied), sources: .removed)
      }
    }
  }

  func copyMessages(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet, to target: String
  ) async throws -> NewUIDs {
    try Self.check(source: mailbox, target: target)
    if uids.isEmpty { return .notReported }
    return try await perform("copying messages from \(mailbox) to \(target)") {
      // A copy leaves the source as it is: EXAMINE is enough, and works on a read-only mailbox.
      let selected = try await naming(mailbox) { try await select(mailbox, validity: validity) }
      guard let ranges = try await existingRanges(of: uids, in: selected) else {
        return .notReported
      }
      let targetPath = Mapping.normalizedPath(target)
      return Self.newUIDs(
        try await naming(target) {
          try await connection.copyMessages(uids: ranges, to: targetPath)
        })
    }
  }

  func removeMessages(in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet)
    async throws
  {
    if uids.isEmpty { return }
    try await perform("removing messages from \(mailbox)") {
      let selected = try await openForWriting(mailbox, validity: validity)
      guard let ranges = try await existingRanges(of: uids, in: selected) else { return }
      try await connection.storeFlags(.add, flags: .deleted, uids: ranges)
      guard writeSupport.removesChosenMessages else {
        throw MailProviderError(
          .unsupported,
          "the server cannot remove chosen messages only (it lacks UIDPLUS): they stay in "
            + "\(selected.path), marked deleted",
          sessionEnded: false)
      }
      try await connection.expunge(uids: ranges)
    }
  }

  func appendMessage(
    from file: URL, to mailbox: String, flags: MessageFlags, receivedDate: Date?
  ) async throws -> NewUID {
    do {
      return try await perform("adding a message to \(mailbox)") {
        let path = Mapping.normalizedPath(mailbox)
        let appended = try await naming(mailbox) {
          try await connection.append(
            messageAt: file, to: path, flags: flags, internalDate: receivedDate)
        }
        guard let appended else { return .notReported }
        return .reported(
          validity: MailboxValidity(uidValidity: appended.uidValidity), uid: appended.uid)
      }
    } catch var error as MailProviderError {
      // A refusal while the message was being sent closed the connection (the IMAP layer
      // cannot go on in the middle of a message): the session has ended with it.
      if !error.sessionEnded, await connection.isClosed {
        await end(error.description)
        error.sessionEnded = true
      }
      throw error
    }
  }

  /// Refuses a flag change that adds and removes the same flag or keyword (IMAP keywords are
  /// case-insensitive), or names a keyword IMAP cannot carry. Nothing is sent.
  static func check(_ change: FlagEdit) throws {
    let removedKeywords = Set(change.removeKeywords.map { $0.lowercased() })
    let both = change.addKeywords.filter { removedKeywords.contains($0.lowercased()) }
    guard change.addFlags.isDisjoint(with: change.removeFlags), both.isEmpty else {
      throw MailProviderError(
        .invalidRequest, "a flag change adds and removes the same flag or keyword",
        sessionEnded: false)
    }
    let invalid = change.addKeywords.union(change.removeKeywords).filter {
      !IMAPConnection.canSendKeyword($0)
    }
    if let keyword = invalid.sorted().first {
      throw MailProviderError(
        .invalidRequest, "\"\(keyword)\" cannot be sent to the server as a keyword",
        sessionEnded: false)
    }
  }

  /// Refuses a copy or a move into its own source. Nothing is sent.
  private static func check(source: String, target: String) throws {
    guard Mapping.normalizedPath(source) != Mapping.normalizedPath(target) else {
      throw MailProviderError(
        .invalidRequest, "the target of a copy or a move is its source, \(source)",
        sessionEnded: false)
    }
  }

  private static func newUIDs(_ copied: CopiedUIDs?) -> NewUIDs {
    guard let copied else { return .notReported }
    return .reported(
      validity: MailboxValidity(uidValidity: copied.destinationUIDValidity),
      uids: copied.destinationUIDs)
  }

  /// Opens `mailbox` read-write (SELECT) and checks its validity, as ``select(_:validity:)``
  /// does. A mailbox the server opens read-only is a refusal: nothing is sent.
  private func openForWriting(_ mailbox: String, validity: MailboxValidity) async throws
    -> SelectedMailbox
  {
    let selected = try await naming(mailbox) {
      try await connection.select(Mapping.normalizedPath(mailbox))
    }
    try checkValidity(selected, validity)
    guard !selected.isReadOnly else {
      throw MailProviderError(
        .permanent,
        "\(ErrorClassification.serverErrorPrefix): the mailbox \(selected.path) is read-only "
          + "(READ-ONLY)",
        sessionEnded: false, reportedByServer: true)
    }
    return selected
  }

  /// The UIDs of `uids` that may exist in the selected mailbox, as ranges a write command can
  /// carry, or `nil` when none can.
  ///
  /// A write never covers a UID at or above UIDNEXT: none exists yet, and a range up to
  /// `UInt32.max` would be sent as `*`, which matches the highest UID even below the range.
  /// Without UIDNEXT, the UIDs are listed first.
  private func existingRanges(of uids: MessageUIDSet, in selected: SelectedMailbox)
    async throws -> [ClosedRange<UInt32>]?
  {
    if selected.messageCount == 0 { return nil }
    let limited: MessageUIDSet
    if let next = selected.uidNext, next > 1 {
      limited = uids.intersection([1...(next - 1)])
    } else {
      limited = uids.intersection(try await listUIDs(in: Mapping.requestRanges(uids)))
        .intersection([1...(UInt32.max - 1)])
    }
    return limited.isEmpty ? nil : limited.ranges
  }

  /// Runs a step that concerns `mailbox`: a ``MailProviderError/Kind/mailboxNotFound`` from it
  /// names that mailbox (``MailProviderError/mailbox``).
  private nonisolated(nonsending) func naming<Result>(
    _ mailbox: String, _ step: () async throws -> Result
  ) async throws -> Result {
    do {
      return try await step()
    } catch {
      throw MailboxStep(error: error, mailbox: mailbox)
    }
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
    try checkValidity(selected, validity)
    return selected
  }

  /// Makes `mailbox` the selected mailbox with a current view, for a read: when it is selected
  /// already with `validity`, NOOP brings its view up to date (new messages, expunges), as
  /// opening it again would; otherwise it is opened (``select(_:validity:)``).
  ///
  /// Opening a mailbox again can cost the server as much as the mailbox (Dovecot rescans a
  /// maildir on every EXAMINE), so consecutive body fetches in one mailbox, as the background
  /// download makes, would each cost that much.
  private func refreshOrSelect(_ mailbox: String, validity: MailboxValidity) async throws {
    let path = Mapping.normalizedPath(mailbox)
    func isCurrent(_ selected: SelectedMailbox?) -> Bool {
      guard let selected else { return false }
      return selected.path == path && MailboxValidity(uidValidity: selected.uidValidity) == validity
    }
    if isCurrent(await connection.selectedMailbox) {
      try await connection.noop()
      // The server closed the mailbox or announced another validity: open it again.
      if isCurrent(await connection.selectedMailbox) { return }
    }
    _ = try await select(mailbox, validity: validity)
  }

  private func checkValidity(_ selected: SelectedMailbox, _ validity: MailboxValidity) throws {
    let current = MailboxValidity(uidValidity: selected.uidValidity)
    guard current == validity else {
      throw MailProviderError(
        .mailboxReset,
        "the UIDVALIDITY of \(selected.path) is \(current), the caller's UIDs belong to \(validity)",
        sessionEnded: false)
    }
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
    } catch let step as MailboxStep {
      var failure = await failure(step.error)
      if failure.kind == .mailboxNotFound { failure.mailbox = step.mailbox }
      throw failure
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

/// A failure of a step that concerns one mailbox (see `IMAPProviderSession.naming`).
private struct MailboxStep: Error {
  let error: any Error
  let mailbox: String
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
