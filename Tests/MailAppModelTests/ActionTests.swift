import Foundation
import MailEngine
import MailModel
import MailProvider
import MailProviderTestSupport
import MailStore
import MailSync
import Synchronization
import Testing

@testable import MailAppModel

/// The user's actions on messages in the app (0020): each one's command to the engine, the
/// list's change at once, mark read on open, delete with its confirmations and the choice of a
/// Trash, moves within an account, and the report of undone actions. On an in-memory store and
/// fake servers, with sync started on a clock only the test moves.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ActionTests {
  private let servers = Servers()

  /// What the model asked the engine, in order.
  enum Command: Equatable {
    case setRead(Bool, [MessageID])
    case setFlagged(Bool, [MessageID])
    case move([MessageID], [AccountID: MailboxID])
    case delete([MessageID], confirmingRemoval: Bool)
    case removeForGood([MessageID])
    case setChosenTrash(MailboxID?, AccountID)
    case dismiss([UndoneActionID])
  }

  /// Records the commands the model gives the engine, and passes them on to it.
  final class Recorder: Sendable {
    private let recorded = Mutex<[Command]>([])

    var commands: [Command] { recorded.withLock { $0 } }

    func clear() { recorded.withLock { $0 = [] } }

    func record(_ command: Command) { recorded.withLock { $0.append(command) } }

    /// `engine`, recording every command that changes something. Each command is recorded on
    /// the main actor, where the model makes its calls, before the call leaves it: so in the
    /// order the model made them, even when two of its tasks call one after the other and the
    /// engine's work then runs elsewhere in either order.
    func wrap(_ engine: ActionEngine) -> ActionEngine {
      var wrapped = engine
      wrapped.setRead = { @MainActor [self] read, ids in
        record(.setRead(read, ids))
        return try await engine.setRead(read, ids)
      }
      wrapped.setFlagged = { @MainActor [self] flagged, ids in
        record(.setFlagged(flagged, ids))
        return try await engine.setFlagged(flagged, ids)
      }
      wrapped.move = { @MainActor [self] ids, targets in
        record(.move(ids, targets))
        return try await engine.move(ids, targets)
      }
      wrapped.delete = { @MainActor [self] ids, confirming in
        record(.delete(ids, confirmingRemoval: confirming))
        return try await engine.delete(ids, confirming)
      }
      wrapped.removeForGood = { @MainActor [self] ids in
        record(.removeForGood(ids))
        return try await engine.removeForGood(ids)
      }
      wrapped.setChosenTrash = { @MainActor [self] mailbox, account in
        record(.setChosenTrash(mailbox, account))
        try await engine.setChosenTrash(mailbox, account)
      }
      wrapped.dismissUndoneActions = { @MainActor [self] ids in
        record(.dismiss(ids))
        try await engine.dismissUndoneActions(ids)
      }
      return wrapped
    }
  }

  /// A model syncing one account per host, each with `count` messages in its inbox, the
  /// engine's commands recorded.
  private struct Fixture {
    let model: AppModel
    let accounts: [Account]
    /// Each account's server, in the order of `accounts`.
    let servers: [FakeMailServer]
    let recorder: Recorder
  }

  private func synced(
    _ hosts: [String] = ["imap.example.test"], messages count: Int = 3,
    setUp: (FakeMailServer) -> Void = { _ in }
  ) async throws -> Fixture {
    let model = AppModel(environment: servers.environment())
    await model.open()
    var accounts: [Account] = []
    var added: [FakeMailServer] = []
    for (index, host) in hosts.enumerated() {
      let server = servers.add(host, password: "secret")
      added.append(server)
      setUp(server)
      server.appendMessages(count, to: "INBOX")
      let form = model.makeAddAccountForm()
      form.emailAddress = "alice\(index)@example.test"
      form.host = host
      form.password = "secret"
      await form.submit()
      guard case .added(let account) = form.state else {
        Issue.record("not added: \(form.state)")
        throw CancellationError()
      }
      accounts.append(account)
    }
    await model.startSync()
    for account in accounts {
      await until { (model.syncStatus.accounts[account.id]?.finishedPasses ?? 0) >= 1 }
      await until { model.mailboxes[account.id]?.first?.totalCount == count }
    }
    let recorder = Recorder()
    model.actionEngine = recorder.wrap(try #require(model.actionEngine))
    return Fixture(model: model, accounts: accounts, servers: added, recorder: recorder)
  }

  /// Selects `account`'s mailbox `name` and returns its list once its first page is read.
  private func select(_ model: AppModel, _ account: Account, _ name: String) async throws
    -> MessageList
  {
    let item = try mailbox(model, account, name)
    model.selectMailbox(item.id)
    let list = try #require(model.messageList)
    await until { !list.isLoading }
    return list
  }

  private func mailbox(_ model: AppModel, _ account: Account, _ name: String) throws
    -> MailboxItem
  {
    try #require(model.mailboxes[account.id]?.first { $0.name == name }, "no mailbox \(name)")
  }

  /// Returns once every action has ended.
  private func settled(_ model: AppModel) async {
    await until { model.actionsUnderWay == 0 }
  }

  /// Returns once `condition` holds of the server, which sync changes on its own tasks.
  private func eventually(_ condition: () -> Bool) async {
    while !condition() {
      if Task.isCancelled {
        Issue.record("the server never got there")
        return
      }
      await Task.yield()
    }
  }

  /// Lets the periodic sync of every account run.
  private func nextPeriodicSync() {
    servers.clock.advance(by: SyncPolicy().periodicInterval)
  }

  private func flags(_ list: MessageList, _ id: MessageID) -> MessageFlags? {
    list.messages.first { $0.id == id }?.header.flags
  }

  // MARK: Marking and flagging

  @Test func markingAndFlaggingChangeTheListAtOnceAndSyncSendsThem() async throws {
    let fixture = try await synced()
    let model = fixture.model
    let server = fixture.servers[0]
    let list = try await select(model, fixture.accounts[0], "Inbox")
    let ids = list.messages.map(\.id)
    #expect(ids.count == 3)
    let both = [ids[0], ids[1]]
    model.selectMessages(Set(both))
    // Several selected: nothing is opened, nothing marked.
    #expect(model.reader.messageID == nil)
    #expect(list.selectedMessages.map(\.id) == both)
    #expect(model.readActionMarksRead(Set(both)))
    #expect(model.flagActionFlags(Set(both)))

    // Sending waits at the sign-in; the list shows the change before the server has it.
    servers.signIns.close()
    await model.setRead(true, on: both)
    #expect(fixture.recorder.commands == [.setRead(true, both)])
    await until { both.allSatisfy { flags(list, $0)?.contains(.seen) == true } }
    // The mailbox's counts follow the store apart from the list, a moment later or sooner.
    await until { model.mailboxes[fixture.accounts[0].id]?.first?.unreadCount == 1 }
    #expect(!model.readActionMarksRead(Set(both)))
    #expect(server.header(uid: 3, in: "INBOX")?.flags.contains(.seen) == false)
    servers.signIns.open()
    await eventually {
      [UInt32(2), 3].allSatisfy {
        server.header(uid: $0, in: "INBOX")?.flags.contains(.seen) == true
      }
    }

    fixture.recorder.clear()
    await model.setFlagged(true, on: [ids[2]])
    await model.setRead(false, on: [ids[0]])
    #expect(fixture.recorder.commands == [.setFlagged(true, [ids[2]]), .setRead(false, [ids[0]])])
    await until {
      flags(list, ids[2])?.contains(.flagged) == true
        && flags(list, ids[0])?.contains(.seen) == false
    }
    #expect(!model.flagActionFlags([ids[2]]))
    await eventually {
      server.header(uid: 1, in: "INBOX")?.flags.contains(.flagged) == true
        && server.header(uid: 3, in: "INBOX")?.flags.contains(.seen) == false
    }
    #expect(model.actionFailure == nil)
    await model.stopSync()
  }

  // MARK: Opening marks read

  @Test func openingAMessageMarksItReadAndUnreadWhileOpenStaysUnread() async throws {
    let fixture = try await synced()
    let model = fixture.model
    let list = try await select(model, fixture.accounts[0], "Inbox")
    let id = list.messages[0].id
    let other = list.messages[1].id

    model.selectMessage(id)
    await settled(model)
    #expect(fixture.recorder.commands == [.setRead(true, [id])])
    await until { flags(list, id)?.contains(.seen) == true }

    // Marked unread while it is open: it stays unread, through selecting it again and through
    // the list's updates.
    await model.setRead(false, on: [id])
    await until { flags(list, id)?.contains(.seen) == false }
    model.selectMessage(id)
    model.selectMessages([id])
    nextPeriodicSync()
    await until { (model.syncStatus.accounts[fixture.accounts[0].id]?.finishedPasses ?? 0) >= 2 }
    await settled(model)
    #expect(flags(list, id)?.contains(.seen) == false)
    #expect(fixture.recorder.commands == [.setRead(true, [id]), .setRead(false, [id])])

    // Opened again (after another one), it is marked read again; a message already read is
    // not marked.
    model.selectMessage(other)
    model.selectMessage(id)
    await settled(model)
    await until { flags(list, id)?.contains(.seen) == true }
    // The two marks run as tasks of their own, which reach the engine in either order.
    let commands = fixture.recorder.commands
    #expect(commands.prefix(2) == [.setRead(true, [id]), .setRead(false, [id])])
    #expect(commands.count == 4)
    let reopened = commands.dropFirst(2)
    #expect(reopened.contains(.setRead(true, [other])) && reopened.contains(.setRead(true, [id])))
    fixture.recorder.clear()
    model.selectMessage(other)
    await settled(model)
    #expect(fixture.recorder.commands.isEmpty)
    await model.stopSync()
  }

  // MARK: Deleting

  @Test func deleteMovesMessagesToTheTrashAtOnce() async throws {
    let fixture = try await synced()
    let model = fixture.model
    let server = fixture.servers[0]
    let account = fixture.accounts[0]
    let list = try await select(model, account, "Inbox")
    let id = list.messages[0].id
    model.selectMessage(id)
    await settled(model)
    fixture.recorder.clear()

    await model.delete([id])
    #expect(model.prompt == nil)
    #expect(fixture.recorder.commands == [.delete([id], confirmingRemoval: false)])
    // It leaves the list and the selection at once, and the Trash holds it.
    #expect(list.selectedIDs.isEmpty)
    #expect(model.reader.messageID == nil)
    await until { list.messages.count == 2 }
    await until { (try? mailbox(model, account, "Trash").totalCount) == 1 }
    await eventually { server.uids(in: "Trash").count == 1 && server.uids(in: "INBOX").count == 2 }
    #expect(model.actionFailure == nil)
    await model.stopSync()
  }

  /// Delete chosen twice quickly: the second arrives while the first is carried out, its
  /// message already in the Trash. It is left to the first: no question about removing it for
  /// good, and the other messages of the second delete are deleted.
  @Test func aSecondDeleteLeavesTheMessagesOfADeleteUnderWayToIt() async throws {
    let fixture = try await synced()
    let model = fixture.model
    let server = fixture.servers[0]
    let account = fixture.accounts[0]
    let list = try await select(model, account, "Inbox")
    let id = list.messages[0].id
    let other = list.messages[1].id
    // The engine records each delete, then holds its return until the gate opens.
    let returning = Gate()
    returning.close()
    var engine = try #require(model.actionEngine)
    let recorded = engine.delete
    engine.delete = { ids, confirming in
      let result = try await recorded(ids, confirming)
      await returning.pass()
      return result
    }
    model.actionEngine = engine
    fixture.recorder.clear()

    let first = Task { await model.delete([id]) }
    await returning.waitForArrivals(1)
    await until { (try? mailbox(model, account, "Trash").totalCount) == 1 }
    await model.delete([id])
    #expect(fixture.recorder.commands == [.delete([id], confirmingRemoval: false)])
    // The second delete with another message: that one is deleted (its engine call arrives at
    // the gate), and nothing is asked.
    let second = Task { await model.delete([id, other]) }
    while returning.arrivals < 2 && model.prompt == nil && !Task.isCancelled {
      await Task.yield()
    }
    let asked = model.prompt
    returning.open()
    await first.value
    await second.value
    try #require(asked == nil, "asked: \(String(describing: asked))")
    #expect(
      fixture.recorder.commands == [
        .delete([id], confirmingRemoval: false), .delete([other], confirmingRemoval: false),
      ])
    #expect(model.prompt == nil)
    #expect(model.actionFailure == nil)
    await until { list.messages.count == 1 }
    await until { (try? mailbox(model, account, "Trash").totalCount) == 2 }
    await eventually { server.uids(in: "Trash").count == 2 && server.uids(in: "INBOX").count == 1 }
    // Once it ended, the message is no longer being deleted: in the Trash, it is asked about.
    await model.delete([id])
    guard case .confirmRemoval(let confirmation) = model.prompt else {
      Issue.record("no confirmation: \(String(describing: model.prompt))")
      return
    }
    #expect(confirmation.inTrash == [id])
    model.cancelPrompt()
    await model.stopSync()
  }

  /// The selection keeps a message that left the list (deleted elsewhere): an action on the
  /// selection applies to the messages still in the list, instead of being refused for all.
  @Test func anActionOnASelectionThatPartlyLeftTheListAppliesToTheRest() async throws {
    let fixture = try await synced()
    let model = fixture.model
    let server = fixture.servers[0]
    let account = fixture.accounts[0]
    let list = try await select(model, account, "Inbox")
    let selected = list.messages.map(\.id)
    model.selectMessages(Set(selected))
    let gone = try #require(list.messages.first { $0.header.subject == "Message 1" }).id
    let rest = selected.filter { $0 != gone }
    server.remove(MessageUIDSet(uids: [1]), from: "INBOX")
    nextPeriodicSync()
    await until { list.messages.count == 2 }
    #expect(list.selectedIDs == Set(selected))
    fixture.recorder.clear()

    await model.setFlagged(true, on: selected)
    try #require(model.actionFailure == nil)
    #expect(fixture.recorder.commands == [.setFlagged(true, rest)])
    await until { rest.allSatisfy { flags(list, $0)?.contains(.flagged) == true } }

    await model.delete(selected)
    #expect(model.actionFailure == nil)
    #expect(model.prompt == nil)
    #expect(
      fixture.recorder.commands == [
        .setFlagged(true, rest), .delete(rest, confirmingRemoval: false),
      ])
    await until { list.messages.isEmpty }
    await eventually { server.uids(in: "Trash").count == 2 && server.uids(in: "INBOX").isEmpty }
    await model.stopSync()
  }

  /// A selection that holds only a message that left the list (as one that a partly failed
  /// delete leaves): deleting it is refused for that message, and nothing is changed.
  @Test func anActionOnASelectionThatLeftTheListIsRefused() async throws {
    let fixture = try await synced()
    let model = fixture.model
    let server = fixture.servers[0]
    let list = try await select(model, fixture.accounts[0], "Inbox")
    let gone = try #require(list.messages.first { $0.header.subject == "Message 1" }).id
    model.selectMessages([gone])
    server.remove(MessageUIDSet(uids: [1]), from: "INBOX")
    nextPeriodicSync()
    await until { list.messages.count == 2 }
    await settled(model)
    #expect(list.selectedIDs == [gone])
    fixture.recorder.clear()

    await model.delete(Array(list.selectedIDs))
    #expect(
      model.actionFailure
        == "Deleting could not be done: the message is no longer here (it was deleted or moved "
        + "meanwhile). Nothing was changed.")
    #expect(model.prompt == nil)
    #expect(fixture.recorder.commands.isEmpty)
    #expect(list.messages.count == 2)
    await model.stopSync()
  }

  @Test func deletingInTheTrashRemovesForGoodOnlyOnceConfirmed() async throws {
    let fixture = try await synced { $0.appendMessages(2, to: "Trash") }
    let model = fixture.model
    let server = fixture.servers[0]
    let account = fixture.accounts[0]
    await until { (try? mailbox(model, account, "Trash").totalCount) == 2 }
    let trash = try await select(model, account, "Trash")
    let inTrash = trash.messages.map(\.id)
    let inbox = try await select(model, account, "Inbox")
    let outside = inbox.messages[0].id
    fixture.recorder.clear()

    // A mixed selection (messages of the Trash and of the inbox): the confirmation names the
    // ones in the Trash, and nothing is recorded until it is answered.
    let mixed = inTrash + [outside]
    await model.delete(mixed)
    guard case .confirmRemoval(let confirmation) = model.prompt else {
      Issue.record("no confirmation: \(String(describing: model.prompt))")
      return
    }
    #expect(confirmation.messages == mixed)
    #expect(confirmation.inTrash == inTrash)
    #expect(confirmation.movingToTrash == 1)
    #expect(confirmation.title == "Delete 2 Messages Permanently?")
    #expect(
      confirmation.message
        == "2 of the 3 selected messages are in the Trash. Deleting them there removes them for "
        + "good, on the server too. This cannot be undone. The other message moves to the Trash.")
    #expect(fixture.recorder.commands.isEmpty)

    // Cancelled: nothing happens.
    model.cancelPrompt()
    #expect(model.prompt == nil)
    await settled(model)
    #expect(fixture.recorder.commands.isEmpty)
    #expect(server.uids(in: "Trash").count == 2)
    #expect(inbox.messages.count == 3)

    // Confirmed: the one outside moves to the Trash, the ones in it are removed for good, each
    // asked of the engine apart, the confirmed ones last.
    await model.delete(mixed)
    guard case .confirmRemoval(let again) = model.prompt else {
      Issue.record("no confirmation: \(String(describing: model.prompt))")
      return
    }
    #expect(again == confirmation)
    await model.confirmRemoval(again)
    #expect(model.prompt == nil)
    #expect(
      fixture.recorder.commands == [
        .delete([outside], confirmingRemoval: false), .delete(inTrash, confirmingRemoval: true),
      ])
    await until { inbox.messages.count == 2 }
    await until { (try? mailbox(model, account, "Trash").totalCount) == 1 }
    await eventually { server.uids(in: "Trash").count == 1 && server.uids(in: "INBOX").count == 2 }

    // A single message in the Trash: its own confirmation.
    let moved = try await select(model, account, "Trash")
    let last = try #require(moved.messages.first?.id)
    await model.delete([last])
    guard case .confirmRemoval(let single) = model.prompt else {
      Issue.record("no confirmation: \(String(describing: model.prompt))")
      return
    }
    #expect(single.title == "Delete 1 Message Permanently?")
    #expect(
      single.message
        == "This message is in the Trash. Deleting it there removes it for good, on the server "
        + "too. This cannot be undone.")
    model.cancelPrompt()
    #expect(model.actionFailure == nil)
    await model.stopSync()
  }

  @Test func withoutATrashTheUserChoosesOneAndIsAskedAgainOnceItIsGone() async throws {
    let fixture = try await synced { server in
      server.deleteMailbox("Trash")
      server.addMailbox(FakeMailServer.mailbox("Bin"))
    }
    let model = fixture.model
    let server = fixture.servers[0]
    let account = fixture.accounts[0]
    let list = try await select(model, account, "Inbox")
    let ids = list.messages.map(\.id)
    let bin = try mailbox(model, account, "Bin")
    fixture.recorder.clear()

    // Asked for a Trash among the account's mailboxes (not its inbox); nothing is recorded.
    await model.delete([ids[0]])
    guard case .chooseTrash(let choice) = model.prompt else {
      Issue.record("no choice asked: \(String(describing: model.prompt))")
      return
    }
    #expect(choice.account == account.id)
    #expect(choice.accountName == account.displayName)
    #expect(choice.mailboxes.map(\.name) == ["Archive", "Bin", "Drafts", "Junk", "Sent"])
    #expect(choice.suggested == bin.id)
    // The other choice, removing for good, is offered too.
    #expect(choice.accountMessages == 1)
    #expect(
      choice.message
        == "The server of \(account.displayName) marks no mailbox as its Trash. Choose the "
        + "mailbox that deleted messages of this account go to; it stays this account's Trash "
        + "until that mailbox is gone from the server. Or delete the selected message of this "
        + "account permanently, without a Trash; the next delete asks again.")
    #expect(fixture.recorder.commands.isEmpty)
    model.cancelPrompt()
    #expect(model.prompt == nil)

    // Chosen: stored through the engine, and the delete goes on into it.
    await model.delete([ids[0]])
    guard case .chooseTrash(let again) = model.prompt else {
      Issue.record("no choice asked: \(String(describing: model.prompt))")
      return
    }
    await model.chooseTrash(bin.id, for: again)
    #expect(model.prompt == nil)
    #expect(
      fixture.recorder.commands == [
        .setChosenTrash(bin.id, account.id), .delete([ids[0]], confirmingRemoval: false),
      ])
    await until { list.messages.count == 2 }
    await eventually { server.uids(in: "Bin").count == 1 }
    // The next delete needs no question.
    fixture.recorder.clear()
    await model.delete([ids[1]])
    #expect(model.prompt == nil)
    #expect(fixture.recorder.commands == [.delete([ids[1]], confirmingRemoval: false)])
    await until { list.messages.map(\.id) == [ids[2]] }
    await eventually { server.uids(in: "Bin").count == 2 }

    // The chosen mailbox is gone from the server: the choice is forgotten, and asked again.
    server.deleteMailbox("Bin")
    nextPeriodicSync()
    await until { model.mailboxes[account.id]?.contains { $0.name == "Bin" } == false }
    fixture.recorder.clear()
    await model.delete([ids[2]])
    guard case .chooseTrash(let third) = model.prompt else {
      Issue.record("no choice asked: \(String(describing: model.prompt))")
      return
    }
    #expect(third.suggested == nil)
    #expect(fixture.recorder.commands.isEmpty)
    model.cancelPrompt()
    #expect(list.messages.map(\.id) == [ids[2]])
    await model.stopSync()
  }

  /// Without a Trash, the user may remove the messages for good instead of choosing one (0020):
  /// only after a confirmation that names them; cancelled at either step, nothing happens; and
  /// nothing is kept, so the next delete asks again.
  @Test func withoutATrashTheUserMayRemoveForGoodOnceConfirmed() async throws {
    let fixture = try await synced { $0.deleteMailbox("Trash") }
    let model = fixture.model
    let server = fixture.servers[0]
    let account = fixture.accounts[0]
    let engine = try #require(model.actionEngine)
    let list = try await select(model, account, "Inbox")
    let ids = list.messages.map(\.id)
    let selected = [ids[0], ids[1]]
    model.selectMessages(Set(selected))
    fixture.recorder.clear()

    // Both choices are offered; nothing is recorded.
    await model.delete(selected)
    guard case .chooseTrash(let choice) = model.prompt else {
      Issue.record("no choice asked: \(String(describing: model.prompt))")
      return
    }
    #expect(choice.accountMessages == 2)
    #expect(
      choice.message.hasSuffix(
        "Or delete the 2 selected messages of this account permanently, without a Trash; the "
          + "next delete asks again."))
    #expect(fixture.recorder.commands.isEmpty)

    // Cancelled at the first step: nothing happens.
    model.cancelPrompt()
    #expect(model.prompt == nil)

    // Removing for good chosen: a confirmation that names what happens and to how many; still
    // nothing recorded, and no Trash kept.
    await model.delete(selected)
    guard case .chooseTrash(let again) = model.prompt else {
      Issue.record("no choice asked: \(String(describing: model.prompt))")
      return
    }
    await model.chooseRemovalForGood(for: again)
    guard case .confirmRemoval(let confirmation) = model.prompt else {
      Issue.record("no confirmation: \(String(describing: model.prompt))")
      return
    }
    #expect(confirmation.messages == selected)
    #expect(confirmation.inTrash.isEmpty)
    #expect(confirmation.withoutTrash == selected)
    #expect(confirmation.accountsWithoutTrash == [account.displayName])
    #expect(confirmation.movingToTrash == 0)
    #expect(confirmation.title == "Delete 2 Messages Permanently?")
    #expect(
      confirmation.message
        == "These 2 messages belong to \(account.displayName), which has no Trash. Deleting "
        + "them removes them for good, on the server too. This cannot be undone.")
    #expect(fixture.recorder.commands.isEmpty)
    #expect(try await engine.chosenTrash(account.id) == nil)

    // Cancelled at the second step: nothing happens.
    model.cancelPrompt()
    #expect(model.prompt == nil)
    await settled(model)
    #expect(fixture.recorder.commands.isEmpty)
    #expect(list.messages.count == 3)
    #expect(list.selectedIDs == Set(selected))
    #expect(server.uids(in: "INBOX").count == 3)

    // Confirmed: exactly the selected messages are removed for good, on the server too, and no
    // Trash is kept.
    await model.delete(selected)
    guard case .chooseTrash(let third) = model.prompt else {
      Issue.record("no choice asked: \(String(describing: model.prompt))")
      return
    }
    await model.chooseRemovalForGood(for: third)
    guard case .confirmRemoval(let confirmed) = model.prompt else {
      Issue.record("no confirmation: \(String(describing: model.prompt))")
      return
    }
    #expect(confirmed == confirmation)
    await model.confirmRemoval(confirmed)
    #expect(model.prompt == nil)
    #expect(model.actionFailure == nil)
    #expect(fixture.recorder.commands == [.removeForGood(selected)])
    #expect(list.selectedIDs.isEmpty)
    await until { list.messages.map(\.id) == [ids[2]] }
    await eventually { server.uids(in: "INBOX").count == 1 }
    #expect(server.header(uid: 1, in: "INBOX")?.subject == "Message 1")
    for path in ["Archive", "Drafts", "Junk", "Sent"] {
      #expect(server.uids(in: path).isEmpty, "\(path) received a message")
    }
    #expect(try await engine.chosenTrash(account.id) == nil)

    // The next delete asks again.
    fixture.recorder.clear()
    await model.delete([ids[2]])
    guard case .chooseTrash(let next) = model.prompt else {
      Issue.record("no choice asked: \(String(describing: model.prompt))")
      return
    }
    #expect(next.accountMessages == 1)
    #expect(fixture.recorder.commands.isEmpty)
    model.cancelPrompt()
    #expect(list.messages.map(\.id) == [ids[2]])
    await model.stopSync()
  }

  /// A delete across accounts, one without a Trash: removing that account's messages for good
  /// is confirmed together with what the delete does to the others (here, one in its Trash and
  /// one moving there), and carried out in parts: the moves, the removals in the Trash, then
  /// the removals without a Trash.
  @Test func removingForGoodWithoutATrashAcrossAccountsIsConfirmedWithTheRest() async throws {
    var index = 0
    let fixture = try await synced(["imap.one.test", "imap.two.test"]) { server in
      if index == 0 { server.deleteMailbox("Trash") } else { server.appendMessages(1, to: "Trash") }
      index += 1
    }
    let model = fixture.model
    let (one, two) = (fixture.accounts[0], fixture.accounts[1])
    let (serverOne, serverTwo) = (fixture.servers[0], fixture.servers[1])
    await until { (try? mailbox(model, two, "Trash").totalCount) == 1 }
    let inTrash = try #require(try await select(model, two, "Trash").messages.first?.id)
    let outside = try #require(try await select(model, two, "Inbox").messages.first?.id)
    let withoutTrash = try #require(try await select(model, one, "Inbox").messages.first?.id)
    fixture.recorder.clear()

    let ids = [withoutTrash, outside, inTrash]
    await model.delete(ids)
    guard case .chooseTrash(let choice) = model.prompt else {
      Issue.record("no choice asked: \(String(describing: model.prompt))")
      return
    }
    #expect(choice.account == one.id)
    #expect(choice.accountMessages == 1)
    await model.chooseRemovalForGood(for: choice)
    guard case .confirmRemoval(let confirmation) = model.prompt else {
      Issue.record("no confirmation: \(String(describing: model.prompt))")
      return
    }
    #expect(confirmation.inTrash == [inTrash])
    #expect(confirmation.withoutTrash == [withoutTrash])
    #expect(confirmation.movingToTrash == 1)
    #expect(confirmation.title == "Delete 2 Messages Permanently?")
    #expect(
      confirmation.message
        == "1 of the 3 selected messages is in the Trash. Deleting it there removes it for good, "
        + "on the server too. 1 of the 3 selected messages belongs to \(one.displayName), which "
        + "has no Trash. Deleting it removes it for good, on the server too. This cannot be "
        + "undone. The other message moves to the Trash.")
    #expect(fixture.recorder.commands.isEmpty)

    await model.confirmRemoval(confirmation)
    #expect(model.prompt == nil)
    #expect(model.actionFailure == nil)
    #expect(
      fixture.recorder.commands == [
        .delete([outside], confirmingRemoval: false), .delete([inTrash], confirmingRemoval: true),
        .removeForGood([withoutTrash]),
      ])
    await until {
      (try? mailbox(model, one, "Inbox").totalCount) == 2
        && (try? mailbox(model, two, "Inbox").totalCount) == 2
        && (try? mailbox(model, two, "Trash").totalCount) == 1
    }
    await eventually {
      serverOne.uids(in: "INBOX").count == 2 && serverTwo.uids(in: "INBOX").count == 2
        && serverTwo.uids(in: "Trash").count == 1
        && serverTwo.header(uid: 1, in: "Trash") == nil
    }
    #expect(try await #require(model.actionEngine).chosenTrash(one.id) == nil)
    await model.stopSync()
  }

  /// A delete carried out in parts whose last part fails (sync dropped the message of the
  /// account without a Trash just before it): the earlier parts stay done, and the failure says
  /// what was done and what was not, instead of "Nothing was changed.".
  @Test func aDeleteThatFailsAfterAnEarlierPartSaysWhatWasDone() async throws {
    var index = 0
    let fixture = try await synced(["imap.one.test", "imap.two.test"]) { server in
      if index == 0 { server.deleteMailbox("Trash") } else { server.appendMessages(1, to: "Trash") }
      index += 1
    }
    let model = fixture.model
    let (one, two) = (fixture.accounts[0], fixture.accounts[1])
    let (serverOne, serverTwo) = (fixture.servers[0], fixture.servers[1])
    await until { (try? mailbox(model, two, "Trash").totalCount) == 1 }
    let inTrash = try #require(try await select(model, two, "Trash").messages.first?.id)
    let outside = try #require(try await select(model, two, "Inbox").messages.first?.id)
    let list = try await select(model, one, "Inbox")
    let withoutTrash = try #require(list.messages.first { $0.header.subject == "Message 1" }).id
    model.selectMessages([withoutTrash])
    await settled(model)
    // The message without a Trash is deleted on its server, and sync drops it, after the moves
    // and removals in the Trash were recorded and before its removal reaches the engine.
    var engine = try #require(model.actionEngine)
    let removeForGood = engine.removeForGood
    let clock = servers.clock
    engine.removeForGood = { @MainActor ids in
      serverOne.remove(MessageUIDSet(uids: [1]), from: "INBOX")
      clock.advance(by: SyncPolicy().periodicInterval)
      await until { model.mailboxes[one.id]?.first { $0.name == "Inbox" }?.totalCount == 2 }
      return try await removeForGood(ids)
    }
    model.actionEngine = engine
    fixture.recorder.clear()

    await model.delete([withoutTrash, outside, inTrash])
    guard case .chooseTrash(let choice) = model.prompt else {
      Issue.record("no choice asked: \(String(describing: model.prompt))")
      return
    }
    await model.chooseRemovalForGood(for: choice)
    guard case .confirmRemoval(let confirmation) = model.prompt else {
      Issue.record("no confirmation: \(String(describing: model.prompt))")
      return
    }
    await model.confirmRemoval(confirmation)
    #expect(
      fixture.recorder.commands == [
        .delete([outside], confirmingRemoval: false), .delete([inTrash], confirmingRemoval: true),
        .removeForGood([withoutTrash]),
      ])
    #expect(
      model.actionFailure
        == "Deleting could not be done: a message is no longer here (it was deleted or moved "
        + "meanwhile). Of these 3 messages, 1 was moved to the Trash, 1 was removed for good and "
        + "1 was not changed.")
    #expect(model.prompt == nil)
    #expect(model.actionsUnderWay == 0)
    #expect(model.messagesBeingDeleted.isEmpty)
    // The list no longer shows the message sync dropped, once its own query of the store
    // catches up (the mailbox's counts that the removal waited for follow the store apart from
    // it); the selection keeps it, as it keeps any message that left the list.
    await until { list.messages.count == 2 && !list.messages.contains { $0.id == withoutTrash } }
    #expect(list.selectedIDs == [withoutTrash])
    // The parts recorded stay done, and are sent.
    await until {
      (try? mailbox(model, two, "Inbox").totalCount) == 2
        && (try? mailbox(model, two, "Trash").totalCount) == 1
    }
    await eventually {
      serverTwo.uids(in: "INBOX").count == 2 && serverTwo.uids(in: "Trash").count == 1
        && serverTwo.header(uid: 1, in: "Trash") == nil
    }
    #expect(model.undoneActions.isEmpty)
    await model.stopSync()
  }

  /// As above, the last part failing after it was recorded (the lock file became unusable while
  /// the engine waited for it): the failure says what the earlier parts did, and does not claim
  /// that the rest was not changed.
  @Test func aDeleteThatFailsAfterALaterPartWasRecordedDoesNotClaimItUnchanged() async throws {
    var index = 0
    let fixture = try await synced(["imap.one.test", "imap.two.test"]) { server in
      if index == 0 { server.deleteMailbox("Trash") }
      index += 1
    }
    let model = fixture.model
    let (one, two) = (fixture.accounts[0], fixture.accounts[1])
    let outside = try #require(try await select(model, two, "Inbox").messages.first?.id)
    let list = try await select(model, one, "Inbox")
    let withoutTrash = try #require(list.messages.first?.id)
    var engine = try #require(model.actionEngine)
    let removeForGood = engine.removeForGood
    engine.removeForGood = { ids in
      _ = try await removeForGood(ids)
      throw DataDirectoryLockError.unusable(
        directory: URL(fileURLWithPath: "/data", isDirectory: true), code: 13)
    }
    model.actionEngine = engine
    fixture.recorder.clear()

    await model.delete([withoutTrash, outside])
    guard case .chooseTrash(let choice) = model.prompt else {
      Issue.record("no choice asked: \(String(describing: model.prompt))")
      return
    }
    await model.chooseRemovalForGood(for: choice)
    guard case .confirmRemoval(let confirmation) = model.prompt else {
      Issue.record("no confirmation: \(String(describing: model.prompt))")
      return
    }
    await model.confirmRemoval(confirmation)
    #expect(
      fixture.recorder.commands == [
        .delete([outside], confirmingRemoval: false), .removeForGood([withoutTrash]),
      ])
    #expect(
      model.actionFailure
        == "Deleting could not be done. The local mail store could not be used: the lock file "
        + "in /data/ cannot be used (error 13). Of these 2 messages, 1 was moved to the Trash "
        + "and 1 may or may not have been changed.")
    // The removal was recorded.
    await until { !list.messages.contains { $0.id == withoutTrash } }
    await model.stopSync()
  }

  /// The user chose to remove an account's messages for good, and the account gains a Trash
  /// before they confirm: the delete, planned again at the confirmation, moves them to that
  /// Trash instead.
  @Test func aTrashThatAppearsBeforeTheConfirmationTakesTheMessages() async throws {
    let fixture = try await synced { $0.deleteMailbox("Trash") }
    let model = fixture.model
    let server = fixture.servers[0]
    let account = fixture.accounts[0]
    let list = try await select(model, account, "Inbox")
    let ids = list.messages.map(\.id)
    let selected = [ids[0], ids[1]]
    fixture.recorder.clear()

    await model.delete(selected)
    guard case .chooseTrash(let choice) = model.prompt else {
      Issue.record("no choice asked: \(String(describing: model.prompt))")
      return
    }
    await model.chooseRemovalForGood(for: choice)
    guard case .confirmRemoval(let confirmation) = model.prompt else {
      Issue.record("no confirmation: \(String(describing: model.prompt))")
      return
    }
    #expect(confirmation.withoutTrash == selected)

    server.addMailbox(FakeMailServer.mailbox("Trash", role: .trash))
    nextPeriodicSync()
    await until { model.mailboxes[account.id]?.contains { $0.role == .trash } == true }
    await model.confirmRemoval(confirmation)
    #expect(model.prompt == nil)
    #expect(model.actionFailure == nil)
    #expect(fixture.recorder.commands == [.delete(selected, confirmingRemoval: false)])
    await until { list.messages.map(\.id) == [ids[2]] }
    await until { (try? mailbox(model, account, "Trash").totalCount) == 2 }
    await eventually { server.uids(in: "Trash").count == 2 && server.uids(in: "INBOX").count == 1 }
    await model.stopSync()
  }

  /// As above, the account's own mailbox that holds one of the messages becoming its Trash: the
  /// message there is removed for good, as the user confirmed, without a new question; the
  /// other moves to that Trash.
  @Test func aMessageInTheMailboxThatBecomesTheTrashIsRemovedAsConfirmed() async throws {
    let fixture = try await synced { server in
      server.deleteMailbox("Trash")
      server.addMailbox(FakeMailServer.mailbox("Bin"))
      server.appendMessages(1, to: "Bin")
    }
    let model = fixture.model
    let server = fixture.servers[0]
    let account = fixture.accounts[0]
    await until { (try? mailbox(model, account, "Bin").totalCount) == 1 }
    let inBin = try #require(try await select(model, account, "Bin").messages.first?.id)
    let inbox = try await select(model, account, "Inbox")
    let outside = inbox.messages[0].id
    let selected = [inBin, outside]
    fixture.recorder.clear()

    await model.delete(selected)
    guard case .chooseTrash(let choice) = model.prompt else {
      Issue.record("no choice asked: \(String(describing: model.prompt))")
      return
    }
    await model.chooseRemovalForGood(for: choice)
    guard case .confirmRemoval(let confirmation) = model.prompt else {
      Issue.record("no confirmation: \(String(describing: model.prompt))")
      return
    }
    #expect(confirmation.inTrash.isEmpty)
    #expect(confirmation.withoutTrash == selected)

    // The server marks Bin as its Trash: only the listing changes, Bin keeps its messages.
    server.overrideListing(
      FakeMailServer.standardMailboxes.filter { $0.path != "Trash" }
        + [FakeMailServer.mailbox("Bin", role: .trash)])
    nextPeriodicSync()
    await until { (try? mailbox(model, account, "Bin"))?.role == .trash }
    await model.confirmRemoval(confirmation)
    #expect(model.prompt == nil)
    #expect(model.actionFailure == nil)
    #expect(
      fixture.recorder.commands == [
        .delete([outside], confirmingRemoval: false), .delete([inBin], confirmingRemoval: true),
      ])
    await until { inbox.messages.count == 2 }
    await until { (try? mailbox(model, account, "Bin").totalCount) == 1 }
    await eventually {
      server.uids(in: "Bin").count == 1 && server.header(uid: 1, in: "Bin") == nil
        && server.uids(in: "INBOX").count == 2
    }
    await model.stopSync()
  }

  /// A Trash chosen while the server marks one (chosen before the server marked it, say) does
  /// not count: a message in the chosen mailbox is not in the Trash, so deleting it moves it to
  /// the marked Trash without asking to remove it for good.
  @Test func theMarkedTrashWinsOverAChosenOne() async throws {
    let fixture = try await synced { $0.appendMessages(1, to: "Archive") }
    let model = fixture.model
    let server = fixture.servers[0]
    let account = fixture.accounts[0]
    await until { (try? mailbox(model, account, "Archive").totalCount) == 1 }
    let archive = try mailbox(model, account, "Archive")
    try await #require(model.actionEngine).setChosenTrash(archive.id, account.id)
    let list = try await select(model, account, "Archive")
    let id = try #require(list.messages.first?.id)
    fixture.recorder.clear()

    await model.delete([id])
    try #require(model.prompt == nil, "asked: \(String(describing: model.prompt))")
    #expect(fixture.recorder.commands == [.delete([id], confirmingRemoval: false)])
    await until { list.messages.isEmpty }
    await until { (try? mailbox(model, account, "Trash").totalCount) == 1 }
    await eventually { server.uids(in: "Trash").count == 1 && server.uids(in: "Archive").isEmpty }

    // In the marked Trash, it is asked about.
    let trash = try await select(model, account, "Trash")
    await model.delete(trash.messages.map(\.id))
    guard case .confirmRemoval(let confirmation) = model.prompt else {
      Issue.record("no confirmation: \(String(describing: model.prompt))")
      return
    }
    #expect(confirmation.inTrash == [id])
    model.cancelPrompt()
    #expect(model.actionFailure == nil)
    await model.stopSync()
  }

  // MARK: Moving

  @Test func aMoveOffersTheMessagesOwnAccountOnly() async throws {
    let fixture = try await synced(["imap.one.test", "imap.two.test"])
    let model = fixture.model
    let one = fixture.accounts[0]
    let two = fixture.accounts[1]
    let server = fixture.servers[0]
    let list = try await select(model, one, "Inbox")
    let id = list.messages[0].id

    let targets = model.moveTargets(for: [id])
    #expect(targets.map(\.account) == [one.id])
    let target = try #require(targets.first)
    #expect(target.accountName == one.displayName)
    // The account's mailboxes, without the one the message is in.
    #expect(target.mailboxes.map(\.name) == ["Archive", "Drafts", "Junk", "Sent", "Trash"])
    #expect(target.mailboxes.allSatisfy { $0.accountID == one.id })
    #expect(model.mailboxes[two.id]?.isEmpty == false)
    #expect(model.moveTargets(for: []).isEmpty)

    let archive = try mailbox(model, one, "Archive")
    model.selectMessage(id)
    await settled(model)
    fixture.recorder.clear()
    await model.move([id], to: archive)
    #expect(fixture.recorder.commands == [.move([id], [one.id: archive.id])])
    #expect(list.selectedIDs.isEmpty)
    await until { list.messages.count == 2 }
    await until { (try? mailbox(model, one, "Archive").totalCount) == 1 }
    await eventually { server.uids(in: "Archive").count == 1 }

    // A target of another account is refused by the engine, and nothing moves.
    let otherInbox = try mailbox(model, two, "Inbox")
    let next = list.messages[0].id
    await model.move([next], to: otherInbox)
    #expect(model.actionFailure?.hasPrefix("Moving could not be done.") == true)
    #expect(list.messages.count == 2)
    model.dismissActionFailure()
    #expect(model.actionFailure == nil)
    await model.stopSync()
  }

  // MARK: Reports

  @Test func anUndoneActionIsReportedOnceUntilDismissed() async throws {
    let fixture = try await synced()
    let model = fixture.model
    let server = fixture.servers[0]
    let account = fixture.accounts[0]
    let list = try await select(model, account, "Inbox")
    let id = list.messages[0].id
    server.failNext(
      .changeFlags, with: MailProviderError(.permanent, "refused", sessionEnded: false))

    await model.setFlagged(true, on: [id])
    await until { model.undoneActions.count == 1 }
    let item = try #require(model.undoneActions.first)
    #expect(item.messageID == id)
    #expect(item.accountID == account.id)
    #expect(item.subject == "Message 3")
    #expect(item.text == "Flag was undone: the server refused it.")
    // Undone in the list too.
    await until { flags(list, id)?.contains(.flagged) == false }

    // Further passes report it once, as it is.
    nextPeriodicSync()
    await until { (model.syncStatus.accounts[account.id]?.finishedPasses ?? 0) >= 2 }
    #expect(model.undoneActions == [item])

    await model.dismissUndoneActions([item.id])
    #expect(model.undoneActions.isEmpty)
    #expect(fixture.recorder.commands.last == .dismiss([item.id]))
    nextPeriodicSync()
    await until { (model.syncStatus.accounts[account.id]?.finishedPasses ?? 0) >= 3 }
    #expect(model.undoneActions.isEmpty)
    await model.stopSync()
  }

  @Test func anActionOnAMessageThatIsGoneIsReportedAndChangesNothing() async throws {
    let fixture = try await synced()
    let model = fixture.model
    let server = fixture.servers[0]
    let account = fixture.accounts[0]
    let list = try await select(model, account, "Inbox")
    let gone = try #require(list.messages.first { $0.header.subject == "Message 1" }).id

    server.remove(MessageUIDSet(uids: [1]), from: "INBOX")
    nextPeriodicSync()
    await until { list.messages.count == 2 }

    await model.setRead(true, on: [gone])
    #expect(
      model.actionFailure
        == "Marking as read could not be done: the message is no longer here (it was deleted "
        + "or moved meanwhile). Nothing was changed.")
    model.dismissActionFailure()
    await model.delete([gone])
    #expect(model.actionFailure?.hasPrefix("Deleting could not be done: the message") == true)
    #expect(model.prompt == nil)
    #expect(fixture.recorder.commands == [.setRead(true, [gone])])
    #expect(list.messages.count == 2)
    #expect(model.undoneActions.isEmpty)
    await model.stopSync()
  }

  // MARK: Status

  @Test func changesNotSentYetShowInTheAccountsStatus() async throws {
    let fixture = try await synced()
    let model = fixture.model
    let server = fixture.servers[0]
    let account = fixture.accounts[0]
    let list = try await select(model, account, "Inbox")
    #expect(model.syncSummary(of: account.id).pendingChanges == nil)
    server.failNext(
      .changeFlags, with: MailProviderError(.transient, "no answer", sessionEnded: true))

    await model.setFlagged(true, on: [list.messages[0].id])
    await until {
      model.syncSummary(of: account.id).pendingChanges == "1 change not sent yet; trying again soon"
    }
    #expect(model.syncSummary(of: account.id).pendingIssue != nil)
    let retry = try #require(model.syncStatus.accounts[account.id]?.operations.nextAttempt)
    servers.clock.advance(to: retry)
    await until { model.syncSummary(of: account.id).pendingChanges == nil }
    #expect(server.header(uid: 3, in: "INBOX")?.flags.contains(.flagged) == true)
    await model.stopSync()
  }
}
