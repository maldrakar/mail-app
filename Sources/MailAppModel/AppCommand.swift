/// The app's menu commands, and which of them act for which focused window.
///
/// The rule keeps a compose window's keys away from the main window's selection: in a compose
/// window, ⌘⌫ deletes text and ⇧⌘U or ⌘R mean nothing to the message shown in the main
/// window, so none of the commands on that message is live there (the Message menu shows them
/// disabled, without their key equivalents). New Message is live everywhere; Send only in a
/// compose window.
public enum AppCommand: Hashable, Sendable, CaseIterable {
  /// File > New Message (⌘N).
  case newMessage
  /// Reply to the message shown (⌘R).
  case reply
  /// Reply to everyone (⇧⌘R).
  case replyAll
  /// Forward the message shown (⇧⌘F).
  case forward
  /// Mark the selection as read or unread (⇧⌘U).
  case markRead
  /// Flag or unflag the selection (⇧⌘L).
  case flag
  /// Move the selection to another mailbox.
  case move
  /// Delete the selection (⌘⌫).
  case delete
  /// Send the message being written (⇧⌘D).
  case send

  /// The kind of window that has the focus.
  public enum Window: Hashable, Sendable {
    /// The main window: accounts, mailboxes, messages.
    case main
    /// A compose window.
    case compose
    /// No window of the app (all closed, or another app's).
    case none
  }

  /// Whether `self` is live while `window` has the focus: it has its key equivalent and acts
  /// (when what it acts on allows it, such as a selection).
  public func isLive(in window: Window) -> Bool {
    switch self {
    case .newMessage: true
    case .send: window == .compose
    case .reply, .replyAll, .forward, .markRead, .flag, .move, .delete: window == .main
    }
  }

  /// The commands live while `window` has the focus.
  public static func live(in window: Window) -> Set<AppCommand> {
    Set(allCases.filter { $0.isLive(in: window) })
  }
}
