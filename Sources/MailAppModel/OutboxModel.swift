import Foundation
import MailEngine
import MailModel
import Observation

/// One account's outgoing mail (0026): its outbox, the messages that came back unsent, the
/// Sent copies kept on this Mac only, and its Sent settings.
///
/// Each message of the outbox shows where it stands and its last error, with what can be done
/// from there (``OutboxItem/actions``). A message that may have been sent asks the user
/// (``prompt``): send it again, accepting that it may arrive twice, mark it as sent, or discard
/// it. A failure that needs the user holds the account's sending (``hold``): what to do is
/// said, and ``retrySending()`` tries again. The accounts send independently (0011): one
/// account's failure shows only in its own outbox.
@MainActor
@Observable
public final class OutboxModel {
  /// The account.
  public let accountID: AccountID
  /// The outbox, oldest first, sent messages waiting for a Sent mailbox among them.
  public private(set) var entries: [OutboxEntry] = []
  /// The Sent copies kept on this Mac only.
  public private(set) var keptCopies: [KeptSentCopy] = []
  /// The account's Sent settings, once read.
  public private(set) var settings: SentSettings?
  /// How the account's Sent copies are made: the choice in ``settings``, else the provider's
  /// default.
  public private(set) var effectiveCopyMode: SentCopyMode?
  /// Why the last action here failed, until ``dismissFailure()``.
  public private(set) var failure: String?
  /// The messages that may have been sent whose question the user put off (``postpone(_:)``).
  public private(set) var postponed: Set<OutboxEntryID> = []
  /// How many actions have not ended yet.
  public private(set) var actionsUnderWay = 0

  @ObservationIgnored private let engine: MailEngine
  @ObservationIgnored private weak var owner: AppModel?
  @ObservationIgnored private var tasks: [Task<Void, Never>] = []

  init(account: AccountID, engine: MailEngine, owner: AppModel) {
    accountID = account
    self.engine = engine
    self.owner = owner
    follow()
  }

  isolated deinit {
    for task in tasks { task.cancel() }
  }

  /// Stops following the account (it was removed, or the app model goes away).
  func stop() {
    for task in tasks { task.cancel() }
    tasks = []
  }

  private func follow() {
    let outbox = engine.outboxUpdates(of: accountID)
    let kept = engine.keptSentCopyUpdates(of: accountID)
    let settings = engine.sentSettingsUpdates(of: accountID)
    tasks = [
      Task { [weak self] in
        do {
          for try await list in outbox {
            self?.received(list)
            // A hold comes and goes with the outbox's changes.
            await self?.refreshSettings()
          }
        } catch {}
      },
      Task { [weak self] in
        do {
          for try await list in kept { self?.received(list) }
        } catch {}
      },
      Task { [weak self] in
        do {
          for try await value in settings { await self?.received(value) }
        } catch {}
      },
    ]
  }

  private func received(_ list: [OutboxEntry]) {
    if entries != list { entries = list }
    postponed.formIntersection(list.filter { $0.state == .mayHaveBeenSent }.map(\.id))
  }

  private func received(_ list: [KeptSentCopy]) {
    if keptCopies != list { keptCopies = list }
  }

  private func received(_ value: SentSettings) async {
    if settings != value { settings = value }
    let mode = try? await engine.sentCopyMode(of: accountID)
    if effectiveCopyMode != mode { effectiveCopyMode = mode }
  }

  /// Reads the Sent settings again. The store's observation of them does not report every
  /// change (a changed copy mode, a size limit), so they are read again after each change made
  /// here and each change of the outbox.
  func refreshSettings() async {
    guard let value = try? await engine.sentSettings(of: accountID) else { return }
    await received(value)
  }

  // MARK: What the outbox shows

  /// The outbox's messages as the list shows them.
  public var items: [OutboxItem] { entries.map { OutboxItem($0, hold: hold) } }

  /// How many messages are unsent, for the sidebar.
  public var unsentCount: Int { entries.filter { $0.state.isUnsent }.count }

  /// The messages that came back unsent, now drafts: opening one restores it for editing.
  public var returnedDrafts: [Draft] {
    (owner?.drafts[accountID] ?? []).filter { $0.returned != nil }
  }

  /// The hold a failure that needs the user put on the account's sending, if any.
  public var hold: SendingHold? {
    Self.hold(settings: settings, entryHolds: entries.map(\.accountHold))
  }

  /// The hold on an account's sending: the Sent settings' once they are known (a released hold
  /// is gone there first), else the first one an entry of the outbox carries.
  static func hold(settings: SentSettings?, entryHolds: [SendingHold?]) -> SendingHold? {
    if let settings { return settings.hold }
    return entryHolds.lazy.compactMap { $0 }.first
  }

  /// What the hold says: why nothing is sent, and what the user must do before
  /// ``retrySending()``.
  public var holdNotice: String? {
    guard let hold else { return nil }
    let todo =
      switch hold.failure.reason {
      case .authenticationRejected:
        "Check the outgoing server's user name and password in the account's settings "
          + "(saving them tries again), or choose Try Again."
      case .tooLarge:
        "Take back the message that is too large, then choose Try Again."
      default:
        "Fix what the server said, then choose Try Again."
      }
    return
      "Nothing is sent from this account until you act. \(OutgoingText.describe(hold.failure)) "
      + todo
  }

  /// The question for the first message that may have been sent and was not put off: Send
  /// Again, Mark as Sent, or Discard.
  public var prompt: OutboxPrompt? {
    entries.first { $0.state == .mayHaveBeenSent && !postponed.contains($0.id) }
      .map(OutboxPrompt.init)
  }

  /// Puts off the question about a message; its row keeps the choices.
  public func postpone(_ id: OutboxEntryID) { postponed.insert(id) }

  /// Asks about a message again.
  public func ask(about id: OutboxEntryID) { postponed.remove(id) }

  /// Clears ``failure``.
  public func dismissFailure() { failure = nil }

  // MARK: Actions

  /// Does `action` on a message of the outbox.
  public func perform(_ action: OutboxAction, on id: OutboxEntryID) async {
    await run {
      switch action {
      case .sendAgain: _ = try await $0.sendAgain(id)
      case .markAsSent: try await $0.markAsSent(id)
      case .discard: try await $0.discardFromOutbox(id)
      case .returnToDrafts:
        let draft = try await $0.returnToDrafts(id)
        _ = await self.owner?.openDraft(draft.id)
      }
    }
  }

  /// Releases the hold on the account's sending and tries every waiting message now.
  public func retrySending() async {
    await run { [accountID] engine in _ = try await engine.retrySending(of: accountID) }
  }

  /// Tries to append a kept Sent copy to the Sent mailbox again.
  public func retry(_ copy: SentCopyID) async {
    await run { _ = try await $0.retrySentCopy(copy) }
  }

  /// Discards a kept Sent copy; the message stays sent.
  public func discard(_ copy: SentCopyID) async {
    await run { try await $0.discardKeptSentCopy(copy) }
  }

  // MARK: Sent settings

  /// The mailboxes the Sent mailbox can be chosen among.
  public var mailboxes: [MailboxItem] { owner?.mailboxes[accountID] ?? [] }

  /// Whether the server marks a Sent mailbox, which then wins over a choice.
  public var serverMarksSentMailbox: Bool { settings?.markedMailbox != nil }

  /// Chooses the Sent mailbox (for a server that marks none), or clears the choice.
  public func setSentMailbox(_ mailbox: MailboxID?) async {
    await run { [accountID] engine in try await engine.setSentMailbox(mailbox, for: accountID) }
  }

  /// Chooses how Sent copies are made, or the provider's default (`nil`).
  public func setCopyMode(_ mode: SentCopyMode?) async {
    await run { [accountID] engine in try await engine.setSentCopyMode(mode, for: accountID) }
  }

  /// What a copy mode is called.
  public static func title(of mode: SentCopyMode?) -> String {
    switch mode {
    case nil: "Provider’s default"
    case .some(.append): "Save a copy in the Sent mailbox"
    case .some(.providerFiles): "The provider files sent mail itself"
    case .some(.none): "Don’t keep a copy"
    }
  }

  private func run(_ body: @escaping @Sendable (MailEngine) async throws -> Void) async {
    actionsUnderWay += 1
    defer { actionsUnderWay -= 1 }
    failure = nil
    let engine = engine
    do {
      // In a task of its own: a cancel of the caller does not stop it half done.
      try await Task { try await body(engine) }.value
    } catch {
      failure = OutgoingText.composeFailure(error)
    }
    await refreshSettings()
  }
}

/// What can be done with a message of the outbox.
public enum OutboxAction: Hashable, Sendable {
  /// Send it now (a waiting one), or again (one that may have been sent).
  case sendAgain
  /// It arrived: mark it as sent.
  case markAsSent
  /// Discard it unsent (or, sent, without its Sent copy).
  case discard
  /// Take it back into the drafts, unsent, to change it.
  case returnToDrafts

  /// The action's title.
  public var title: String {
    switch self {
    case .sendAgain: "Send Again"
    case .markAsSent: "Mark as Sent"
    case .discard: "Discard"
    case .returnToDrafts: "Back to Drafts"
    }
  }
}

/// A message of the outbox as the list shows it.
public struct OutboxItem: Identifiable, Hashable, Sendable {
  public let id: OutboxEntryID
  /// The subject, or "(No Subject)".
  public let subject: String
  /// Who it goes to.
  public let recipients: String
  /// Where it stands, in words.
  public let status: String
  /// Its last error, in a sentence.
  public let lastError: String?
  /// Whether it may have been sent and waits for the user's answer.
  public let needsAnswer: Bool
  /// When it may have been sent: what the last look in the account's Sent mailbox found, in a
  /// sentence; `nil` while none was made (and for every other message).
  public let sentCopy: String?
  /// What can be done with it now.
  public let actions: [OutboxAction]

  init(_ entry: OutboxEntry, hold: SendingHold?) {
    id = entry.id
    let subject = entry.message.subject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    self.subject = subject.isEmpty ? "(No Subject)" : subject
    recipients = (entry.message.to + entry.message.cc + entry.message.bcc)
      .map { $0.name ?? $0.address }.joined(separator: ", ")
    lastError = entry.lastError.map(OutgoingText.describe)
    needsAnswer = entry.state == .mayHaveBeenSent
    sentCopy = needsAnswer ? OutgoingText.sentCopy(entry.sentCopyEvidence) : nil
    switch entry.state {
    case .queued:
      status = hold == nil ? "Waiting to be sent" : "Held: the account needs you"
      actions = [.returnToDrafts, .discard]
    case .waiting:
      if hold != nil {
        status = "Held: the account needs you"
      } else if let retry = entry.retryAfter {
        status = "Will be tried again at \(retry.formatted(date: .omitted, time: .shortened))"
      } else {
        status = "Waiting to be tried again"
      }
      actions = [.sendAgain, .returnToDrafts, .discard]
    case .sending:
      status = "Sending…"
      actions = [.returnToDrafts]
    case .awaitingAnswer:
      status = "Sending…"
      actions = []
    case .mayHaveBeenSent:
      status = "May have been sent"
      actions = OutboxPrompt.choices
    case .sentCopyWaiting:
      status = "Sent; its copy waits for a Sent mailbox"
      actions = [.discard]
    }
  }
}

/// The question a message that may have been sent asks: the server's answer was lost after
/// the whole message went out, so it may have arrived.
public struct OutboxPrompt: Hashable, Sendable, Identifiable {
  /// The answers, in order: send it again (it may arrive twice), mark it as sent, discard it.
  public static let choices: [OutboxAction] = [.sendAgain, .markAsSent, .discard]

  public let id: OutboxEntryID
  /// The question.
  public let title: String
  /// Why it is asked.
  public let message: String
  /// The answers.
  public var choices: [OutboxAction] { Self.choices }

  init(_ entry: OutboxEntry) {
    id = entry.id
    let subject = entry.message.subject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    title = "“\(subject.isEmpty ? "(No Subject)" : subject)” may have been sent"
    message =
      "The connection ended after the whole message went out, before the server confirmed it. "
      + "It may have arrived. Send it again (it may then arrive twice), mark it as sent if you "
      + "know it arrived, or discard it."
      + (entry.lastError.map { " \(OutgoingText.describe($0))" } ?? "")
      + (OutgoingText.sentCopy(entry.sentCopyEvidence).map { " \($0)" } ?? "")
  }
}
