import Foundation
import MailModel
import MailStore

/// A question the app asks the user before a delete goes on (0020).
public enum ActionPrompt: Hashable, Sendable, Identifiable {
  /// Some of the messages to delete are in their account's Trash, where deleting removes them
  /// for good: nothing is deleted until the user confirms (``AppModel/confirmRemoval(_:)``).
  case confirmRemoval(RemovalConfirmation)
  /// An account of the messages to delete has no Trash (its server marks none, and the user
  /// chose none): the user chooses one of its mailboxes (``AppModel/chooseTrash(_:for:)``), and
  /// the delete goes on.
  case chooseTrash(TrashChoice)

  public var id: String {
    switch self {
    case .confirmRemoval(let confirmation): "removal-\(confirmation.messages.map(\.rawValue))"
    case .chooseTrash(let choice): "trash-\(choice.account.rawValue)"
    }
  }
}

/// The confirmation a delete needs when messages of it are in their account's Trash.
public struct RemovalConfirmation: Hashable, Sendable {
  /// Every message of the delete.
  public let messages: [MessageID]
  /// The messages in their account's Trash: removed for good once confirmed.
  public let inTrash: [MessageID]

  /// How many messages move to the Trash.
  public var movingToTrash: Int { messages.count - inTrash.count }

  /// "Delete 2 Messages Permanently?"
  public var title: String {
    inTrash.count == 1
      ? "Delete 1 Message Permanently?" : "Delete \(inTrash.count) Messages Permanently?"
  }

  /// What happens to which messages.
  public var message: String {
    var text: String
    if movingToTrash == 0 {
      text =
        inTrash.count == 1
        ? "This message is in the Trash." : "These \(inTrash.count) messages are in the Trash."
    } else {
      text =
        "\(inTrash.count) of the \(messages.count) selected messages "
        + (inTrash.count == 1 ? "is" : "are") + " in the Trash."
    }
    text +=
      inTrash.count == 1
      ? " Deleting it there removes it for good, on the server too. This cannot be undone."
      : " Deleting them there removes them for good, on the server too. This cannot be undone."
    if movingToTrash > 0 {
      text +=
        movingToTrash == 1
        ? " The other message moves to the Trash."
        : " The other \(movingToTrash) move to the Trash."
    }
    return text
  }
}

/// The choice of a Trash a delete needs for an account without one.
public struct TrashChoice: Hashable, Sendable {
  /// The account without a Trash.
  public let account: AccountID
  /// The account's name, as the sidebar shows it.
  public let accountName: String
  /// The mailboxes the user may choose from: the account's, without its inbox.
  public let mailboxes: [MailboxItem]
  /// A mailbox whose name suggests a Trash ("Trash", "Deleted Items", "Bin"), if one has.
  public let suggested: MailboxID?
  /// Every message of the delete.
  let messages: [MessageID]

  /// What the user is asked.
  public var message: String {
    "The server of \(accountName) marks no mailbox as its Trash. Choose the mailbox that "
      + "deleted messages of this account go to; it stays this account's Trash until that "
      + "mailbox is gone from the server."
  }

  init(account: AccountID, accountName: String, mailboxes: [MailboxItem], messages: [MessageID]) {
    self.account = account
    self.accountName = accountName
    let candidates = mailboxes.filter { $0.role != .inbox }
    self.mailboxes = candidates
    self.messages = messages
    let names = ["trash", "deleted items", "deleted messages", "deleted", "bin"]
    suggested =
      names.lazy.compactMap { name in
        candidates.first { $0.name.lowercased() == name }?.id
      }.first
  }
}

/// The mailboxes a move of messages of one account may go to.
public struct MoveTargets: Hashable, Sendable, Identifiable {
  /// The account of the messages.
  public let account: AccountID
  /// The account's name, as the sidebar shows it.
  public let accountName: String
  /// The account's mailboxes, in the sidebar's order, without the one every message of the
  /// account is in.
  public let mailboxes: [MailboxItem]

  public var id: AccountID { account }
}

/// A user action that was undone, as the app reports it (0020): what it was, on which message,
/// and why.
public struct UndoneActionItem: Identifiable, Hashable, Sendable {
  /// The report's entry.
  public let id: UndoneActionID
  /// The account of the message.
  public let accountID: AccountID
  /// The message (its row may be gone).
  public let messageID: MessageID
  /// The message's subject, cleaned and bounded as the list shows it.
  public let subject: String
  /// Who sent the message, as the list shows it.
  public let sender: String
  /// What the user had done: "Mark as Read", "Move to Archive".
  public let action: String
  /// Why it was undone, as a sentence part: "the server refused it".
  public let reason: String

  /// "Mark as Read was undone: the server refused it."
  public var text: String { "\(action) was undone: \(reason)." }

  init(_ undone: UndoneAction) {
    id = undone.id
    accountID = undone.accountID
    messageID = undone.messageID
    let subject = ReadingMessage.bounded(ReadingMessage.displayText(undone.subject ?? ""))
    self.subject = subject.isEmpty ? "(no subject)" : subject
    if let first = undone.from.first {
      let name = ReadingMessage.bounded(ReadingMessage.displayText(first.name ?? ""), to: 200)
      let address = ReadingMessage.bounded(ReadingMessage.displayText(first.address), to: 400)
      sender = !name.isEmpty ? name : address.isEmpty ? "(no sender)" : address
    } else {
      sender = "(no sender)"
    }
    action = Self.describe(undone.action)
    reason = Self.describe(undone.reason)
  }

  private static func describe(_ action: UndoneAction.Action) -> String {
    switch action {
    case .setFlag(let flag, let set) where flag == .seen:
      set ? "Mark as Read" : "Mark as Unread"
    case .setFlag(let flag, let set) where flag == .flagged:
      set ? "Flag" : "Unflag"
    case .setFlag(_, let set):
      set ? "Setting a flag" : "Clearing a flag"
    case .move(let path):
      "Move to \(ReadingMessage.bounded(ReadingMessage.displayText(path), to: 200))"
    case .remove:
      "Delete Permanently"
    }
  }

  private static func describe(_ reason: UndoReason) -> String {
    switch reason {
    case .refused: "the server refused it"
    case .failed: "it could not be sent to the server"
    case .messageGone: "the message is no longer on the server"
    case .mailboxGone: "the message's mailbox is no longer on the server"
    case .mailboxReset: "the message's mailbox was reset on the server"
    case .targetMailboxGone: "the mailbox it was moving to is no longer on the server"
    }
  }
}
