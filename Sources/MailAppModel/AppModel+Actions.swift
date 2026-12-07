import Foundation
import MailEngine
import MailModel
import MailStore
import MailSync

/// The user's actions on messages (0020): mark read or unread, flag or unflag, move, delete.
///
/// Each action changes the store at once, in the engine, and queues it; the message list, a
/// live query of the store, shows the change a moment later, once the store's observation has
/// read it and handed it over. The app's sync sends it (another process's sync, while another
/// one holds the data directory). What the server refuses, or what cannot be
/// sent because its message or mailbox is gone, is undone in the store and reported in
/// ``undoneActions`` until dismissed. An action that cannot be recorded at all (its message is
/// gone meanwhile) changes nothing and says why in ``actionFailure``.
///
/// Delete never removes a message for good without the user's confirmation: messages in their
/// account's Trash wait for ``confirmRemoval(_:)`` (``ActionPrompt/confirmRemoval(_:)``), and an
/// account without a Trash for ``chooseTrash(_:for:)`` (``ActionPrompt/chooseTrash(_:)``), or
/// for ``chooseRemovalForGood(for:)`` and then ``confirmRemoval(_:)``.
///
/// Every action names its messages, which may belong to several accounts (0011); a move names
/// its target per account. An action on the selection leaves out the selected messages that
/// left the shown list meanwhile, and applies to the others.
extension AppModel {
  // MARK: Marking and flagging

  /// Marks messages read (`true`) or unread (`false`).
  public func setRead(_ read: Bool, on ids: [MessageID]) async {
    await perform(read ? "Marking as read" : "Marking as unread", ids) {
      try await $0.setRead(read, $1)
    }
  }

  /// Flags (`true`) or unflags (`false`) messages.
  public func setFlagged(_ flagged: Bool, on ids: [MessageID]) async {
    await perform(flagged ? "Flagging" : "Unflagging", ids) {
      try await $0.setFlagged(flagged, $1)
    }
  }

  /// What the read action does to these messages: marks them read (`true`) when any of the
  /// loaded ones is unread, else marks them unread.
  public func readActionMarksRead(_ ids: Set<MessageID>) -> Bool {
    let loaded = loadedMessages(ids)
    return loaded.isEmpty || loaded.contains(where: MessageList.isUnread)
  }

  /// What the flag action does to these messages: flags them (`true`) when any of the loaded
  /// ones is not flagged, else unflags them.
  public func flagActionFlags(_ ids: Set<MessageID>) -> Bool {
    let loaded = loadedMessages(ids)
    return loaded.isEmpty || loaded.contains { !MessageList.isFlagged($0) }
  }

  // MARK: Moving

  /// Where messages may be moved: for each of their accounts, that account's mailboxes only
  /// (a move never crosses accounts), without the mailbox every one of its messages is in.
  public func moveTargets(for ids: Set<MessageID>) -> [MoveTargets] {
    var mailboxesOfAccount: [AccountID: Set<MailboxID>] = [:]
    for id in ids {
      guard let place = place(of: id) else { continue }
      mailboxesOfAccount[place.account, default: []].insert(place.mailbox)
    }
    return accounts.compactMap { account in
      guard let current = mailboxesOfAccount[account.id] else { return nil }
      let items = (mailboxes[account.id] ?? []).filter {
        !(current.count == 1 && current.contains($0.id))
      }
      return MoveTargets(account: account.id, accountName: account.displayName, mailboxes: items)
    }
  }

  /// Moves messages, each to its own account's mailbox in `targets`. Nothing moves when an
  /// account of the messages has no target there.
  public func move(_ ids: [MessageID], to targets: [AccountID: MailboxID]) async {
    let shown = Set(messageList.map { [$0.mailbox.id] } ?? [])
    let leaving = Set(targets.values).isDisjoint(with: shown)
    await perform("Moving", ids, leavingTheList: leaving) { try await $0.move($1, targets) }
  }

  /// Moves messages of one account to one of its mailboxes.
  public func move(_ ids: [MessageID], to target: MailboxItem) async {
    await move(ids, to: [target.accountID: target.id])
  }

  // MARK: Deleting

  /// Deletes messages (0020): those outside their account's Trash move there; those in it are
  /// removed for good, only once the user confirmed it (``prompt`` asks, naming which of them
  /// are in the Trash). An account without a Trash first asks the user to choose one, or to
  /// remove its messages for good instead.
  public func delete(_ ids: [MessageID]) async {
    await delete(stillListed(ids), confirmed: [], removingForGood: [])
  }

  /// The user confirmed a removal that ``prompt`` asked about: removes for good its messages
  /// in the Trash and those of accounts without a Trash, and moves the others of the same
  /// delete to the Trash. Only this model makes a confirmation, so only one the user was asked
  /// about can be confirmed. A message that reached the Trash since is asked about again,
  /// unless the confirmation named it.
  public func confirmRemoval(_ confirmation: RemovalConfirmation) async {
    if prompt == .confirmRemoval(confirmation) { prompt = nil }
    await delete(
      confirmation.messages, confirmed: Set(confirmation.inTrash + confirmation.withoutTrash),
      removingForGood: confirmation.removingForGood)
  }

  /// The user chose `mailbox` as the Trash of the account a ``prompt`` asked about: keeps it
  /// as that account's Trash, then goes on with the delete.
  public func chooseTrash(_ mailbox: MailboxID, for choice: TrashChoice) async {
    if prompt == .chooseTrash(choice) { prompt = nil }
    guard let engine = actionEngine else { return }
    actionsUnderWay += 1
    defer { actionsUnderWay -= 1 }
    do {
      try await engine.setChosenTrash(mailbox, choice.account)
    } catch {
      actionFailure = "The Trash could not be chosen. \(Self.failureDetail(error))"
      return
    }
    await delete(choice.messages, confirmed: [], removingForGood: choice.removingForGood)
  }

  /// The user chose, for the account a ``prompt`` asked a Trash for, to remove its messages of
  /// the delete for good instead (0020): nothing is stored and nothing is deleted yet; the
  /// delete is planned again, and ``prompt`` asks to confirm the removal
  /// (``ActionPrompt/confirmRemoval(_:)``, naming those messages), or first asks about
  /// another account without a Trash. The next delete in that account asks again.
  public func chooseRemovalForGood(for choice: TrashChoice) async {
    if prompt == .chooseTrash(choice) { prompt = nil }
    await delete(
      choice.messages, confirmed: [],
      removingForGood: choice.removingForGood.union([choice.account])
    )
  }

  /// Leaves the question ``prompt`` asks unanswered: the delete it belongs to does nothing.
  public func cancelPrompt() {
    prompt = nil
  }

  /// Deletes `ids`, removing for good only messages in `confirmed` (which the user confirmed);
  /// asks (``prompt``) when an account has no Trash and is not in `removingForGood` (the
  /// accounts whose messages the user chose to remove for good instead), or when the messages
  /// it would remove for good are not all confirmed. The messages that move to the Trash, the
  /// confirmed ones in the Trash and the confirmed ones without a Trash are recorded apart, in
  /// that order, so that a message that reached the Trash after the user was asked is not
  /// removed with them unless the confirmation named it: the engine refuses it, and it is
  /// asked about.
  ///
  /// A message that a delete under way is carrying out is left to it (Delete chosen twice
  /// quickly): deleting it again would find it in the Trash already, and ask to remove it for
  /// good.
  ///
  /// When a step fails after an earlier one was recorded, ``actionFailure`` says how many
  /// messages were moved to the Trash, how many removed for good and how many not changed; or,
  /// when the failure may have come after its step recorded, how many may have been changed.
  private func delete(
    _ ids: [MessageID], confirmed: Set<MessageID>, removingForGood: Set<AccountID>
  ) async {
    guard let engine = actionEngine else {
      actionFailure = "Deleting could not be done: the mail store is not open."
      return
    }
    let ids = ids.filter { !messagesBeingDeleted.contains($0) }
    guard !ids.isEmpty else { return }
    messagesBeingDeleted.formUnion(ids)
    actionsUnderWay += 1
    defer {
      actionsUnderWay -= 1
      messagesBeingDeleted.subtract(ids)
    }
    var remaining = ids
    // The messages that steps already recorded moved to the Trash, and removed for good.
    var (moved, removed) = (0, 0)
    // The engine checks again in the transaction that records; a message that moved to or
    // from the Trash, or a Trash that was forgotten, in between is planned again.
    for _ in 0..<3 {
      let plan: DeletePlan
      do {
        plan = try await deletePlan(remaining, removingForGood: removingForGood, engine: engine)
      } catch {
        actionFailure = Self.deleteFailure(error, moved: moved, removed: removed, remaining.count)
        return
      }
      if let choice = plan.choice {
        prompt = .chooseTrash(choice)
        return
      }
      let confirmation = plan.confirmation
      guard Set(confirmation.inTrash + confirmation.withoutTrash).isSubset(of: confirmed) else {
        prompt = .confirmRemoval(confirmation)
        return
      }
      let moving = remaining.filter {
        !confirmation.inTrash.contains($0) && !confirmation.withoutTrash.contains($0)
      }
      do {
        if !moving.isEmpty {
          _ = try await engine.delete(moving, false)
          moved += moving.count
          deselect(moving)
          remaining.removeAll { moving.contains($0) }
        }
        if !confirmation.inTrash.isEmpty {
          _ = try await engine.delete(confirmation.inTrash, true)
          removed += confirmation.inTrash.count
          deselect(confirmation.inTrash)
          remaining.removeAll { confirmation.inTrash.contains($0) }
        }
        if !confirmation.withoutTrash.isEmpty {
          _ = try await engine.removeForGood(confirmation.withoutTrash)
          deselect(confirmation.withoutTrash)
        }
        return
      } catch is MessageDeletionError {
        continue
      } catch {
        actionFailure = Self.deleteFailure(
          error, moved: moved, removed: removed, remaining.count,
          restMayHaveChanged: !Self.recordedNothing(error))
        return
      }
    }
    let done = Self.deleteOutcome(moved: moved, removed: removed, unchanged: remaining.count)
    actionFailure =
      "Deleting could not be done: the messages kept moving meanwhile. "
      + (done.map { "\($0) " } ?? "") + "Try again."
  }

  /// What a delete of `ids` does, from the store as it is now: either a Trash to ask for, or
  /// what it removes for good (empty when every message moves to its account's Trash).
  private struct DeletePlan {
    /// The first account in the order of the messages that has no Trash and whose removal for
    /// good the user did not choose.
    var choice: TrashChoice?
    /// The messages it removes for good, in the Trash and without one.
    var confirmation: RemovalConfirmation
  }

  /// Plans a delete of `ids`; the messages of accounts without a Trash in `removingForGood`
  /// are removed for good.
  private func deletePlan(
    _ ids: [MessageID], removingForGood: Set<AccountID>, engine: ActionEngine
  ) async throws -> DeletePlan {
    // The account's Trash, `nil` for an account without one.
    var trashes: [AccountID: MailboxID?] = [:]
    var accountOf: [MessageID: AccountID] = [:]
    var inTrash: [MessageID] = []
    var withoutTrash: [MessageID] = []
    var firstWithoutTrash: AccountID?
    for id in ids {
      guard let message = try await engine.message(id) else {
        throw MailStoreError.messageNotFound(id)
      }
      let account = message.accountID
      accountOf[id] = account
      if trashes[account] == nil {
        // The mailbox the server marks as Trash wins over the one the user chose (0020).
        var trash = try await engine.mailboxes(account).first { $0.mailbox.role == .trash }?
          .mailbox.id
        if trash == nil { trash = try await engine.chosenTrash(account) }
        trashes[account] = .some(trash)
      }
      guard let trash = trashes[account] ?? nil else {
        if removingForGood.contains(account) {
          withoutTrash.append(id)
        } else if firstWithoutTrash == nil {
          firstWithoutTrash = account
        }
        continue
      }
      if message.mailboxID == trash { inTrash.append(id) }
    }
    let choice = firstWithoutTrash.map { account in
      TrashChoice(
        account: account, accountName: name(of: account), mailboxes: mailboxes[account] ?? [],
        messages: ids, accountMessages: ids.filter { accountOf[$0] == account }.count,
        removingForGood: removingForGood)
    }
    let accountsWithoutTrash = accounts.map(\.id).filter { account in
      withoutTrash.contains { accountOf[$0] == account }
    }
    return DeletePlan(
      choice: choice,
      confirmation: RemovalConfirmation(
        messages: ids, inTrash: inTrash, withoutTrash: withoutTrash,
        accountsWithoutTrash: accountsWithoutTrash.map(name(of:)),
        removingForGood: removingForGood))
  }

  /// An account's name, as the sidebar shows it.
  private func name(of account: AccountID) -> String {
    accounts.first { $0.id == account }?.displayName ?? "this account"
  }

  // MARK: Reports

  /// Removes entries from the report of undone actions, once the user saw them.
  public func dismissUndoneActions(_ ids: [UndoneActionID]) async {
    guard let engine = actionEngine, !ids.isEmpty else { return }
    dismissedUndone.formUnion(ids)
    rebuildUndoneActions()
    do {
      try await engine.dismissUndoneActions(ids)
    } catch {
      dismissedUndone.subtract(ids)
      rebuildUndoneActions()
      actionFailure = "The report could not be dismissed. \(Self.failureDetail(error))"
    }
  }

  /// Hides ``actionFailure``.
  public func dismissActionFailure() {
    actionFailure = nil
  }

  // MARK: Running an action

  /// Runs an action on the engine, on `ids` without the selected messages no longer listed
  /// (``stillListed(_:)``); says why in ``actionFailure`` when it cannot be recorded. With `leavingTheList`, the
  /// messages are no longer selected once it is recorded.
  private func perform(
    _ name: String, _ ids: [MessageID], leavingTheList: Bool = false,
    _ action: (ActionEngine, [MessageID]) async throws -> ActionResult
  ) async {
    let ids = stillListed(ids)
    guard !ids.isEmpty else { return }
    guard let engine = actionEngine else {
      actionFailure = "\(name) could not be done: the mail store is not open."
      return
    }
    actionsUnderWay += 1
    defer { actionsUnderWay -= 1 }
    do {
      _ = try await action(engine, ids)
      if leavingTheList { deselect(ids) }
    } catch {
      actionFailure = Self.failure(name, ids.count, error)
    }
  }

  /// `ids` without the selected messages that the shown list no longer holds, in the order of
  /// `ids`. The selection keeps a message that left the list (deleted or moved, here or by
  /// sync): an action on the selection applies to the messages still in the list, instead of
  /// being refused for that one. Messages that are not selected (the reading view's, or ones
  /// a caller names) stay. When none would stay, all of `ids`: the engine then says why it
  /// cannot act on them.
  private func stillListed(_ ids: [MessageID]) -> [MessageID] {
    guard let messageList, ids.count > 1, !messageList.selectedIDs.isEmpty else { return ids }
    let selected = messageList.selectedIDs
    let listed = Set(messageList.messages.map(\.id))
    let kept = ids.filter { listed.contains($0) || !selected.contains($0) }
    return kept.isEmpty ? ids : kept
  }

  /// Takes messages that left the shown list (moved or deleted) out of its selection.
  private func deselect(_ ids: [MessageID]) {
    guard let messageList, !messageList.selectedIDs.isDisjoint(with: ids) else { return }
    selectMessages(messageList.selectedIDs.subtracting(ids))
  }

  /// The loaded messages among `ids`.
  private func loadedMessages(_ ids: Set<MessageID>) -> [Message] {
    messageList?.messages.filter { ids.contains($0.id) } ?? []
  }

  /// A message's account and mailbox, from the list or the reading view.
  private func place(of id: MessageID) -> (account: AccountID, mailbox: MailboxID)? {
    if let message = messageList?.message(id) { return (message.accountID, message.mailboxID) }
    if let list = messageList, reader.message?.id == id, let message = reader.message {
      // The message shown, no longer in the list's rows (it changed meanwhile).
      return (message.accountID, list.mailbox.id)
    }
    return nil
  }

  /// "Marking as read could not be done: the message is no longer here (...)." With `done`
  /// (what an action recorded in part changed), that instead of "Nothing was changed.".
  static func failure(
    _ name: String, _ count: Int, _ error: any Error, done: String? = nil
  ) -> String {
    let changed = done ?? "Nothing was changed."
    switch error {
    case MailStoreError.messageNotFound:
      return
        "\(name) could not be done: "
        + (count == 1 ? "the message is" : "a message is")
        + " no longer here (it was deleted or moved meanwhile). \(changed)"
    case MailStoreError.mailboxNotFound:
      return "\(name) could not be done: the mailbox is no longer there. \(changed)"
    case let error as MessageDeletionError where error.kind == .noTrash:
      return "\(name) could not be done: the account has no Trash. \(changed)"
    default:
      return "\(name) could not be done. \(failureDetail(error))" + (done.map { " \($0)" } ?? "")
    }
  }

  /// Why a delete failed, after earlier steps of it moved `moved` messages to the Trash and
  /// removed `removed` for good, with `unchanged` messages left as they were; with
  /// `restMayHaveChanged`, the failing step may have recorded them.
  private static func deleteFailure(
    _ error: any Error, moved: Int, removed: Int, _ unchanged: Int,
    restMayHaveChanged: Bool = false
  ) -> String {
    guard
      let done = deleteOutcome(
        moved: moved, removed: removed, unchanged: unchanged,
        restMayHaveChanged: restMayHaveChanged)
    else {
      return failure("Deleting", unchanged, error)
    }
    return failure("Deleting", moved + removed + unchanged, error, done: done)
  }

  /// Whether `error`, thrown by an engine's action, proves that it recorded nothing: the engine
  /// throws these before it records, or in the transaction that records. Others (an unusable
  /// lock file, a failed read of the store) may come after it recorded.
  private static func recordedNothing(_ error: any Error) -> Bool {
    switch error {
    case MailStoreError.messageNotFound, MailStoreError.mailboxNotFound,
      MailStoreError.invalidAction, is MessageDeletionError:
      true
    default:
      false
    }
  }

  /// "Of these 3 messages, 1 was moved to the Trash, 1 was removed for good and 1 was not
  /// changed." (with `restMayHaveChanged`, "1 may or may not have been changed"); `nil` when
  /// nothing was recorded.
  private static func deleteOutcome(
    moved: Int, removed: Int, unchanged: Int, restMayHaveChanged: Bool = false
  ) -> String? {
    guard moved + removed > 0 else { return nil }
    func count(_ count: Int, _ what: String) -> String {
      "\(count) \(count == 1 ? "was" : "were") \(what)"
    }
    var parts: [String] = []
    if moved > 0 { parts.append(count(moved, "moved to the Trash")) }
    if removed > 0 { parts.append(count(removed, "removed for good")) }
    if unchanged > 0 {
      parts.append(
        restMayHaveChanged
          ? "\(unchanged) may or may not have been changed" : count(unchanged, "not changed"))
    }
    let list =
      parts.count == 1
      ? parts[0] : parts.dropLast().joined(separator: ", ") + " and " + parts[parts.count - 1]
    return "Of these \(moved + removed + unchanged) messages, \(list)."
  }

  private static func failureDetail(_ error: any Error) -> String {
    AddAccountFailure(storing: error).message
  }
}

/// What the actions need of the engine. The app's model uses the engine's methods
/// (``init(_:)``); a test can put its own in between.
struct ActionEngine: Sendable {
  /// ``MailEngine/MailEngine/setRead(_:on:)``.
  var setRead: @Sendable (Bool, [MessageID]) async throws -> ActionResult
  /// ``MailEngine/MailEngine/setFlagged(_:on:)``.
  var setFlagged: @Sendable (Bool, [MessageID]) async throws -> ActionResult
  /// ``MailEngine/MailEngine/move(_:to:)-(_,[AccountID:MailboxID])``.
  var move: @Sendable ([MessageID], [AccountID: MailboxID]) async throws -> ActionResult
  /// ``MailEngine/MailEngine/delete(_:confirmingRemoval:)``.
  var delete: @Sendable ([MessageID], Bool) async throws -> ActionResult
  /// ``MailEngine/MailEngine/removeForGood(_:)``.
  var removeForGood: @Sendable ([MessageID]) async throws -> ActionResult
  /// ``MailEngine/MailEngine/chosenTrash(of:)``.
  var chosenTrash: @Sendable (AccountID) async throws -> MailboxID?
  /// ``MailEngine/MailEngine/setChosenTrash(_:for:)``.
  var setChosenTrash: @Sendable (MailboxID?, AccountID) async throws -> Void
  /// ``MailEngine/MailEngine/dismissUndoneActions(_:)``.
  var dismissUndoneActions: @Sendable ([UndoneActionID]) async throws -> Void
  /// A stored message, as it is now.
  var message: @Sendable (MessageID) async throws -> Message?
  /// An account's stored mailboxes, as they are now.
  var mailboxes: @Sendable (AccountID) async throws -> [MailboxSummary]
}

extension ActionEngine {
  /// The engine's own methods.
  init(_ engine: MailEngine) {
    setRead = { try await engine.setRead($0, on: $1) }
    setFlagged = { try await engine.setFlagged($0, on: $1) }
    move = { try await engine.move($0, to: $1) }
    delete = { try await engine.delete($0, confirmingRemoval: $1) }
    removeForGood = { try await engine.removeForGood($0) }
    chosenTrash = { try await engine.chosenTrash(of: $0) }
    setChosenTrash = { try await engine.setChosenTrash($0, for: $1) }
    dismissUndoneActions = { try await engine.dismissUndoneActions($0) }
    let database = engine.database
    message = { try await database.message($0) }
    mailboxes = { try await database.mailboxes(of: $0) }
  }
}
