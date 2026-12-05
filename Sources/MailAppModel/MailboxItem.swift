import MailModel

/// A mailbox as the sidebar shows it, under its account: its name, its level in the hierarchy
/// and its message counts.
public struct MailboxItem: Identifiable, Hashable, Sendable {
  /// The stored mailbox.
  public var mailbox: Mailbox
  /// The name to show: the last part of the path, "Inbox" for the inbox.
  public var name: String
  /// How deep in the hierarchy the mailbox is: 0 at the top.
  public var depth: Int
  /// The number of stored messages without the seen flag.
  public var unreadCount: Int
  /// The number of stored messages.
  public var totalCount: Int

  /// The mailbox's identifier (unique across accounts).
  public var id: MailboxID { mailbox.id }
  /// The account the mailbox belongs to.
  public var accountID: AccountID { mailbox.accountID }
  /// The mailbox's role.
  public var role: MailboxRole { mailbox.role }

  /// The items of one account's mailboxes, from the store's summaries (ordered by path): the
  /// inbox and the mailboxes inside it first, then the others in the order of their paths.
  public static func items(_ summaries: [MailboxSummary]) -> [MailboxItem] {
    let items = summaries.map(MailboxItem.init)
    let inbox = items.filter(\.isInboxOrInside)
    return inbox + items.filter { !$0.isInboxOrInside }
  }

  init(_ summary: MailboxSummary) {
    mailbox = summary.mailbox
    unreadCount = summary.unreadCount
    totalCount = summary.totalCount
    let parts = Self.parts(of: summary.mailbox)
    depth = max(parts.count - 1, 0)
    let last = parts.last ?? summary.mailbox.path
    name = depth == 0 && Self.isInbox(summary.mailbox) ? "Inbox" : last
  }

  private var isInboxOrInside: Bool {
    Self.isInbox(mailbox) || Self.parts(of: mailbox).first?.uppercased() == "INBOX"
  }

  private static func isInbox(_ mailbox: Mailbox) -> Bool {
    mailbox.role == .inbox || mailbox.path.uppercased() == "INBOX"
  }

  private static func parts(of mailbox: Mailbox) -> [String] {
    guard let delimiter = mailbox.delimiter, !delimiter.isEmpty else { return [mailbox.path] }
    return mailbox.path.split(separator: delimiter, omittingEmptySubsequences: true).map(
      String.init)
  }
}
