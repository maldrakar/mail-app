import Foundation
import MailCredentials
import MailEngine
import MailModel
import MailProvider
import MailSync

/// Composing and sending: the compose windows (``ComposeModel``), every account's drafts and
/// outbox (``OutboxModel``), the outgoing server's settings, and removing an account.
extension AppModel {
  // MARK: Following drafts and outboxes

  /// Follows the drafts and the outbox of each of `accounts` not followed yet.
  func observeOutgoingMail(of accounts: [Account], in engine: MailEngine) {
    for account in accounts {
      let id = account.id
      if outboxes[id] == nil {
        outboxes[id] = OutboxModel(account: id, engine: engine, owner: self)
      }
      guard draftTasks[id] == nil else { continue }
      let values = engine.draftUpdates(of: id)
      draftTasks[id] = Task { [weak self] in
        do {
          for try await list in values {
            self?.received(list, of: id)
          }
        } catch is CancellationError {
        } catch {
          // Followed again by the next read of the accounts.
          self?.draftTasks[id] = nil
        }
      }
    }
  }

  private func received(_ list: [Draft], of account: AccountID) {
    if drafts[account] != list { drafts[account] = list }
  }

  // MARK: Compose windows

  /// The account a new message is sent from by default: the selected mailbox's, else the
  /// first.
  public var defaultSendingAccount: AccountID? {
    if let selected = selectedMailboxID,
      let account = mailboxes.first(where: { $0.value.contains { $0.id == selected } })?.key
    {
      return account
    }
    return accounts.first?.id
  }

  /// The compose window with this identifier, while it is open.
  public func composer(_ id: UUID) -> ComposeModel? { composers[id] }

  /// Why File > New Message cannot open a compose window now, or `nil` when it can: the store
  /// is not open (yet, or it failed to open: a draft is saved from the first change, so nothing
  /// could be kept), or there is no account to send from.
  public var newMessageUnavailableReason: String? {
    switch storeState {
    case .closed, .opening:
      "The mail store is not open yet, so no message can be written."
    case .failed:
      "The mail store could not be opened, so no message can be written until it opens."
    case .open:
      accounts.isEmpty ? "Add an account before writing a message." : nil
    }
  }

  /// Opens a compose window for a new message from `account` (by default
  /// ``defaultSendingAccount``); `nil` without an account, or while the store is not open
  /// (``composeFailure`` then says why, as ``newMessageUnavailableReason`` does).
  @discardableResult
  public func composeNewMessage(from account: AccountID? = nil) -> ComposeModel? {
    guard let engine, storeState == .open else {
      composeFailure =
        newMessageUnavailableReason
        ?? "The mail store is not open yet, so no message can be written."
      return nil
    }
    guard let account = account ?? defaultSendingAccount else {
      composeFailure = "Add an account before writing a message."
      return nil
    }
    return register(
      ComposeModel(account: account, engine: engine, clock: environment.clock, owner: self))
  }

  /// Opens a compose window replying to a stored message (with `all`, to everyone it was sent
  /// to), from the message's account. When the original's body cannot be had, nothing opens
  /// and ``composeFailure`` says why.
  @discardableResult
  public func composeReply(to message: MessageID, all: Bool) async -> ComposeModel? {
    await compose { engine, style in
      try await engine.createReply(to: message, all: all, style: style)
    }
  }

  /// Opens a compose window forwarding a stored message with its attachments, from the
  /// message's account. When the original's body cannot be had, nothing opens and
  /// ``composeFailure`` says why.
  @discardableResult
  public func composeForward(of message: MessageID) async -> ComposeModel? {
    await compose { engine, style in try await engine.createForward(of: message, style: style) }
  }

  /// Opens a stored draft in a compose window, or brings forward the window that shows it. A
  /// message that came back unsent is restored for editing first, and its window says why it
  /// came back.
  @discardableResult
  public func openDraft(_ id: DraftID) async -> ComposeModel? {
    if let open = composers.values.first(where: { $0.draftID == id }) { return open }
    return await compose { engine, _ in try await engine.restoreReturnedMessage(id) }
  }

  /// Clears ``composeFailure``.
  public func dismissComposeFailure() { composeFailure = nil }

  private func compose(
    _ make: @escaping @Sendable (MailEngine, ResponseStyle) async throws -> Draft
  ) async -> ComposeModel? {
    let style = ResponseStyle(
      reading: MessageReadingOptions(additionalCharsets: environment.additionalCharsets))
    do {
      let engine = try await openedEngine()
      // In a task of its own: a cancel of the caller does not leave a draft without a window.
      let draft = try await Task { try await make(engine, style) }.value
      if let open = composers.values.first(where: { $0.draftID == draft.id }) { return open }
      let composer = ComposeModel(
        account: draft.accountID, engine: engine, clock: environment.clock, owner: self)
      composer.load(draft)
      return register(composer)
    } catch {
      composeFailure = Self.composeOpenFailure(error)
      return nil
    }
  }

  private func register(_ composer: ComposeModel) -> ComposeModel {
    composeFailure = nil
    composers[composer.id] = composer
    return composer
  }

  /// How long quitting waits, on the app's clock, for the open compose windows' saves.
  public static let quitSaveLimit: TimeInterval = 10

  /// Saves what was typed in every open compose window at once, without waiting for the
  /// autosave delay, and tells whether the app may quit; for the app's termination, which
  /// waits for it.
  ///
  /// The app may not quit when a save failed, or when a window's save had not ended within
  /// ``quitSaveLimit`` on the app's clock (a save that never returns would otherwise keep the
  /// app from quitting at all): what was typed since the last save would be lost, or a draft
  /// being made (for a file being attached, say) would be left half done. Each window
  /// concerned stays open and says why in ``ComposeModel/failure``: every window whose save had
  /// not ended when the time was up, whatever it holds, every window whose save failed, and
  /// every window whose draft is gone elsewhere until the user chose what to do with it. A
  /// save still running goes on, and quitting again tries again; once it ends, the window's
  /// notice that it was still running goes (when it failed, the window shows the save's
  /// failure, ``ComposeModel/saveFailure``).
  public func saveComposersBeforeQuitting() async -> Bool {
    let open = Array(composers.values)
    guard !open.isEmpty else { return true }
    let clock = environment.clock
    let deadline = clock.now.addingTimeInterval(Self.quitSaveLimit)
    // A window's notice that its save is still running is about this quit's save only.
    let quit = UUID()
    // Every save ended (`true`) or the time is up (`false`): whichever comes first.
    let (outcomes, outcome) = AsyncStream<Bool>.makeStream()
    // The windows whose save has not ended yet. On the main actor, as the saves' tasks are:
    // read below with no suspension between the read and the notice it decides.
    let unfinished = QuitSaves(open.map(\.id))
    // All at once, and not cancelled when time is up: a save still running goes on.
    let saves = open.map { composer in
      Task {
        await composer.saveNow()
        unfinished.ids.remove(composer.id)
        // A notice that it was still running goes now (when the save failed, the window shows
        // why).
        composer.quitSaveEnded(quit: quit)
      }
    }
    Task {
      for save in saves { await save.value }
      outcome.yield(true)
    }
    let timer = Task {
      do {
        try await clock.sleep(until: deadline)
      } catch {
        return
      }
      outcome.yield(false)
    }
    for await _ in outcomes { break }
    timer.cancel()

    // Refused only with a window that says why: a save that ended just after the time was up
    // (before this line) is judged as if it had ended in time.
    var mayQuit = true
    for composer in open where composer.state != .finished {
      if unfinished.ids.contains(composer.id) {
        composer.quitRefusedWhileSaving(
          "The draft was still being saved after \(Int(Self.quitSaveLimit)) seconds, so the "
            + "app did not quit. Quit again once it is saved, or copy what you wrote.",
          quit: quit)
        mayQuit = false
      } else if let saveFailure = composer.saveFailure {
        composer.quitRefused(
          "\(saveFailure) The app did not quit, so that nothing you wrote is lost.")
        mayQuit = false
      } else if composer.draftGone {
        // The window's notice asks what to do with it (ComposeModel.draftGoneNotice).
        composer.quitRefused(
          "The app did not quit: keep this message as a new draft or close it without saving "
            + "first.")
        mayQuit = false
      }
    }
    return mayQuit
  }

  /// The compose windows whose save, started by quitting, has not ended yet.
  @MainActor private final class QuitSaves {
    var ids: Set<UUID>

    init(_ ids: [UUID]) {
      self.ids = Set(ids)
    }
  }

  /// Whether a compose window is open.
  public var hasOpenComposers: Bool { !composers.isEmpty }

  /// A compose window is done: sent, closed or discarded.
  func composerFinished(_ composer: ComposeModel) {
    composers[composer.id] = nil
  }

  static func composeOpenFailure(_ error: any Error) -> String {
    switch error {
    case is BodyFetchError:
      "The message could not be opened for a reply or forward. \(ReadingFailure(error).message)"
    default:
      "The message could not be opened. \(OutgoingText.composeFailure(error))"
    }
  }

  // MARK: The outgoing server

  /// A form to set `account`'s outgoing server from its settings.
  public func makeOutgoingServerForm(for account: Account) -> OutgoingServerForm {
    OutgoingServerForm(account: account, model: self)
  }

  /// Checks `server` by signing in to it with the password the account would send with, and
  /// stores it only when the server accepts it (0005); the account's list is read again.
  func setOutgoingServer(
    _ server: ServerSettings, password: OutgoingPassword, for account: Account
  ) async throws(AddAccountFailure) {
    let engine: MailEngine
    do {
      engine = try await openedEngine()
    } catch {
      throw AddAccountFailure(storing: error)
    }
    let environment = environment
    let name = Self.serverName(server)
    let hint = ProviderPreset.of(account.providerKind)?.signInHint
    do {
      try await Task {
        _ = try await engine.setOutgoingServer(
          server, password: password, for: account.id,
          checkingWith: { account, credentials in environment.makeProvider(account, credentials) }
        )
      }.value
    } catch let failure as OutgoingFailure {
      throw AddAccountFailure(failure, server: name, hint: hint)
    } catch is CancellationError {
      throw .cancelled
    } catch {
      throw AddAccountFailure(storing: error)
    }
    do {
      accounts = try await engine.accounts()
    } catch {
      storeState = .failed(AddAccountFailure(storing: error).message)
    }
    // The size limit and the hold changed.
    await outboxes[account.id]?.refreshSettings()
  }

  /// How an account's outgoing server is shown: "smtp.example.com:465, TLS", or "Not set".
  public static func outgoingServerLabel(_ account: Account) -> String {
    guard !account.outgoing.host.isEmpty else { return "Not set" }
    let security =
      switch account.outgoing.security {
      case .tls: "TLS"
      case .startTLS: "STARTTLS"
      case .none: "no encryption"
      }
    return "\(serverName(account.outgoing)), \(security)"
  }

  // MARK: Removing an account

  /// Asks whether to remove an account; with unsent mail in its outbox, the question names how
  /// many messages would be discarded. Nothing is removed until ``confirmAccountRemoval()``.
  public func requestRemoval(of id: AccountID) async {
    guard let account = accounts.first(where: { $0.id == id }) else { return }
    do {
      let engine = try await openedEngine()
      let unsent = try await engine.database.unsentMailCount(of: id)
      accountPrompt = AccountPrompt(
        account: account, unsentCount: unsent, draftCount: drafts[id]?.count ?? 0)
    } catch {
      accountFailure = "The account could not be removed. \(OutgoingText.composeFailure(error))"
    }
  }

  /// Removes the account the prompt asks about, with its mail on this Mac and the unsent mail
  /// the prompt named. Just before removing, the outbox is counted again: when the count
  /// differs from the prompt's (a message was sent from a compose window meanwhile, or one left
  /// the outbox), nothing is removed and the question is asked again with the new count. A
  /// message queued in the moment between that count and the removal (a Send pressed then, or
  /// another process)
  /// is discarded with the others when the prompt named unsent mail; when it named none, the
  /// removal is refused and the question asked again.
  public func confirmAccountRemoval() async {
    guard let prompt = accountPrompt else { return }
    await confirmAccountRemoval(prompt)
  }

  /// Removes the account `prompt` asked about, as ``confirmAccountRemoval()`` does; for a view
  /// whose dialog may clear ``accountPrompt`` before the answer is acted on.
  public func confirmAccountRemoval(_ prompt: AccountPrompt) async {
    if accountPrompt == prompt { accountPrompt = nil }
    let id = prompt.account.id
    do {
      let engine = try await openedEngine()
      let unsent = try await engine.database.unsentMailCount(of: id)
      guard unsent == prompt.unsentCount else {
        accountPrompt = AccountPrompt(
          account: prompt.account, unsentCount: unsent, draftCount: drafts[id]?.count ?? 0)
        return
      }
      try await Task {
        try await engine.removeAccount(id, discardingUnsentMail: prompt.unsentCount > 0)
      }.value
    } catch OutgoingMailError.unsentMail(_, let count) {
      accountPrompt = AccountPrompt(
        account: prompt.account, unsentCount: count, draftCount: drafts[id]?.count ?? 0)
      return
    } catch {
      accountFailure = "The account could not be removed. \(OutgoingText.composeFailure(error))"
      return
    }
    await forgetAccount(id)
  }

  /// Dismisses the removal question; nothing is removed.
  public func cancelAccountPrompt() { accountPrompt = nil }

  /// Clears ``accountFailure``.
  public func dismissAccountFailure() { accountFailure = nil }
}

/// The question the removal of an account asks first.
public struct AccountPrompt: Hashable, Sendable, Identifiable {
  /// The account to remove.
  public let account: Account
  /// How many unsent messages its outbox holds, discarded with it.
  public let unsentCount: Int
  /// How many drafts it holds, deleted with it.
  public let draftCount: Int

  public var id: AccountID { account.id }

  /// The question.
  public var title: String { "Remove “\(account.displayName)”?" }

  /// What removing it does.
  public var message: String {
    var parts = [
      "Its mail is deleted from this Mac; the mail on the server stays as it is."
    ]
    if unsentCount > 0 {
      parts.append(
        "\(Self.count(unsentCount, "unsent message")) in its Outbox will be discarded and "
          + "never sent.")
    }
    if draftCount > 0 {
      parts.append("\(Self.count(draftCount, "draft")) will be deleted.")
    }
    return parts.joined(separator: " ")
  }

  /// The confirming button's title.
  public var confirmTitle: String {
    unsentCount > 0 ? "Discard Unsent Mail and Remove" : "Remove Account"
  }

  static func count(_ count: Int, _ noun: String) -> String {
    count == 1 ? "1 \(noun)" : "\(count) \(noun)s"
  }
}
