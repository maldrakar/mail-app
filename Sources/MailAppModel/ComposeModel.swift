import Foundation
import MailEngine
import MailModel
import MailSync
import Observation
import Synchronization

/// One compose window: the recipients, subject, text and attachments of a message being
/// written, the account it is sent from, and Send.
///
/// ## Drafts
/// The message is a draft (0027) from its first change on: the first change saves it at once,
/// later ones ``autosaveDelay`` after the last change (on the app's clock, so tests move time
/// themselves), and closing the window or pressing Send saves at once. Nothing typed is lost
/// when the window closes: ``close()`` saves before it returns. Saves run one at a time, in
/// order. A draft holds whatever was typed, an address or not (0027); Send refuses what is not
/// an address, naming it per field (``problem(for:)``).
///
/// ## Sending
/// ``send()`` checks the addresses, saves, and hands the draft to the engine. A draft saved
/// meanwhile (in another window or process) is retried after saving again. Once the engine has
/// the message (in the outbox, or sent), ``state`` is ``State/finished`` and the window closes;
/// the draft is gone. What the engine refuses (no recipient, a message over the server's size
/// limit, an attachment that cannot be read) is shown in ``failure`` in the engine's words. A
/// message the server refused at once comes back as a draft: it is restored for editing and
/// ``returnedNotice`` says why, naming a refused address. When Send fails after the engine put
/// the message in the outbox (its draft is then gone), the window does not go back to editing a
/// draft that no longer exists: it is ``State/queued``, and ``queuedNotice`` says that the
/// message is in the outbox, why sending stopped, and what became of it since.
///
/// ## A draft gone elsewhere
/// Another window or process can send or discard the draft while the window is open (the
/// command-line client's `drafts send`, say). The window learns it when it next writes to the
/// draft: ``draftGone`` is then true, nothing more is saved, the fields stop taking changes, and
/// ``draftGoneNotice`` says so. Nothing typed is lost silently: closing the window or quitting
/// is refused until the user chooses ``keepAsNewDraft()`` or ``closeWithoutSaving()``.
@MainActor
@Observable
public final class ComposeModel: Identifiable {
  /// Where the window stands.
  public enum State: Hashable, Sendable {
    /// Being written.
    case editing
    /// Send was pressed and the engine has not answered yet.
    case sending
    /// The engine has the message (in the outbox or sent), or the window was closed or the draft
    /// discarded: the window closes.
    case finished
    /// Send put the message in the outbox, then failed before it ended (the store or the data
    /// directory's lock failed, say): its draft is gone, ``queuedNotice`` says what became of
    /// the message, and the window takes no changes and saves nothing; it closes when the user
    /// closes it (``close()``).
    case queued
  }

  /// How long after the last change a draft is saved.
  public static let autosaveDelay: TimeInterval = 3

  /// Identifies the window.
  public let id = UUID()
  /// The account the message is sent from (``changeAccount(to:)``).
  public private(set) var accountID: AccountID
  /// The To field as typed.
  public var to = "" { didSet { edited() } }
  /// The Cc field as typed.
  public var cc = "" { didSet { edited() } }
  /// The Bcc field as typed.
  public var bcc = "" { didSet { edited() } }
  /// The subject.
  public var subject = "" { didSet { edited() } }
  /// The plain text.
  public var text = "" { didSet { edited() } }
  /// The attachments, as the draft holds them.
  public private(set) var attachments: [DraftAttachment] = []
  /// What the message is: new, a reply, a forward.
  public private(set) var kind = DraftKind.new
  /// Whether the draft is linked to its original (a reply or forward whose original is stored,
  /// in the draft's account).
  private var hasOriginal = false
  /// The draft behind the window, once saved.
  public private(set) var draftID: DraftID?
  /// Why the message came back unsent, when it did.
  public private(set) var returned: ReturnedMessage?
  /// Where the window stands.
  public private(set) var state = State.editing
  /// Why the last Send, attachment or change of account failed, until the next one.
  public private(set) var failure: String?
  /// Why the last save failed, until one succeeds.
  public private(set) var saveFailure: String?
  /// How many attachments are being copied into the draft.
  public internal(set) var attachmentsBeingAdded = 0
  /// Whether the draft is being moved to another account.
  public private(set) var isChangingAccount = false
  /// What the engine said when it took the message, once it did.
  public private(set) var outcome: SendOutcome?
  /// Whether the draft was found gone (sent or discarded elsewhere) when the window wrote to
  /// it; see the type's documentation.
  public private(set) var draftGone = false
  /// In ``State/queued``: that the message was put in the outbox, why sending it stopped, and
  /// what became of it since.
  public private(set) var queuedNotice: String?

  /// Counts the changes; ``savedRevision`` is the last one saved.
  private(set) var revision = 0
  private(set) var savedRevision = 0

  @ObservationIgnored private let engine: MailEngine
  @ObservationIgnored private let clock: any SyncClock
  @ObservationIgnored private weak var owner: AppModel?
  /// While fields are set from a draft, they are not changes.
  @ObservationIgnored private var loading = false
  @ObservationIgnored private var autosave: Task<Void, Never>?
  @ObservationIgnored private var saving: Task<Void, Never>?
  /// The notice in ``failure`` that quitting found this window's save still running, and the
  /// quit it is about (each quit's save ends on its own).
  @ObservationIgnored private var stillSavingNotice: (text: String, quit: UUID)?
  /// Tests only: awaited by each save once it has read the fields, before it writes them.
  @ObservationIgnored var beforeEachSave: (@MainActor () async -> Void)?

  init(account: AccountID, engine: MailEngine, clock: any SyncClock, owner: AppModel) {
    accountID = account
    self.engine = engine
    self.clock = clock
    self.owner = owner
  }

  isolated deinit {
    autosave?.cancel()
  }

  // MARK: What the window shows

  /// Whether a change is not saved yet.
  public var hasUnsavedChanges: Bool { revision != savedRevision }

  /// The window's title: the subject, or what the message is.
  public var title: String {
    let trimmed = subject.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.isEmpty { return trimmed }
    return switch kind {
    case .new: "New Message"
    case .reply, .replyAll: "Reply"
    case .forward: "Forward"
    }
  }

  /// The accounts the message can be sent from.
  public var accounts: [Account] { owner?.accounts ?? [] }

  /// The account the message is sent from, when it is stored.
  public var account: Account? { accounts.first(where: { $0.id == accountID }) }

  /// What is wrong with an address field, or `nil`.
  public func problem(for field: AddressField) -> String? {
    AddressText(self.text(of: field)).problem
  }

  /// What a field holds as typed.
  public func text(of field: AddressField) -> String {
    switch field {
    case .to: to
    case .cc: cc
    case .bcc: bcc
    }
  }

  /// Why the message came back unsent, in sentences naming a refused address or the size
  /// limit; `nil` for a message that did not come back.
  public var returnedNotice: String? { returned.map(OutgoingText.returnedNotice) }

  /// An attachment's size as the window shows it ("1.2 MB").
  public static func size(of attachment: DraftAttachment) -> String {
    MessageReader.byteCount(attachment.file.size)
  }

  /// Whether the window takes changes and Send now.
  public var isEditable: Bool { state == .editing && !isChangingAccount && !draftGone }

  /// What the window says once its draft is gone elsewhere, or `nil`.
  public var draftGoneNotice: String? {
    guard draftGone else { return nil }
    let attached = attachments.isEmpty ? "" : " Its attachments were not kept."
    return "This message was sent or deleted elsewhere (in another window or by the "
      + "command-line client), so what is written here is no longer saved.\(attached) Keep it "
      + "as a new draft, or close it without saving."
  }

  /// Whether Send can be pressed now.
  public var canSend: Bool { isEditable && attachmentsBeingAdded == 0 }

  /// Whether the From account can change now: only for a new message (``fixedAccountReason``),
  /// and not while files are being attached (they are copied for the account the draft is in).
  public var canChangeAccount: Bool {
    fixedAccountReason == nil && isEditable && attachmentsBeingAdded == 0
  }

  /// Why the From account never changes for this message, or `nil` for a new message: a reply
  /// or forward is sent from the account that holds the original (0026). One whose original is
  /// no longer linked (deleted from the store, or the reply was moved by an earlier build, so
  /// that it may sit in another account) is said to stay in the account it is in.
  public var fixedAccountReason: String? {
    let what: String
    switch kind {
    case .new: return nil
    case .reply, .replyAll: what = "A reply"
    case .forward: what = "A forward"
    }
    return hasOriginal
      ? "\(what) is sent from the account that holds the original message."
      : "\(what) cannot change account: it is sent from the account it is in."
  }

  /// Clears ``failure``.
  public func dismissFailure() { failure = nil }

  // MARK: Saving

  /// Shows `draft` in the window: its fields, attachments and why it came back.
  func load(_ draft: Draft) {
    loading = true
    defer { loading = false }
    draftID = draft.id
    accountID = draft.accountID
    kind = draft.content.kind
    hasOriginal = draft.content.originalMessage != nil
    to = AddressText.text(draft.content.to)
    cc = AddressText.text(draft.content.cc)
    bcc = AddressText.text(draft.content.bcc)
    subject = draft.content.subject ?? ""
    text = draft.content.text
    attachments = draft.attachments
    returned = draft.returned
    savedRevision = revision
  }

  private func edited() {
    guard !loading else { return }
    revision += 1
    guard state == .editing else { return }
    if draftID == nil, saving == nil {
      // The first change makes the draft at once.
      Task { await self.save() }
    } else {
      scheduleAutosave()
    }
  }

  private func scheduleAutosave() {
    autosave?.cancel()
    let clock = clock
    let deadline = clock.now.addingTimeInterval(Self.autosaveDelay)
    autosave = Task { [weak self] in
      do {
        try await clock.sleep(until: deadline)
      } catch {
        return
      }
      await self?.save()
    }
  }

  /// Saves the changes not saved yet; with `creating`, makes the draft even when nothing was
  /// typed (an attachment needs one). Saves run one at a time, in the order they were asked
  /// for.
  func save(creating: Bool = false) async {
    let previous = saving
    let task = Task {
      await previous?.value
      await self.performSave(creating: creating)
    }
    saving = task
    await task.value
    if saving == task { saving = nil }
  }

  private func performSave(creating: Bool) async {
    guard !draftGone, state != .queued,
      revision != savedRevision || (creating && draftID == nil)
    else { return }
    let snapshot = revision
    let fields = (
      to: AddressText(to).addresses, cc: AddressText(cc).addresses,
      bcc: AddressText(bcc).addresses,
      subject: subject.isEmpty ? nil : subject, text: text
    )
    await beforeEachSave?()
    do {
      if let draftID {
        try await engine.updateDraft(
          draftID, to: fields.to, cc: fields.cc, bcc: fields.bcc, subject: fields.subject,
          text: fields.text)
      } else {
        let draft = try await engine.createDraft(
          for: accountID, to: fields.to, cc: fields.cc, bcc: fields.bcc,
          subject: fields.subject, text: fields.text)
        draftID = draft.id
      }
      savedRevision = max(savedRevision, snapshot)
      saveFailure = nil
    } catch {
      if foundGone(error) { return }
      saveFailure = "The draft could not be saved. \(OutgoingText.composeFailure(error))"
    }
  }

  /// Whether `error` says this window's draft is gone; it then sets ``draftGone``.
  private func foundGone(_ error: any Error) -> Bool {
    guard case OutgoingMailError.draftNotFound(let id) = error, id == draftID else { return false }
    autosave?.cancel()
    draftGone = true
    saveFailure = nil
    return true
  }

  /// Keeps what the window holds as a new message's draft, in the same account, in place of
  /// the draft gone elsewhere: its recipients, subject and text (a reply or forward becomes a
  /// new message; attachments, whose files went with the old draft, are not kept). Does
  /// nothing unless ``draftGone``.
  public func keepAsNewDraft() async {
    guard draftGone, state == .editing else { return }
    await saving?.value
    draftGone = false
    draftID = nil
    kind = .new
    hasOriginal = false
    attachments = []
    returned = nil
    failure = nil
    revision += 1
    await save(creating: true)
  }

  /// Closes the window, letting go of what it holds: for a draft gone elsewhere
  /// (``draftGone``), the user's choice. Does nothing otherwise.
  public func closeWithoutSaving() {
    guard draftGone, state == .editing else { return }
    autosave?.cancel()
    state = .finished
    owner?.composerFinished(self)
  }

  /// Whether the window holds nothing the user wrote or attached.
  private var isEmpty: Bool {
    kind == .new && attachments.isEmpty
      && [to, cc, bcc, subject, text].allSatisfy {
        $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      }
  }

  // MARK: Changing the message

  /// Sends the message from another account: the draft is saved and moved there (0011), its
  /// attachments copied. A message that came back keeps ``returnedNotice`` only when the reason
  /// is about the message itself (a refused address, its size), not about the first account's
  /// server. Refused while ``canChangeAccount`` is false, and so always for a reply or forward.
  public func changeAccount(to account: AccountID) async {
    guard account != accountID, canChangeAccount else { return }
    isChangingAccount = true
    defer { isChangingAccount = false }
    autosave?.cancel()
    await save()
    guard let draftID else {
      // Nothing stored yet: the draft is made in the new account.
      accountID = account
      return
    }
    do {
      let moved = try await engine.moveDraft(draftID, to: account)
      accountID = moved.accountID
      attachments = moved.attachments
      // A reason about the first account's server is forgotten with the move.
      returned = moved.returned
    } catch {
      if foundGone(error) { return }
      failure =
        "The message could not be moved to that account. \(OutgoingText.composeFailure(error))"
    }
    if hasUnsavedChanges { scheduleAutosave() }
  }

  /// Attaches copies of the files at `urls`, one by one; a file that cannot be attached is
  /// named in ``failure`` and the others are still attached.
  public func addAttachments(_ urls: [URL]) async {
    guard isEditable, !urls.isEmpty else { return }
    attachmentsBeingAdded += 1
    defer { attachmentsBeingAdded -= 1 }
    await save(creating: true)
    guard !draftGone else { return }
    guard let draftID else {
      failure = saveFailure
      return
    }
    var failed: [String] = []
    for url in urls {
      do {
        let attachment = try await engine.addAttachment(url, to: draftID)
        attachments.append(attachment)
      } catch {
        if foundGone(error) { return }
        failed.append("“\(url.lastPathComponent)”: \(OutgoingText.composeFailure(error))")
      }
    }
    if !failed.isEmpty {
      failure = "Not attached: " + failed.joined(separator: " ")
    }
  }

  /// Removes an attachment from the draft.
  public func removeAttachment(_ id: DraftAttachmentID) async {
    guard isEditable, let draftID else { return }
    do {
      try await engine.removeAttachment(id, from: draftID)
      attachments.removeAll { $0.id == id }
    } catch OutgoingMailError.draftAttachmentNotFound {
      attachments.removeAll { $0.id == id }
    } catch {
      if foundGone(error) { return }
      failure = "The attachment could not be removed. \(OutgoingText.composeFailure(error))"
    }
  }

  // MARK: Sending and closing

  /// Sends the message: see the type's documentation.
  public func send() async {
    guard canSend else { return }
    failure = nil
    let problems = AddressField.allCases.compactMap { field in
      problem(for: field).map { "\(field.title): \($0)" }
    }
    guard problems.isEmpty else {
      failure = problems.joined(separator: " ")
      return
    }
    state = .sending
    autosave?.cancel()
    await save(creating: true)
    guard !draftGone, saveFailure == nil, let draftID else {
      failure = saveFailure
      state = .editing
      return
    }
    var retries = 0
    let queued = QueuedEntry()
    while true {
      do {
        let result = try await engine.sendDraft(draftID, onQueued: { queued.set($0.entry) })
        if case .returned(let draft) = result.outcome {
          await reopen(draft)
          return
        }
        outcome = result.outcome
        state = .finished
        owner?.composerFinished(self)
        return
      } catch OutgoingMailError.draftChanged where retries < 3 {
        // Saved meanwhile: send it as saved now.
        retries += 1
        await save()
      } catch {
        if let entry = queued.entry {
          // The draft is gone: the outbox holds the message.
          await queuedThenFailed(entry, error)
          return
        }
        state = .editing
        if foundGone(error) { return }
        failure = OutgoingText.composeFailure(error)
        if hasUnsavedChanges { scheduleAutosave() }
        return
      }
    }
  }

  /// Send put the message in the outbox as `entry` (its draft is gone), then failed with
  /// `error` before it ended: the window says so and what became of the message since, as the
  /// store has it (``queuedNotice``), and takes nothing more (``State/queued``). A message the
  /// server returned meanwhile is shown for editing, as after any Send.
  private func queuedThenFailed(_ entry: OutboxEntryID, _ error: any Error) async {
    let failed = OutgoingText.composeFailure(error)
    autosave?.cancel()
    let since: String
    do {
      let found = try await engine.sendOutcome(of: entry)
      switch found {
      case .returned(let draft):
        await reopen(draft)
        return
      case .sent:
        since = "It was sent."
      case .inOutbox, .leftForSyncingProcess:
        since = "It is in the Outbox, which sends it or says why it waits."
      case .noLongerInOutbox:
        since =
          "It is no longer in the Outbox: it was sent, discarded or taken back to the drafts "
          + "elsewhere."
      }
      outcome = found
    } catch {
      since =
        "What became of it since could not be read (\(OutgoingText.composeFailure(error))): "
        + "look for it in the Outbox before writing it again."
    }
    queuedNotice =
      "This message was put in the Outbox, then sending it stopped: \(failed) \(since)"
    state = .queued
  }

  /// Shows a message that came back unsent, restored for editing.
  private func reopen(_ draft: Draft) async {
    do {
      load(try await engine.restoreReturnedMessage(draft.id))
    } catch {
      load(draft)
      failure = OutgoingText.composeFailure(error)
    }
    state = .editing
  }

  /// Saves at once and closes the window; a new message with nothing written is not kept.
  /// When the save fails, nothing closes: the message stays open (and among the app model's
  /// compose windows) with ``failure`` saying why, so that what was typed is not lost; nor
  /// when the draft is gone elsewhere (``draftGoneNotice``). A window whose message is in the
  /// outbox (``State/queued``) closes without saving. Returns whether it closed.
  @discardableResult
  public func close() async -> Bool {
    guard state != .finished else { return true }
    autosave?.cancel()
    if state == .queued {
      state = .finished
      owner?.composerFinished(self)
      return true
    }
    await save()
    if draftGone { return false }
    if let saveFailure {
      failure = "\(saveFailure) The message stays open so that nothing you wrote is lost."
      return false
    }
    if let draftID, isEmpty {
      try? await engine.discardDraft(draftID)
    }
    state = .finished
    owner?.composerFinished(self)
    return true
  }

  /// Saves what was typed at once, the window staying open (the app quits); returns whether
  /// the save succeeded (a failure is in ``saveFailure``; a draft gone elsewhere is
  /// ``draftGone``).
  @discardableResult
  public func saveNow() async -> Bool {
    // A message in the outbox has nothing to save.
    guard state != .finished, state != .queued else { return true }
    autosave?.cancel()
    await save()
    return saveFailure == nil && !draftGone
  }

  /// The app did not quit because of this window's draft: ``failure`` says why.
  func quitRefused(_ reason: String) {
    failure = reason
  }

  /// The app did not quit (`quit`) because this window's save had not ended in time:
  /// ``failure`` says so until that quit's save ends (``quitSaveEnded(quit:)``).
  func quitRefusedWhileSaving(_ reason: String, quit: UUID) {
    failure = reason
    stillSavingNotice = (reason, quit)
  }

  /// The save that `quit` started for this window ended: the notice that it was still running
  /// goes, unless something else was said since, or a later quit's save, still running, said
  /// it again. When the save failed, the window then shows ``saveFailure``.
  func quitSaveEnded(quit: UUID) {
    guard let notice = stillSavingNotice, notice.quit == quit else { return }
    stillSavingNotice = nil
    if failure == notice.text { failure = nil }
  }

  /// Discards the draft with its attachments and closes the window.
  public func discard() async {
    guard state == .editing else { return }
    autosave?.cancel()
    await saving?.value
    if let draftID {
      do {
        try await engine.discardDraft(draftID)
      } catch {
        failure = "The draft could not be deleted. \(OutgoingText.composeFailure(error))"
        return
      }
    }
    state = .finished
    owner?.composerFinished(self)
  }

  /// Closes the window without saving: its account was removed with its drafts.
  func accountRemoved() {
    autosave?.cancel()
    state = .finished
  }

  /// Cancels a pending autosave (the app model goes away).
  func stopAutosave() {
    autosave?.cancel()
  }
}

/// The outbox entry a send put its message in, as the engine names it once it is queued.
private final class QueuedEntry: Sendable {
  private let value = Mutex<OutboxEntryID?>(nil)

  var entry: OutboxEntryID? { value.withLock { $0 } }

  func set(_ entry: OutboxEntryID) { value.withLock { $0 = entry } }
}
