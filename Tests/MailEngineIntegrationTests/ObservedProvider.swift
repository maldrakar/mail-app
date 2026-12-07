import Foundation
import MailModel
import MailProvider
import Synchronization

/// Watches and interferes with a provider's sessions: counts sign-ins, records header requests
/// and deliveries, and runs an action once a mailbox's header fetch has delivered a number of
/// batches (before the next one is read).
final class ProviderObserver: Sendable {
  struct Trigger: Sendable {
    var mailbox: String
    var afterBatches: Int
    var action: @Sendable () -> Void
  }

  private struct State {
    var sessions = 0
    var requests: [(mailbox: String, uids: MessageUIDSet)] = []
    var delivered: [String: MessageUIDSet] = [:]
    var batches: [String: Int] = [:]
    var trigger: Trigger?
    var losesNextMoveAnswer = false
  }

  private let state = Mutex(State())

  /// Sessions opened or attempted.
  var sessions: Int { state.withLock { $0.sessions } }

  /// Header requests in order.
  var requests: [(mailbox: String, uids: MessageUIDSet)] { state.withLock { $0.requests } }

  /// Every UID delivered to the engine, by mailbox.
  func delivered(in mailbox: String) -> MessageUIDSet {
    state.withLock { $0.delivered[mailbox] ?? MessageUIDSet() }
  }

  /// Makes the next move go through on the server and its answer get lost on the way back: the
  /// session ends, as when the connection drops after the command was sent.
  func loseNextMoveAnswer() {
    state.withLock { $0.losesNextMoveAnswer = true }
  }

  fileprivate func takeLostMoveAnswer() -> Bool {
    state.withLock { state in
      defer { state.losesNextMoveAnswer = false }
      return state.losesNextMoveAnswer
    }
  }

  func setTrigger(_ trigger: Trigger) {
    state.withLock { $0.trigger = trigger }
  }

  fileprivate func sessionOpening() { state.withLock { $0.sessions += 1 } }

  fileprivate func request(_ mailbox: String, _ uids: MessageUIDSet) {
    state.withLock { $0.requests.append((mailbox, uids)) }
  }

  fileprivate func beforeNextBatch(of mailbox: String) {
    let action = state.withLock { state -> (@Sendable () -> Void)? in
      guard let trigger = state.trigger, trigger.mailbox == mailbox,
        state.batches[mailbox, default: 0] >= trigger.afterBatches
      else { return nil }
      state.trigger = nil
      return trigger.action
    }
    action?()
  }

  fileprivate func deliver(_ batch: [MessageHeader], of mailbox: String) {
    state.withLock { state in
      state.batches[mailbox, default: 0] += 1
      state.delivered[mailbox, default: MessageUIDSet()] = state.delivered[
        mailbox, default: MessageUIDSet()
      ]
      .union(MessageUIDSet(uids: batch.map(\.uid)))
    }
  }
}

struct ObservedProvider: MailProvider {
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
  let observer: ProviderObserver

  func openSession() async throws -> any MailProviderSession {
    observer.sessionOpening()
    return ObservedSession(base: try await base.openSession(), observer: observer)
  }
}

private final class IteratorBox<Element: Sendable>: @unchecked Sendable {
  private var iterator: ProviderStream<Element>.AsyncIterator

  init(_ iterator: ProviderStream<Element>.AsyncIterator) { self.iterator = iterator }

  // Read by one task at a time, as the stream contract requires.
  func next() async throws -> Element? {
    var current = iterator
    defer { iterator = current }
    return try await current.next()
  }
}

private struct ObservedSession: MailProviderSession {
  func appendMessage(
    from file: URL, to mailbox: String, flags: MessageFlags, receivedDate: Date?
  ) async throws -> NewUID {
    try await base.appendMessage(
      from: file, to: mailbox, flags: flags, receivedDate: receivedDate)
  }

  let base: any MailProviderSession
  let observer: ProviderObserver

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
    observer.request(mailbox, uids)
    let observer = observer
    return try await base.fetchHeaders(
      in: mailbox, validity: validity, uids: uids, options: options
    ) { stream in
      let box = IteratorBox(stream.makeAsyncIterator())
      let watched = ProviderStream<[MessageHeader]> {
        observer.beforeNextBatch(of: mailbox)
        let batch = try await box.next()
        if let batch { observer.deliver(batch, of: mailbox) }
        return batch
      }
      return try await body(watched)
    }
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
    try await base.fetchBody(in: mailbox, validity: validity, uid: uid, body)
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
    let result = try await base.moveMessages(
      in: mailbox, validity: validity, uids: uids, to: target)
    if observer.takeLostMoveAnswer() {
      await base.close()
      throw MailProviderError(.transient, "the move's answer was lost", sessionEnded: true)
    }
    return result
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
