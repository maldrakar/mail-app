import Foundation
import MailModel
import MailProvider
import Synchronization

/// A ``MailProvider/MailProvider`` whose sessions read and change a ``FakeMailServer``.
public struct FakeMailProvider: MailProvider {
  /// The server sessions talk to.
  public let server: FakeMailServer

  /// Creates a provider for `server`.
  public init(server: FakeMailServer) {
    self.server = server
  }

  public func openSession() async throws -> any MailProviderSession {
    if let event = server.record(.openSession, .openSession) {
      switch event.action {
      case .fail(var error):
        error.sessionEnded = true
        throw error
      case .hang:
        try await server.hang()
      case .perform(let action):
        action()
      }
    }
    return FakeMailSession(server: server, writeSupport: server.writeSupport)
  }

  public var filesSentMessagesItself: Bool { server.filesSentMessagesItself }

  /// Answers from the server's script
  /// (``FakeMailServer/scriptSubmissionNext(_:server:handedOver:)``), or accepts the message;
  /// records it in ``FakeMailServer/submissions`` either way.
  ///
  /// `beforeCommitting` is called once for the outcomes that get as far as handing over the
  /// whole message: an acceptance (scripted or not), a scripted
  /// ``MailProvider/SubmissionOutcome/mayHaveBeenAccepted(_:)``, and a scripted refusal of the
  /// whole message (``MailProvider/OutgoingFailure/Reason/refused(temporary:)``, the final
  /// answer), unless the script says otherwise. It is not called for any other scripted failure
  /// (no answer, a credential, a rejected sign-in, a refused recipient, the recipient limit, a
  /// message too large, a missing capability, ...), nor for a file that cannot be read or an
  /// envelope without recipients. When it throws, the submission answers
  /// ``MailProvider/SubmissionOutcome/notSent(_:)`` with
  /// ``MailProvider/OutgoingFailure/Reason/stoppedBeforeCommitting`` instead of the scripted
  /// outcome (which is used up), and is recorded so.
  public func submit(
    _ message: OutgoingMessageFile, envelope: SubmissionEnvelope,
    beforeCommitting: @Sendable () async throws -> Void
  ) async -> SubmissionResult {
    if let event = server.record(.submit(envelope), .submit) {
      switch event.action {
      case .fail(let error):
        preconditionFailure(
          "FakeMailServer: script submissions with scriptSubmissionNext, not \(error)")
      case .hang:
        do {
          try await server.hang()
        } catch {
          let failure = OutgoingFailure(
            .noAnswer(.cancelled), detail: "the submission was cancelled")
          return SubmissionResult(outcome: .notSent(failure), server: nil)
        }
      case .perform(let action):
        action()
      }
    }
    return await server.submit(
      message.file, envelope: envelope, beforeCommitting: beforeCommitting)
  }

  /// Answers from the server's script (``FakeMailServer/failOutgoingCheckNext(_:)``), or
  /// reports what the server offers.
  public func checkOutgoingServer() async throws(OutgoingFailure) -> OutgoingServerInfo {
    if let event = server.record(.checkOutgoingServer, .checkOutgoingServer) {
      switch event.action {
      case .fail(let error):
        preconditionFailure(
          "FakeMailServer: script checks with failOutgoingCheckNext, not \(error)")
      case .hang:
        do {
          try await server.hang()
        } catch {
          throw OutgoingFailure(.noAnswer(.cancelled), detail: "the check was cancelled")
        }
      case .perform(let action):
        action()
      }
    }
    return try server.checkOutgoing()
  }
}

/// A session on a ``FakeMailServer``. Streams read the server lazily, element by element, so a
/// test can change the server while the code under test reads.
///
/// It is as strict as the IMAP provider where the contract leaves room: header batches are all
/// or nothing, a change or body stream left before its end ends the session (a header fetch
/// holds nothing open between batches, in either order), and a stream read after the session
/// ended throws.
final class FakeMailSession: MailProviderSession {
  private let server: FakeMailServer
  private let state = Mutex(SessionState())
  let writeSupport: WriteSupport

  private struct SessionState {
    var busy = false
    var endReason: String?
  }

  /// The size of body chunks.
  static let chunkSize = 16 * 1024

  init(server: FakeMailServer, writeSupport: WriteSupport) {
    self.server = server
    self.writeSupport = writeSupport
  }

  var isUsable: Bool { state.withLock { $0.endReason == nil } }

  func listMailboxes() async throws -> [ProviderMailbox] {
    try await perform(.listMailboxes, .listMailboxes) { server.listing }
  }

  func status(of mailbox: String) async throws -> MailboxStatus {
    try await perform(.status(mailbox), .status) {
      try server.withMailbox(mailbox) { FakeMailServer.status($0, $1) }
    }
  }

  func messageUIDs(in mailbox: String, validity: MailboxValidity) async throws -> MessageUIDSet {
    try await perform(.messageUIDs(mailbox), .messageUIDs) {
      try server.withMailbox(mailbox) { box, _ in
        try Self.check(box, validity)
        return box.uids
      }
    }
  }

  nonisolated(nonsending) func fetchHeaders<Result>(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet,
    options: HeaderFetchOptions,
    _ body: (ProviderStream<[MessageHeader]>) async throws -> Result
  ) async throws -> Result {
    try await performStream(
      .fetchHeaders(mailbox, uids: uids, options: options), .fetchHeaders,
      holdsStreamOpen: false,
      setUp: { () -> @Sendable () throws -> [MessageHeader]? in
        let leftOut = server.takeLeftOut(uids)
        let (path, batches) = try server.withMailbox(mailbox) { box, _ in
          try Self.check(box, validity)
          let present = box.uids.intersection(uids).subtracting(leftOut)
          return (
            box.info.path,
            present.batches(ofAtMost: options.batchSize, newestFirst: options.order == .newestFirst)
          )
        }
        let remaining = Mutex(batches[...])
        let server = server
        let minimal = options.detail == .minimal
        return {
          while let batch = remaining.withLock({ $0.popFirst() }) {
            // Messages removed since the call started are skipped, as a server does.
            let (headers, oversized) = server.state.withLock { state in
              let mailbox = state.mailboxes[path]
              let messages = mailbox?.messages ?? [:]
              let order =
                options.order == .newestFirst ? Array(batch.descending) : Array(batch.ascending)
              let present = order.filter { messages[$0] != nil }
              // Like IMAP: the batch fails at its oldest message whose header cannot be taken
              // at this detail, and nothing of it is delivered.
              let oversized = present.sorted().lazy.compactMap { uid in
                mailbox?.oversized[uid].flatMap { minimal && !$0.evenMinimal ? nil : (uid, $0) }
              }.first
              return (
                present.compactMap { uid in
                  messages[uid].map { minimal ? Self.minimal($0.header) : $0.header }
                }, oversized
              )
            }
            if let (uid, unreadable) = oversized {
              // A batch of one UID names its message even when the server would not.
              let named = unreadable.reportsUID || batch.count == 1
              throw MailProviderError(
                .messageTooLarge, unreadable.detail, uid: named ? uid : nil, sessionEnded: true)
            }
            if !headers.isEmpty { return headers }
          }
          return nil
        }
      }, body)
  }

  nonisolated(nonsending) func fetchChanges<Result>(
    in mailbox: String, since: SyncPoint, known: MessageUIDSet,
    _ body: (ProviderStream<MessageChange>) async throws -> Result
  ) async throws -> Result {
    try await performStream(
      .fetchChanges(mailbox, since: since, known: known), .fetchChanges, holdsStreamOpen: true,
      setUp: { () -> @Sendable () throws -> MessageChange? in
        let changes = try server.withMailbox(mailbox) { box, state in
          try Self.check(box, since.validity)
          return Self.changes(box, since: since, known: known, detection: state.changeDetection)
        }
        let remaining = Mutex(changes[...])
        return { remaining.withLock { $0.popFirst() } }
      }, body)
  }

  nonisolated(nonsending) func fetchBody<Result>(
    in mailbox: String, validity: MailboxValidity, uid: UInt32,
    _ body: (ProviderStream<Data>) async throws -> Result
  ) async throws -> Result {
    try await performStream(
      .fetchBody(mailbox, uid: uid), .fetchBody, holdsStreamOpen: true,
      setUp: { () -> @Sendable () throws -> Data? in
        let content = try server.withMailbox(mailbox) { box, _ in
          try Self.check(box, validity)
          return box.messages[uid]?.body
        }
        let offset = Mutex(0)
        return {
          guard let content else {
            throw MailProviderError(
              .messageNotFound, "no message with UID \(uid)", uid: uid, sessionEnded: false)
          }
          return offset.withLock { offset -> Data? in
            guard offset < content.count else { return nil }
            let end = min(offset + Self.chunkSize, content.count)
            defer { offset = end }
            return content.subdata(in: offset..<end)
          }
        }
      }, body)
  }

  // MARK: Changing messages

  func changeFlags(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet, _ change: FlagEdit
  ) async throws {
    try Self.check(change)
    if uids.isEmpty || change.isEmpty { return }
    try await performWrite(.changeFlags(mailbox, uids: uids, change), .changeFlags) { stepDone in
      if !change.addFlags.isEmpty || !change.addKeywords.isEmpty {
        try server.storeFlags(
          in: mailbox, validity: validity, uids: uids, change.addFlags, change.addKeywords,
          adding: true)
        try await stepDone()
      }
      if !change.removeFlags.isEmpty || !change.removeKeywords.isEmpty {
        try server.storeFlags(
          in: mailbox, validity: validity, uids: uids, change.removeFlags, change.removeKeywords,
          adding: false)
        try await stepDone()
      }
    }
  }

  func moveMessages(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet, to target: String
  ) async throws -> MoveResult {
    try Self.check(source: mailbox, target: target)
    if uids.isEmpty { return MoveResult(newUIDs: .notReported, sources: .removed) }
    let support = writeSupport
    return try await performWrite(.moveMessages(mailbox, uids: uids, to: target), .moveMessages) {
      stepDone in
      switch support.move {
      case .singleStep:
        let moved = try server.copy(
          from: mailbox, validity: validity, uids: uids, to: target, removingSources: true)
        try await stepDone()
        return MoveResult(newUIDs: server.newUIDs(moved, support), sources: .removed)
      case .copyThenRemove:
        let copied = try server.copy(
          from: mailbox, validity: validity, uids: uids, to: target, removingSources: false)
        try await stepDone()
        // As the IMAP provider: only the sources the copy's report names are marked and
        // removed; without a report the source stays untouched.
        let newUIDs = server.newUIDs(copied, support)
        guard case .reported = newUIDs else {
          return MoveResult(newUIDs: .notReported, sources: .untouched)
        }
        let sources = MessageUIDSet(uids: copied.uids.keys)
        try server.storeFlags(
          in: mailbox, validity: validity, uids: sources, .deleted, [], adding: true)
        try await stepDone()
        try server.expungeDeleted(in: mailbox, validity: validity, uids: sources)
        try await stepDone()
        return MoveResult(newUIDs: newUIDs, sources: .removed)
      }
    }
  }

  func copyMessages(
    in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet, to target: String
  ) async throws -> NewUIDs {
    try Self.check(source: mailbox, target: target)
    if uids.isEmpty { return .notReported }
    let support = writeSupport
    return try await performWrite(.copyMessages(mailbox, uids: uids, to: target), .copyMessages) {
      stepDone in
      let copied = try server.copy(
        from: mailbox, validity: validity, uids: uids, to: target, removingSources: false)
      try await stepDone()
      return server.newUIDs(copied, support)
    }
  }

  func removeMessages(in mailbox: String, validity: MailboxValidity, uids: MessageUIDSet)
    async throws
  {
    if uids.isEmpty { return }
    let support = writeSupport
    try await performWrite(.removeMessages(mailbox, uids: uids), .removeMessages) { stepDone in
      try server.storeFlags(in: mailbox, validity: validity, uids: uids, .deleted, [], adding: true)
      try await stepDone()
      guard support.removesChosenMessages else {
        throw MailProviderError(
          .unsupported, "the server cannot remove chosen messages only: they stay marked deleted",
          sessionEnded: false)
      }
      try server.expungeDeleted(in: mailbox, validity: validity, uids: uids)
      try await stepDone()
    }
  }

  func appendMessage(
    from file: URL, to mailbox: String, flags: MessageFlags, receivedDate: Date?
  ) async throws -> NewUID {
    let support = writeSupport
    return try await performWrite(.appendMessage(mailbox, flags: flags), .appendMessage) {
      stepDone in
      let added = try server.appendMessage(
        from: file, to: mailbox, flags: flags, date: receivedDate, support: support)
      try await stepDone()
      return added
    }
  }

  /// Refuses a flag change that adds and removes the same flag or keyword, or names a keyword
  /// that is not an IMAP atom, as the IMAP provider does.
  private static func check(_ change: FlagEdit) throws {
    let removedKeywords = Set(change.removeKeywords.map { $0.lowercased() })
    guard change.addFlags.isDisjoint(with: change.removeFlags),
      !change.addKeywords.contains(where: { removedKeywords.contains($0.lowercased()) })
    else {
      throw MailProviderError(
        .invalidRequest, "a flag change adds and removes the same flag or keyword",
        sessionEnded: false)
    }
    let special: Set<Character> = ["(", ")", "{", " ", "%", "*", "\"", "\\", "]"]
    for keyword in change.addKeywords.union(change.removeKeywords) {
      let valid =
        !keyword.isEmpty
        && keyword.allSatisfy { $0.isASCII && !$0.isWhitespace && !special.contains($0) }
        && keyword.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
      guard valid else {
        throw MailProviderError(
          .invalidRequest, "\"\(keyword)\" cannot be a keyword", sessionEnded: false)
      }
    }
  }

  private static func check(source: String, target: String) throws {
    guard FakeMailServer.normalized(source) != FakeMailServer.normalized(target) else {
      throw MailProviderError(
        .invalidRequest, "the target of a copy or a move is its source, \(source)",
        sessionEnded: false)
    }
  }

  func close() async {
    server.state.withLock { $0.calls.append(.close) }
    await server.passCloseGate()
    state.withLock { $0.endReason = $0.endReason ?? "closed by the caller" }
  }

  // MARK: Machinery

  /// Runs a non-streamed operation under the session's rules.
  private func perform<T>(
    _ call: FakeMailServer.Call, _ operation: FakeMailServer.Operation, _ work: () throws -> T
  ) async throws -> T {
    try begin()
    defer { finish() }
    do {
      if let event = server.record(call, operation) { try await run(event) }
      return try work()
    } catch {
      throw fail(error)
    }
  }

  /// Runs an operation that changes messages under the session's rules. `work` calls its
  /// argument after each step it took on the server; a scripted event with `afterElements` set
  /// applies once that many steps are done, or after the last one (a lost answer).
  private func performWrite<T>(
    _ call: FakeMailServer.Call, _ operation: FakeMailServer.Operation,
    _ work: (_ stepDone: () async throws -> Void) async throws -> T
  ) async throws -> T {
    try begin()
    defer { finish() }
    do {
      let event = server.record(call, operation)
      if let event, event.afterElements <= 0 { try await run(event) }
      var pending = event.flatMap { $0.afterElements > 0 ? $0 : nil }
      var done = 0
      let result = try await work {
        done += 1
        if let due = pending, done >= due.afterElements {
          pending = nil
          try await run(due)
        }
      }
      if let due = pending { try await run(due) }
      return result
    } catch {
      throw fail(error)
    }
  }

  /// Applies a scripted event at the point it is due.
  private func run(_ event: FakeMailServer.ScriptedEvent) async throws {
    switch event.action {
    case .fail(let error): throw error
    case .hang: try await server.hang()
    case .perform(let action): action()
    }
  }

  /// Runs a streamed operation: `setUp` checks the request and returns the element producer;
  /// scripted failures interrupt the stream after the scripted number of elements. With
  /// `holdsStreamOpen`, leaving `body` before the stream ended ends the session, as IMAP does
  /// when a response is left half-read.
  private nonisolated(nonsending) func performStream<Element: Sendable, Result>(
    _ call: FakeMailServer.Call, _ operation: FakeMailServer.Operation, holdsStreamOpen: Bool,
    setUp: () throws -> @Sendable () throws -> Element?,
    _ body: (ProviderStream<Element>) async throws -> Result
  ) async throws -> Result {
    try begin()
    defer { finish() }
    let event = server.record(call, operation)
    let produce: @Sendable () throws -> Element?
    do {
      if let event, event.afterElements <= 0 { try await run(event) }
      produce = try setUp()
    } catch {
      throw fail(error)
    }
    let pending = Mutex(event.flatMap { $0.afterElements > 0 ? $0 : nil })
    let delivered = Mutex(0)
    let finished = Mutex(false)
    let stream = ProviderStream<Element> { [self] in
      do {
        if let reason = state.withLock({ $0.endReason }) {
          throw MailProviderError.sessionHasEnded(reason)
        }
        let due = pending.withLock { pending -> FakeMailServer.ScriptedEvent? in
          guard let event = pending, delivered.withLock({ $0 }) >= event.afterElements else {
            return nil
          }
          pending = nil
          return event
        }
        if let due { try await run(due) }
        let element = try produce()
        if element == nil { finished.withLock { $0 = true } }
        if element != nil { delivered.withLock { $0 += 1 } }
        return element
      } catch {
        finished.withLock { $0 = true }
        throw fail(error)
      }
    }
    do {
      let result = try await body(stream)
      endIfLeftOpen(holdsStreamOpen, finished.withLock { $0 })
      return result
    } catch {
      endIfLeftOpen(holdsStreamOpen, finished.withLock { $0 })
      throw error
    }
  }

  private func endIfLeftOpen(_ holdsStreamOpen: Bool, _ finished: Bool) {
    guard holdsStreamOpen, !finished else { return }
    state.withLock { $0.endReason = $0.endReason ?? "a streamed result was left before its end" }
  }

  private func begin() throws {
    try state.withLock { state in
      if let reason = state.endReason { throw MailProviderError.sessionHasEnded(reason) }
      guard !state.busy else {
        throw MailProviderError(
          .invalidRequest, "another operation is running on this session", sessionEnded: false)
      }
      state.busy = true
    }
  }

  private func finish() {
    state.withLock { $0.busy = false }
  }

  /// Ends the session when `error` says so, and returns it as a provider error.
  private func fail(_ error: any Error) -> MailProviderError {
    let classified =
      error as? MailProviderError
      ?? MailProviderError(.permanent, "\(error)", sessionEnded: true)
    if classified.sessionEnded {
      state.withLock { $0.endReason = $0.endReason ?? classified.description }
    }
    return classified
  }

  private static func check(_ mailbox: FakeMailServer.MailboxState, _ validity: MailboxValidity)
    throws
  {
    let current = MailboxValidity(uidValidity: mailbox.validity)
    guard current == validity else {
      throw MailProviderError(
        .mailboxReset, "the validity of \(mailbox.info.path) is \(current), not \(validity)",
        sessionEnded: false)
    }
  }

  private static func minimal(_ header: MessageHeader) -> MessageHeader {
    MessageHeader(
      uid: header.uid, receivedDate: header.receivedDate, size: header.size, flags: header.flags,
      keywords: header.keywords)
  }

  /// The changes for `known` since `since`: from the change history when there is a usable
  /// cursor (removals from the history, or by comparing every UID without one), otherwise
  /// every known message's flags (the fallback). Removals come first.
  static func changes(
    _ mailbox: FakeMailServer.MailboxState, since: SyncPoint, known: MessageUIDSet,
    detection: FakeMailServer.ChangeDetection
  ) -> [MessageChange] {
    let present = mailbox.uids
    var changes: [MessageChange] = []
    if detection != .comparison, let cursor = since.cursor?.modSequence,
      cursor <= mailbox.highestModSequence
    {
      let removed =
        detection == .history
        ? MessageUIDSet(uids: mailbox.removed.filter { $0.modSequence > cursor }.map(\.uid))
          .intersection(known)
        : known.subtracting(present)
      if !removed.isEmpty { changes.append(.removed(removed)) }
      for uid in present.intersection(known).ascending {
        guard let message = mailbox.messages[uid], message.modSequence > cursor else { continue }
        changes.append(
          .flags(uid: uid, flags: message.header.flags, keywords: message.header.keywords))
      }
    } else {
      let removed = known.subtracting(present)
      if !removed.isEmpty { changes.append(.removed(removed)) }
      for uid in present.intersection(known).ascending {
        guard let header = mailbox.messages[uid]?.header else { continue }
        changes.append(.flags(uid: uid, flags: header.flags, keywords: header.keywords))
      }
    }
    return changes
  }
}
