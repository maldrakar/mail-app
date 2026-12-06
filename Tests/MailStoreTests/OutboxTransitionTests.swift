import Foundation
import MailModel
import Testing

@testable import MailStore

@Suite struct OutboxTransitionTests {
  private let start = SendingWorld.start

  /// What a transition does to an entry.
  enum Outcome: Equatable {
    /// The entry is in this state afterwards.
    case lands(OutboxState)
    /// The entry left the outbox, and nothing else was made of it.
    case gone
    /// The entry left the outbox and came back as a draft.
    case draft
    /// Nothing changed and nothing was thrown (a transition of the whole account).
    case unchanged
    /// A new entry was queued; this one did not move.
    case newEntry
  }

  /// The allowed transitions, written from the transition table of ``OutboxState``, not read
  /// from the store: every pair missing here must be refused.
  static let allowed: [OutboxTransition: [OutboxState: Outcome]] = [
    .queue: Dictionary(uniqueKeysWithValues: OutboxState.allCases.map { ($0, .newEntry) }),
    .beginAttempt: [.queued: .lands(.sending), .waiting: .lands(.sending)],
    .markEndOfData: [.sending: .lands(.awaitingAnswer)],
    .recordFailure: [.sending: .lands(.waiting), .awaitingAnswer: .lands(.waiting)],
    .markMayHaveBeenSent: [.awaitingAnswer: .lands(.mayHaveBeenSent)],
    .settleInterrupted: [
      .queued: .unchanged, .waiting: .unchanged, .sending: .lands(.queued),
      .awaitingAnswer: .lands(.mayHaveBeenSent), .mayHaveBeenSent: .unchanged,
      .sentCopyWaiting: .unchanged,
    ],
    .sendAgain: [.mayHaveBeenSent: .lands(.queued), .waiting: .lands(.waiting)],
    .recordSent: [.awaitingAnswer: .gone, .mayHaveBeenSent: .gone],
    .fileSentCopy: [.sentCopyWaiting: .gone],
    .returnToDrafts: [
      .queued: .draft, .waiting: .draft, .sending: .draft, .awaitingAnswer: .draft,
    ],
    .discard: [.queued: .gone, .waiting: .gone, .mayHaveBeenSent: .gone, .sentCopyWaiting: .gone],
  ]

  /// Every transition from every state: an allowed one lands where the table says, a refused
  /// one throws and changes nothing; the other account's entry never moves.
  @Test(arguments: OutboxState.allCases, OutboxTransition.allCases)
  func everyTransitionIsAllowedFromItsStatesOnly(
    _ state: OutboxState, _ transition: OutboxTransition
  ) async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let account = world.first.id
    let id = try await world.entry(in: state, of: world.first, "Entry")
    let other = try await world.entry(in: state, of: world.second, "Other")
    // Both can be the server's answer to the end of data.
    let failure = SendFailure(reason: .temporary, message: "451 Try again later")
    let refusal = SendFailure(reason: .permanent, message: "554 Rejected")
    let start = start
    let call: @Sendable () async throws -> Void =
      switch transition {
      case .queue: { try await world.queue(world.first, "New") }
      case .beginAttempt: { try await store.beginAttempt(id, at: start) }
      case .markEndOfData: { try await store.markEndOfData(id) }
      case .recordFailure: { try await store.recordSendFailure(id, failure, at: start) }
      case .markMayHaveBeenSent: { try await store.markMayHaveBeenSent(id, at: start) }
      case .settleInterrupted:
        { _ = try await store.settleInterruptedSends(of: account, at: start) }
      case .sendAgain: { try await store.sendAgain(id) }
      case .recordSent: { _ = try await store.recordSent(id, at: start, copy: .none) }
      case .fileSentCopy: { _ = try await store.fileSentCopy(id, as: .none) }
      case .returnToDrafts: { _ = try await store.returnToDrafts(id, reason: refusal, at: start) }
      case .discard: { try await store.discardOutboxEntry(id) }
      }
    let before = try await world.snapshot()

    if let outcome = Self.allowed[transition]?[state] {
      try await call()
      let entry = try await store.outboxEntry(id)
      switch outcome {
      case .lands(let next):
        #expect(entry?.state == next)
      case .gone:
        #expect(entry == nil)
        #expect(try await store.drafts(of: account).isEmpty)
        #expect(try await store.pendingOperations(of: account).isEmpty)
      case .draft:
        #expect(entry == nil)
        let drafts = try await store.drafts(of: account)
        #expect(drafts.count == 1 && drafts.first?.returned?.reason == refusal)
      case .unchanged:
        #expect(try await world.snapshot() == before)
      case .newEntry:
        #expect(entry?.state == state)
        #expect(try await store.outbox(of: account).count == 2)
      }
    } else {
      await #expect(throws: OutgoingMailError.transitionNotAllowed(id, from: state, transition)) {
        try await call()
      }
      #expect(try await world.snapshot() == before)
    }
    #expect(try await store.outbox(of: world.second.id).map(\.id) == [other])
    #expect(try await store.outboxEntry(other)?.state == state)
    #expect(try await store.drafts(of: world.second.id).isEmpty)
    try await world.expectNoOrphans()
  }

  /// Once the end of data may have gone out, only the server's refusal of it proves the message
  /// unsent: any other failure is refused by both the failure and the return to drafts, and
  /// goes through "may have been sent". Before the end of data, every failure is recorded.
  @Test(arguments: SendFailure.Reason.allCases)
  func onlyARefusedEndOfDataProvesAMessageUnsent(_ reason: SendFailure.Reason) async throws {
    let world = try await SendingWorld.make()
    defer { world.remove() }
    let store = world.store
    let failing = try await world.entry(in: .awaitingAnswer, of: world.first, "Failing")
    let returning = try await world.entry(in: .awaitingAnswer, of: world.first, "Returning")
    let other = try await world.entry(in: .awaitingAnswer, of: world.second, "Other")
    let failure = SendFailure(reason: reason, message: "The answer")
    // Written here, not read from the model: a 4xx or 5xx reply to the end of data.
    let refusesEndOfData = [.temporary, .tooLarge, .permanent].contains(reason)
    #expect(failure.refusesEndOfData == refusesEndOfData)
    let before = try await world.snapshot()

    if refusesEndOfData {
      try await store.recordSendFailure(failing, failure, at: start)
      #expect(try await store.outboxEntry(failing)?.state == .waiting)
      let draft = try await store.returnToDrafts(returning, reason: failure, at: start)
      #expect(try await store.draft(draft)?.returned?.reason == failure)
      #expect(try await store.outboxEntry(returning) == nil)
    } else {
      await #expect(throws: OutgoingMailError.endOfDataNotRefused(failing, reason)) {
        try await store.recordSendFailure(failing, failure, at: start)
      }
      await #expect(throws: OutgoingMailError.endOfDataNotRefused(returning, reason)) {
        try await store.returnToDrafts(returning, reason: failure, at: start)
      }
      #expect(try await world.snapshot() == before)
      for id in [failing, returning] {
        try await store.markMayHaveBeenSent(id, at: start)
        #expect(try await store.outboxEntry(id)?.state == .mayHaveBeenSent)
      }
    }

    // Before the end of data, the same failure is recorded whatever it is.
    let sending = try await world.entry(in: .sending, of: world.first, "Sending")
    try await store.recordSendFailure(sending, failure, at: start)
    #expect(try await store.outboxEntry(sending)?.state == .waiting)
    #expect(try await store.outboxEntry(other)?.state == .awaitingAnswer)
    #expect(try await store.drafts(of: world.second.id).isEmpty)
  }
}
