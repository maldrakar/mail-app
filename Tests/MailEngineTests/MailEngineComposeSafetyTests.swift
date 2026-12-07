import Foundation
import MailContent
import MailModel
import MailProvider
import MailProviderTestSupport
import MailSync
import Synchronization
import Testing

@testable import MailEngine
@testable import MailStore

/// A value tests change from `@Sendable` closures (store hooks).
final class ComposeRecorder<Value: Sendable>: Sendable {
  private let state: Mutex<Value>

  init(_ value: Value) { state = Mutex(value) }

  var value: Value { state.withLock { $0 } }

  @discardableResult
  func update<Result: Sendable>(_ change: @Sendable (inout Value) -> Result) -> Result {
    state.withLock { change(&$0) }
  }
}

/// Composing and sending while other calls run at once, or a step fails: what the user does
/// with the outbox during an attempt, restores at once, a crash around queueing, an edit
/// saved during a send, and the calls a client needs around drafts and outcomes.
extension MailEngineComposeTests {
  struct Unexpected: Error {}

  static let refusal = SubmissionOutcome.notSent(
    OutgoingFailure(
      .recipientRefused(address: "nobody@example.org", temporary: false),
      serverText: "550 5.1.1 no such user", detail: "the server refused a recipient"))

  /// A message the outbox returned to Alice as a draft, with the attachment "r.bin".
  static func returnedDraft(
    _ rig: Rig, _ engine: MailEngine,
    server: OutgoingServerInfo? = FakeMailServer.defaultOutgoingInfo,
    refusedWith refusal: SubmissionOutcome = refusal
  ) async throws -> Draft {
    rig.aliceServer.scriptSubmissionNext(refusal, server: server)
    let draft = try await engine.createDraft(
      for: rig.alice.id, to: [EmailAddress(address: "nobody@example.org")], subject: "Back",
      text: "Come back.")
    _ = try await engine.addAttachment(try rig.file("r.bin", attachment), to: draft.id)
    guard case .returned(let returned) = try await engine.sendDraft(draft.id).outcome else {
      throw Unexpected()
    }
    return returned
  }

  /// Runs `action` once, the first time `transition` commits.
  static func once(
    after transition: OutboxTransition, in database: MailDatabase,
    _ action: @escaping @Sendable () async throws -> Void
  ) {
    let first = ComposeRecorder(true)
    database.outboxCommittedTestHook.withLock {
      $0 = { committed in
        guard committed == transition,
          first.update({ value in
            defer { value = false }
            return value
          })
        else { return }
        try await action()
      }
    }
  }

  // MARK: The user's actions during an attempt

  /// While an attempt is in flight, at each step it saved, discarding and marking as sent are
  /// refused, and so is taking back once the end of data may be out; the attempt's own answer
  /// decides. Taken back before its end of data, the attempt stops there and nothing is sent.
  @Test func theUsersActionsRespectAnAttemptInFlight() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let database = engine.database
    let to = [EmailAddress(address: "x@example.org")]

    for state in [OutboxState.sending, .awaitingAnswer] {
      let refused = ComposeRecorder<[OutgoingMailError]>([])
      let step: OutboxTransition = state == .sending ? .beginAttempt : .markEndOfData
      Self.once(after: step, in: database) {
        let entry = try #require(try await engine.outbox(of: rig.alice.id).first)
        #expect(entry.state == state)
        var actions: [@Sendable () async throws -> Void] = [
          { try await engine.discardFromOutbox(entry.id) },
          // The store call the engine's markAsSent makes, in its own transaction (the
          // engine's call would wait for this attempt to end).
          { _ = try await database.markAsSent(entry.id, at: rig.clock.now, copy: .none) },
        ]
        if state == .awaitingAnswer {
          actions.append { _ = try await engine.returnToDrafts(entry.id) }
        }
        for action in actions {
          do {
            try await action()
          } catch let error as OutgoingMailError {
            refused.update { $0.append(error) }
          }
        }
      }
      let accepted = rig.aliceServer.acceptedSubmissions.count

      let result = try await engine.send(
        from: rig.alice.id, to: to, subject: "In flight", text: "-")

      database.outboxCommittedTestHook.withLock { $0 = nil }
      var expected: [OutgoingMailError] = [
        .transitionNotAllowed(result.entry, from: state, .discard),
        .transitionNotAllowed(result.entry, from: state, .recordSent),
      ]
      if state == .awaitingAnswer {
        expected.append(.transitionNotAllowed(result.entry, from: state, .returnToDrafts))
      }
      #expect(refused.value == expected)
      #expect(result.outcome == .sent)
      #expect(rig.aliceServer.acceptedSubmissions.count == accepted + 1)
      #expect(try await engine.drafts(of: rig.alice.id).isEmpty)
    }

    // Taken back while `sending`: the attempt stops before the end of data. The store call the
    // engine's returnToDrafts makes, without the restore that follows it there: the message's
    // file stays, so that the attempt goes on to its end of data and stops at it.
    let taken = ComposeRecorder<DraftID?>(nil)
    Self.once(after: .beginAttempt, in: database) {
      let entry = try #require(try await engine.outbox(of: rig.alice.id).first)
      let draft = try await database.takeBackToDrafts(entry.id, at: rig.clock.now)
      taken.update { $0 = draft }
    }
    let accepted = rig.aliceServer.acceptedSubmissions.count
    let result = try await engine.send(
      from: rig.alice.id, to: to, subject: "Taken back", text: "Not yet.")
    database.outboxCommittedTestHook.withLock { $0 = nil }
    guard case .returned(let draft) = result.outcome else {
      Issue.record("not returned: \(result.outcome)")
      return
    }
    #expect(draft.id == taken.value)
    #expect(draft.returned?.reason.reason == .takenBack)
    #expect(try await engine.restoreReturnedMessage(draft.id).content.text == "Not yet.\n")
    #expect(rig.aliceServer.acceptedSubmissions.count == accepted)
    let stopped = try #require(rig.aliceServer.submissions.last)
    guard case .notSent(let failure) = stopped.outcome,
      case .stoppedBeforeCommitting = failure.reason
    else {
      Issue.record("not stopped before its end: \(stopped.outcome)")
      return
    }
    #expect(try await engine.outbox(of: rig.alice.id).isEmpty)

    // A message that may have been sent is not taken back.
    rig.aliceServer.scriptSubmissionNext(Self.lostAnswer)
    let maybe = try await engine.send(from: rig.alice.id, to: to, subject: "Maybe", text: "-")
    #expect(Self.entry(maybe.outcome)?.state == .mayHaveBeenSent)
    await #expect(
      throws: OutgoingMailError.transitionNotAllowed(
        maybe.entry, from: .mayHaveBeenSent, .returnToDrafts)
    ) { try await engine.returnToDrafts(maybe.entry) }
    #expect(try await engine.outbox(of: rig.alice.id).map(\.state) == [.mayHaveBeenSent])
  }

  // MARK: Restores at once

  /// Restores of one returned message made at once (and an edit, which restores first)
  /// restore it once: its attachment is there once, and the edit stays.
  @Test func restoresMadeAtOnceRestoreOnce() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()

    for round in 1...20 {
      let returned = try await Self.returnedDraft(rig, engine)
      async let first = engine.restoreReturnedMessage(returned.id)
      async let second = engine.restoreReturnedMessage(returned.id)
      async let edited = engine.updateDraft(
        returned.id, to: [EmailAddress(address: "somebody@example.org")], cc: [], bcc: [],
        subject: "Back", text: "Edited \(round).")
      _ = try await [first, second, edited]

      let stored = try #require(try await engine.draft(returned.id))
      #expect(stored.attachments.map(\.name) == ["r.bin"], "round \(round)")
      #expect(stored.content.text == "Edited \(round).", "round \(round)")
      #expect(stored.returned?.file == nil)
      #expect(rig.outgoingFiles(of: rig.alice).count == 1, "round \(round)")
      try await engine.discardDraft(returned.id)
    }
    #expect(rig.outgoingFiles(of: rig.alice).isEmpty)
  }

  /// A call that read the draft before another call's restore committed, and reads the
  /// returned message's file only after that restore deleted it, gets the draft as restored
  /// (or, for a send, sends it as restored): never "cannot be read". The other call runs, to its
  /// end, in the hook between the first call's read of the draft and its read of the file.
  @Test func aCallThatFindsTheFileOfARestoreBeforeItGetsTheRestoredDraft() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()

    /// Runs `call` on a returned draft, with a whole restore made in the hook the first time.
    func racing<T: Sendable>(
      _ call: @Sendable (Draft) async throws -> T
    ) async throws -> (draft: Draft, restored: Draft?, result: T) {
      let returned = try await Self.returnedDraft(rig, engine)
      let first = ComposeRecorder(true)
      let restored = ComposeRecorder<Draft?>(nil)
      let files = ComposeRecorder<Int?>(nil)
      engine.returnedFileReadTestHook.withLock {
        $0 = { id in
          guard id == returned.id,
            first.update({ value in
              defer { value = false }
              return value
            })
          else { return }
          let done = try await engine.restoreReturnedMessage(id)
          restored.update { $0 = done }
          files.update { $0 = rig.outgoingFiles(of: rig.alice).count }
        }
      }
      defer { engine.returnedFileReadTestHook.withLock { $0 = nil } }
      let result = try await call(returned)
      // The other restore ran in between, and its file was gone: only the attachment is left.
      #expect(restored.value?.returned?.file == nil)
      #expect(files.value == 1)
      return (returned, restored.value, result)
    }

    // A restore.
    let restore = try await racing { try await engine.restoreReturnedMessage($0.id) }
    #expect(restore.result == restore.restored)
    #expect(restore.result.attachments.map(\.name) == ["r.bin"])
    #expect(restore.result.content.text == "Come back.\n")
    try await engine.discardDraft(restore.draft.id)

    // An edit, which restores first: the edit is kept, with the attachment once.
    let edit = try await racing {
      try await engine.updateDraft(
        $0.id, to: [EmailAddress(address: "somebody@example.org")], cc: [], bcc: [],
        subject: "Back", text: "Edited.")
    }
    #expect(edit.result.content.text == "Edited.")
    #expect(edit.result.attachments.map(\.name) == ["r.bin"])
    #expect(rig.outgoingFiles(of: rig.alice).count == 1)
    try await engine.discardDraft(edit.draft.id)

    // Showing it: it is the draft's own content now.
    let shown = try await racing { try await engine.returnedMessageContent(of: $0.id) }
    #expect(shown.result == nil)
    try await engine.discardDraft(shown.draft.id)

    // Sending it: the draft as restored is sent.
    let accepted = rig.aliceServer.acceptedSubmissions.count
    let sent = try await racing { try await engine.sendDraft($0.id) }
    #expect(sent.result.outcome == .sent)
    #expect(rig.aliceServer.acceptedSubmissions.count == accepted + 1)
    #expect(try await engine.draft(sent.draft.id) == nil)
    #expect(try await engine.drafts(of: rig.alice.id).isEmpty)
  }

  // MARK: A crash around queueing

  /// A crash in the step that queues a draft (its transaction rolled back), or right after it
  /// (committed), leaves either the draft or the queued message: never both, never neither.
  @Test func aCrashAroundQueueingLeavesTheDraftOrTheMessage() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let database = engine.database

    for committed in [false, true] {
      let subject = committed ? "After" : "During"
      let draft = try await engine.createDraft(
        for: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: subject,
        text: "-")
      if committed {
        database.outboxCommittedTestHook.withLock {
          $0 = { if $0 == .queue { throw SimulatedCrash() } }
        }
      } else {
        database.outboxTestHook.withLock { $0 = { if $0 == .queue { throw SimulatedCrash() } } }
      }

      await #expect(throws: SimulatedCrash.self) { try await engine.sendDraft(draft.id) }

      database.outboxCommittedTestHook.withLock { $0 = nil }
      database.outboxTestHook.withLock { $0 = nil }
      let draftKept = try await engine.draft(draft.id) != nil
      let queued = try await engine.outbox(of: rig.alice.id).filter {
        $0.message.subject == subject
      }
      #expect(draftKept != !queued.isEmpty, "\(subject): both or neither")
      #expect(draftKept == !committed)
      #expect(queued.map(\.state) == (committed ? [.queued] : []))
    }
  }

  // MARK: An edit during a send

  /// An edit saved while the draft is being sent is never lost: the send starts again with the
  /// draft as saved. A draft that keeps changing is not sent; the call says so.
  @Test func anEditSavedDuringASendIsNotLost() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let database = engine.database
    let draft = try await engine.createDraft(
      for: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "Edited",
      text: "First.")
    let calls = ComposeRecorder(0)
    database.queueTestHook.withLock {
      $0 = {
        guard
          calls.update({
            $0 += 1
            return $0
          }) == 1
        else { return }
        var content = try #require(try await database.draft(draft.id)).content
        content.text = "Second."
        try await database.updateDraft(draft.id, content, at: rig.clock.now)
      }
    }

    let result = try await engine.sendDraft(draft.id)

    #expect(result.outcome == .sent)
    #expect(calls.value == 2)
    let sent = Self.text(try #require(rig.aliceServer.acceptedSubmissions.last))
    #expect(sent.contains("Second."))
    #expect(!sent.contains("First."))
    #expect(try await engine.draft(draft.id) == nil)

    // Changed at every try: not sent, the last edit kept.
    let other = try await engine.createDraft(
      for: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "Busy",
      text: "One.")
    let edits = ComposeRecorder(0)
    database.queueTestHook.withLock {
      $0 = {
        let edit = edits.update {
          $0 += 1
          return $0
        }
        var content = try #require(try await database.draft(other.id)).content
        content.text = "Edit \(edit)."
        try await database.updateDraft(other.id, content, at: rig.clock.now)
      }
    }
    await #expect(throws: OutgoingMailError.draftChanged(other.id)) {
      try await engine.sendDraft(other.id)
    }
    database.queueTestHook.withLock { $0 = nil }
    #expect(try await engine.draft(other.id)?.content.text == "Edit 3.")
    #expect(try await engine.outbox(of: rig.alice.id).isEmpty)
    #expect(rig.aliceServer.submissions.count == 1)
  }

  // MARK: Drafts in one step

  /// A draft is stored with all its attachments or not at all: one that cannot be stored
  /// leaves no draft behind.
  @Test func aDraftIsStoredWithAllItsAttachmentsOrNotAtAll() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let storage = try engine.outgoingStorage()
    let alices = try await storage.storeOutgoingFiles([.data(Data("a".utf8))], of: rig.alice.id) {
      $0[0]
    }
    let bobs = try await storage.storeOutgoingFiles([.data(Data("b".utf8))], of: rig.bob.id) {
      $0[0]
    }

    await #expect(throws: OutgoingMailError.outgoingFileOfAnotherAccount(name: bobs.name)) {
      try await engine.database.createDraft(
        DraftContent(subject: "Half"),
        attachments: [
          NewDraftAttachment(file: alices, name: "a.bin", mediaType: "application/octet-stream"),
          NewDraftAttachment(file: bobs, name: "b.bin", mediaType: "application/octet-stream"),
        ], for: rig.alice.id, at: rig.clock.now)
    }

    #expect(try await engine.drafts(of: rig.alice.id).isEmpty)
    let whole = try await engine.database.createDraft(
      DraftContent(subject: "Whole"),
      attachments: [
        NewDraftAttachment(file: alices, name: "a.bin", mediaType: "application/octet-stream")
      ], for: rig.alice.id, at: rig.clock.now)
    #expect(try await engine.draft(whole)?.attachments.map(\.name) == ["a.bin"])
  }

  // MARK: Checks before anything is stored

  /// A returned message that cannot be sent (too large now) stays as it was: not restored.
  @Test func aReturnedMessageThatCannotBeSentStaysAsItWas() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let small = OutgoingServerInfo(
      sizeLimit: 200, acceptsNonASCIIAddresses: true, accepts8BitContent: true)
    let returned = try await Self.returnedDraft(rig, engine, server: small)
    #expect(try await engine.sentSettings(of: rig.alice.id).outgoingSizeLimit == 200)
    let files = rig.outgoingFiles(of: rig.alice)

    await #expect(throws: ComposeError.self) { try await engine.sendDraft(returned.id) }

    #expect(try await engine.draft(returned.id) == returned)
    #expect(rig.outgoingFiles(of: rig.alice) == files)
    #expect(try await engine.outbox(of: rig.alice.id).isEmpty)
  }

  /// An attachment whose media type or name a message cannot carry is refused when it is
  /// added, before anything is stored.
  @Test func anAttachmentAMessageCannotCarryIsRefusedAtOnce() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let draft = try await engine.createDraft(for: rig.alice.id, subject: "Types")
    let file = try rig.file("t.bin", Self.attachment)

    for type in ["multipart/mixed", "message/partial", "not a type", "text/plain\r\nX: y"] {
      await #expect(throws: MessageWriterError.self, "\(type)") {
        try await engine.addAttachment(file, mediaType: type, to: draft.id)
      }
    }
    await #expect(throws: MessageWriterError.self) {
      try await engine.addAttachment(file, name: "a\r\nb.bin", to: draft.id)
    }
    #expect(try await engine.draft(draft.id) == draft)
    #expect(rig.outgoingFiles(of: rig.alice).isEmpty)

    let added = try await engine.addAttachment(
      file, mediaType: "text/plain; charset=utf-8", to: draft.id)
    #expect(added.mediaType == "text/plain; charset=utf-8")

    // A returned message is not restored by an attachment refused.
    let returned = try await Self.returnedDraft(rig, engine)
    await #expect(throws: MessageWriterError.self) {
      try await engine.addAttachment(file, mediaType: "multipart/mixed", to: returned.id)
    }
    #expect(try await engine.draft(returned.id) == returned)
  }

  // MARK: Calls for clients

  /// A new message's draft moves to another account with its attachments, keeping its
  /// identifier; it is then sent from that account. A returned message is restored as it moves.
  @Test func aDraftMovesToAnotherAccount() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let draft = try await engine.createDraft(
      for: rig.alice.id, to: [EmailAddress(address: "carol@example.org")], subject: "Moving",
      text: "Moving.")
    let attached = try await engine.addAttachment(
      try rig.file("m.bin", Self.attachment), to: draft.id)
    #expect(try Data(contentsOf: engine.attachmentFileURL(attached)) == Self.attachment)

    let moved = try await engine.moveDraft(draft.id, to: rig.bob.id)

    #expect(moved.id == draft.id)
    #expect(moved.accountID == rig.bob.id)
    #expect(moved.content.kind == .new)
    #expect(moved.content.text == draft.content.text)
    #expect(moved.content.to == draft.content.to)
    #expect(moved.attachments.map(\.name) == ["m.bin"])
    #expect(try Data(contentsOf: engine.attachmentFileURL(moved.attachments[0])) == Self.attachment)
    #expect(rig.outgoingFiles(of: rig.alice).isEmpty)
    #expect(rig.outgoingFiles(of: rig.bob).count == 1)
    #expect(try await engine.moveDraft(draft.id, to: rig.bob.id) == moved)

    let result = try await engine.sendDraft(draft.id)
    #expect(result.outcome == .sent)
    let submission = try #require(rig.bobServer.acceptedSubmissions.last)
    #expect(submission.envelope.sender == "bob@example.test")
    #expect(Self.messageID(of: submission) == result.messageID)
    #expect(rig.aliceServer.submissions.isEmpty)

    let returned = try await Self.returnedDraft(rig, engine)
    let back = try await engine.moveDraft(returned.id, to: rig.bob.id)
    #expect(back.accountID == rig.bob.id)
    #expect(back.returned?.file == nil)
    #expect(back.returned?.reason.reason == .recipientRefused)
    #expect(back.content.text == "Come back.\n")
    #expect(back.attachments.map(\.name) == ["r.bin"])
    #expect(rig.outgoingFiles(of: rig.alice).isEmpty)
  }

  /// A reply, a reply to all and a forward are sent from the account that holds the original
  /// (0026): moving one to another account is refused, and changes neither the draft nor its
  /// files. "Moving" one to the account it is in returns it as it is.
  @Test(arguments: [DraftKind.reply, .replyAll, .forward])
  func aReplyOrForwardDoesNotMoveToAnotherAccount(kind: DraftKind) async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let original = try await rig.message(1, of: rig.alice, in: engine)
    let response =
      kind == .forward
      ? try await engine.createForward(of: original, text: "Stay.")
      : try await engine.createReply(to: original, all: kind == .replyAll, text: "Stay.")
    #expect(response.content.kind == kind)
    _ = try await engine.addAttachment(try rig.file("s.bin", Self.attachment), to: response.id)
    let before = try #require(try await engine.draft(response.id))
    let files = rig.outgoingFiles(of: rig.alice)

    await #expect(throws: OutgoingMailError.responseCannotChangeAccount(response.id, kind: kind)) {
      try await engine.moveDraft(response.id, to: rig.bob.id)
    }

    #expect(try await engine.draft(response.id) == before)
    #expect(rig.outgoingFiles(of: rig.alice) == files)
    #expect(rig.outgoingFiles(of: rig.bob).isEmpty)
    #expect(try await engine.moveDraft(response.id, to: rig.alice.id) == before)
  }

  /// A reply an earlier build moved to another account (it lost its original) stays where it
  /// is: it opens, sends from that account and is discarded, but moves nowhere.
  @Test func aReplyMovedByAnEarlierBuildStaysUsable() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let id = try await engine.database.createDraft(
      DraftContent(
        kind: .reply, inReplyTo: "<original@example.test>",
        references: ["<original@example.test>"], to: [EmailAddress(address: "carol@example.org")],
        subject: "Re: Moved", text: "Moved before."),
      for: rig.bob.id, at: Date())
    let stored = try #require(try await engine.draft(id))
    #expect(stored.accountID == rig.bob.id)

    await #expect(throws: OutgoingMailError.responseCannotChangeAccount(id, kind: .reply)) {
      try await engine.moveDraft(id, to: rig.alice.id)
    }
    let result = try await engine.sendDraft(id)
    #expect(result.outcome == .sent)
    let submission = try #require(rig.bobServer.acceptedSubmissions.last)
    #expect(submission.envelope.sender == "bob@example.test")
    #expect(rig.aliceServer.submissions.isEmpty)

    let other = try await engine.database.createDraft(
      DraftContent(kind: .forward, subject: "Fwd: Moved", text: "Moved too."),
      for: rig.bob.id, at: Date())
    try await engine.discardDraft(other)
    #expect(try await engine.draft(other) == nil)
  }

  /// A returned message moved to another account keeps the reason it came back for when that
  /// reason is about the message (an address refused for good, too large); a refusal of the old
  /// account's server about the account (a sender refused, any other permanent refusal) no
  /// longer applies, and the draft is no longer returned.
  @Test func aMovedDraftKeepsOnlyAReturnReasonAboutTheMessage() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let cases: [(SubmissionOutcome, SendFailure.Reason?)] = [
      (Self.refusal, .recipientRefused),
      (
        .notSent(
          OutgoingFailure(
            .tooLarge(limit: nil), serverText: "552 5.3.4 Message too big",
            detail: "the server refused the message's size")),
        .tooLarge
      ),
      (
        .notSent(
          OutgoingFailure(
            .refused(temporary: false), serverText: "553 5.7.1 Sender address rejected",
            detail: "the server refused the sender")),
        nil
      ),
    ]
    for (refusal, kept) in cases {
      let returned = try await Self.returnedDraft(rig, engine, refusedWith: refusal)
      #expect(returned.returned?.reason.reason == kept ?? .permanent)

      let moved = try await engine.moveDraft(returned.id, to: rig.bob.id)

      #expect(moved.accountID == rig.bob.id)
      #expect(moved.returned?.reason.reason == kept, "\(refusal)")
      #expect(moved.returned?.file == nil)
      #expect(moved.content.text == "Come back.\n")
      #expect(moved.attachments.map(\.name) == ["r.bin"])
      #expect(try await engine.draft(returned.id) == moved)
      try await engine.discardDraft(returned.id)
    }
  }

  /// A returned message is shown as it holds it without changing the draft or storing
  /// anything; restored, it has the same attachments.
  @Test func aReturnedMessageIsShownWithoutBeingRestored() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let returned = try await Self.returnedDraft(rig, engine)
    let files = rig.outgoingFiles(of: rig.alice)

    let shown = try #require(try await engine.returnedMessageContent(of: returned.id))

    #expect(shown.content.text == "Come back.\n")
    #expect(shown.content.to == [EmailAddress(address: "nobody@example.org")])
    #expect(shown.content.subject == "Back")
    #expect(shown.attachments.map(\.name) == ["r.bin"])
    #expect(shown.attachments.map(\.size) == [Int64(Self.attachment.count)])
    #expect(try await engine.draft(returned.id) == returned)
    #expect(rig.outgoingFiles(of: rig.alice) == files)

    let restored = try await engine.restoreReturnedMessage(returned.id)
    #expect(restored.attachments.map(\.name) == shown.attachments.map(\.name))
    #expect(restored.attachments.map(\.mediaType) == shown.attachments.map(\.mediaType))
    #expect(try await engine.returnedMessageContent(of: returned.id) == nil)
  }

  /// Every result names its Message-ID; one entry is read by its identifier; an entry that
  /// another caller discarded or took back before it was sent is never reported sent.
  @Test func whatBecameOfAMessageIsToldAsItIs() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let database = engine.database
    let to = [EmailAddress(address: "x@example.org")]

    let sent = try await engine.send(from: rig.alice.id, to: to, subject: "Sent", text: "-")
    #expect(sent.outcome == .sent)
    let accepted = try #require(rig.aliceServer.acceptedSubmissions.last)
    #expect(Self.messageID(of: accepted) == sent.messageID)
    #expect(try await engine.outboxEntry(sent.entry) == nil)

    rig.aliceServer.scriptSubmissionNext(Self.waits(), server: nil)
    let waiting = try await engine.send(from: rig.alice.id, to: to, subject: "Waits", text: "-")
    let entry = try #require(try await engine.outboxEntry(waiting.entry))
    #expect(entry.state == .waiting)
    #expect(entry.message.messageIDHeader == waiting.messageID)
    try await engine.discardFromOutbox(waiting.entry)
    let submissions = rig.aliceServer.submissions.count

    // Discarded by another caller once queued, before its attempt.
    Self.once(after: .queue, in: database) {
      let queued = try #require(try await engine.outbox(of: rig.alice.id).first)
      try await engine.discardFromOutbox(queued.id)
    }
    let discarded = try await engine.send(from: rig.alice.id, to: to, subject: "Gone", text: "-")
    #expect(discarded.outcome == .noLongerInOutbox)

    // Taken back by another caller once queued.
    Self.once(after: .queue, in: database) {
      let queued = try #require(try await engine.outbox(of: rig.alice.id).first)
      _ = try await engine.returnToDrafts(queued.id)
    }
    let taken = try await engine.send(from: rig.alice.id, to: to, subject: "Taken", text: "-")
    database.outboxCommittedTestHook.withLock { $0 = nil }
    guard case .returned(let draft) = taken.outcome else {
      Issue.record("not returned: \(taken.outcome)")
      return
    }
    #expect(draft.returned?.reason.reason == .takenBack)
    #expect(draft.returned?.messageIDHeader == taken.messageID)
    #expect(rig.aliceServer.submissions.count == submissions)
  }

  // MARK: Processes and trying again

  /// While another engine syncs the directory, a message is only queued, left to it; once the
  /// lock is free, trying again sends it.
  @Test func aMessageIsLeftToTheProcessThatSyncs() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let first = try rig.engine()
    try await first.start()
    // Its sync waits for a request only: it does not look at the outbox by itself meanwhile.
    _ = await first.sync.waitsForARequestOnly(rig.alice.id)
    let second = try rig.engine()

    let result = try await second.send(
      from: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "Left",
      text: "-")

    guard case .leftForSyncingProcess(let entry) = result.outcome else {
      Issue.record("not left: \(result.outcome)")
      await first.stop()
      return
    }
    #expect(entry.state == .queued)
    #expect(entry.id == result.entry)
    #expect(rig.aliceServer.submissions.isEmpty)
    await first.stop()

    #expect(try await second.retrySending(of: rig.alice.id) == [result.entry: .sent])
    #expect(rig.aliceServer.acceptedSubmissions.count == 1)
  }

  /// A message left to a process that syncs once and ends (the command-line client's one-pass
  /// `sync`) is sent by its last look before it releases the lock: once, and it ends as sent,
  /// with its Sent copy.
  @Test func aMessageLeftToAOnePassSyncIsSentBeforeItEnds() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let first = try rig.engine()
    try await first.start()
    // Its sync waits for a request only: it does not look at the outbox by itself meanwhile.
    _ = await first.sync.waitsForARequestOnly(rig.alice.id)
    let second = try rig.engine()

    let result = try await second.send(
      from: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "Left",
      text: "-")

    guard case .leftForSyncingProcess = result.outcome else {
      Issue.record("not left: \(result.outcome)")
      await first.stop()
      return
    }
    #expect(rig.aliceServer.submissions.isEmpty)
    await first.stop(sendingLeftActions: true)

    #expect(rig.aliceServer.submissions.count == 1)
    let accepted = try #require(rig.aliceServer.acceptedSubmissions.first)
    #expect(rig.aliceServer.acceptedSubmissions.count == 1)
    #expect(Self.messageID(of: accepted) == result.messageID)
    #expect(try await second.outboxEntry(result.entry) == nil)
    #expect(try await second.outbox(of: rig.alice.id).isEmpty)
    #expect(Self.messageIDs(in: "Sent", on: rig.aliceServer) == [result.messageID])
    #expect(rig.bobServer.submissions.isEmpty)
  }

  /// In a process that syncs the account, trying again releases the hold and asks its sync
  /// to send.
  @Test func tryingAgainInASyncingProcessAsksItsSync() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    rig.aliceServer.scriptSubmissionNext(
      .notSent(OutgoingFailure(.authenticationRejected, detail: "535 bad password")),
      server: nil)
    let held = try await engine.send(
      from: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "Held",
      text: "-")
    #expect(Self.entry(held.outcome)?.accountHold != nil)
    try await engine.start()
    _ = await engine.sync.waitsForARequestOnly(rig.alice.id)
    #expect(rig.aliceServer.submissions.count == 1)

    let outcomes = try await engine.retrySending(of: rig.alice.id)

    switch outcomes[held.entry] {
    case .sent: break
    case .inOutbox(let entry): #expect(entry.accountHold == nil)
    default: Issue.record("unexpected: \(String(describing: outcomes[held.entry]))")
    }
    for try await outbox in engine.outboxUpdates(of: rig.alice.id) where outbox.isEmpty { break }
    #expect(rig.aliceServer.acceptedSubmissions.count == 1)
    #expect(try await engine.sentSettings(of: rig.alice.id).hold == nil)
    await engine.stop()
  }

  /// Trying again leaves a message that may have been sent as it is: only the user's
  /// `sendAgain` or `markAsSent` moves it.
  @Test func tryingAgainLeavesAMessageThatMayHaveBeenSent() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    rig.aliceServer.scriptSubmissionNext(Self.lostAnswer)
    let maybe = try await engine.send(
      from: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "Maybe",
      text: "-")
    #expect(Self.entry(maybe.outcome)?.state == .mayHaveBeenSent)

    let outcomes = try await engine.retrySending(of: rig.alice.id)

    guard case .inOutbox(let entry)? = outcomes[maybe.entry] else {
      Issue.record("unexpected: \(String(describing: outcomes[maybe.entry]))")
      return
    }
    #expect(entry.state == .mayHaveBeenSent)
    #expect(rig.aliceServer.submissions.count == 1)
    #expect(try await engine.outbox(of: rig.alice.id).map(\.state) == [.mayHaveBeenSent])
  }

  // MARK: Scratch files

  /// Files on their way into the store stay in the data directory; what a crash left there is
  /// removed by a later call and by `start()`, a folder still in use is not.
  @Test func scratchFilesStayInTheDataDirectory() async throws {
    let rig = Rig()
    defer { rig.remove() }
    try await rig.setUp()
    let engine = try rig.engine()
    let root = ScratchDirectory.root(of: rig.url)
    let manager = FileManager.default
    func folder(_ name: String, daysOld: Double) throws -> URL {
      let url = root.appendingPathComponent(name, isDirectory: true)
      try manager.createDirectory(at: url, withIntermediateDirectories: true)
      try Data("left".utf8).write(to: url.appendingPathComponent("message"))
      try manager.setAttributes(
        [.modificationDate: Date() - daysOld * 86_400], ofItemAtPath: url.path)
      return url
    }
    let old = try folder("left-by-a-crash", daysOld: 2)
    let recent = try folder("in-use", daysOld: 0.1)

    _ = try await engine.send(
      from: rig.alice.id, to: [EmailAddress(address: "x@example.org")], subject: "Scratch",
      text: "-", attachments: [OutgoingAttachment(file: try rig.file("s.bin", Self.attachment))])

    #expect(!manager.fileExists(atPath: old.path))
    #expect(try manager.contentsOfDirectory(atPath: root.path) == ["in-use"])
    _ = recent

    let again = try folder("left-again", daysOld: 2)
    try await engine.start()
    await engine.stop()
    #expect(!manager.fileExists(atPath: again.path))
    #expect(try manager.contentsOfDirectory(atPath: root.path) == ["in-use"])
  }
}
