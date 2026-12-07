/// The app's menu commands, and which of them act for which focused window.
///
/// The rule keeps a compose window's keys away from the main window's selection: in a compose
/// window, ⌘⌫ deletes text and ⇧⌘U or ⌘R mean nothing to the message shown in the main
/// window, so none of the commands on that message is live there (the Message menu shows them
/// disabled, without their key equivalents). The same holds while a sheet, dialog or alert is
/// up over the main window: ⌘⌫ in the add-account sheet's password field deletes text, not
/// the selected message. New Message is live everywhere; Send only in a compose window.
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
    /// The main window with a sheet, dialog or alert over it (adding an account, its settings,
    /// a question), which takes the keys.
    case mainWithSheet
    /// A compose window.
    case compose
    /// No window of the app (all closed, or another app's).
    case none

    /// The window the Message menu acts for, from what the focused scene publishes: a compose
    /// window's message, the main window's model, and whether the main window shows a sheet,
    /// dialog or alert (``AppModel/presentsOverMainWindow`` or a sheet of its own).
    public static func focused(composing: Bool, mainWindow: Bool, sheetOverMain: Bool) -> Self {
      if composing { return .compose }
      guard mainWindow else { return .none }
      return sheetOverMain ? .mainWithSheet : .main
    }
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

extension AppModel {
  /// Whether the main window shows one of the model's questions or failures over its content:
  /// a delete's question or its Trash choice, why an action was not done, a question about a
  /// message that may have been sent, the removal of an account, or why a compose window, a
  /// removal or an attachment's opening or saving failed. The Message menu's commands on the
  /// selection are not live meanwhile (``AppCommand/Window/mainWithSheet``); the main window
  /// adds the sheets it holds itself.
  public var presentsOverMainWindow: Bool {
    prompt != nil || actionFailure != nil || accountPrompt != nil || composeFailure != nil
      || accountFailure != nil || reader.attachmentFailure != nil
      || outboxes.values.contains { $0.prompt != nil }
  }
}
