#if canImport(SwiftUI)
  import MailAppModel
  import MailModel
  import MailStore
  import SwiftUI

  extension FocusedValues {
    /// The model of the focused main window, for the menu commands. Only the main window
    /// publishes it: the commands on its selection must never act from a compose window.
    @Entry var mailAppModel: AppModel?
    /// Whether the focused main window shows a sheet, dialog or alert, whose fields take the
    /// keys: the commands on its selection are then not live (``AppCommand``).
    @Entry var mainWindowHasSheet: Bool?
    /// The message of the focused compose window, for Send.
    @Entry var composer: ComposeModel?
  }

  /// The Message menu. In the main window: replies to the message shown (Reply ⌘R, Reply All
  /// ⇧⌘R, Forward ⇧⌘F) and the actions on the selected messages, with the usual shortcuts
  /// (Mark as Read or Unread ⇧⌘U, Flag or Unflag ⇧⌘L, Delete ⌘⌫). In a compose window: Send
  /// (⇧⌘D), the others disabled and without their keys (``AppCommand``), so that ⌘⌫ there
  /// deletes text, not the message shown in the main window; the same while the main window
  /// shows a sheet, dialog or alert.
  struct MessageCommands: Commands {
    @FocusedValue(\.mailAppModel) private var model
    @FocusedValue(\.mainWindowHasSheet) private var mainWindowHasSheet
    @FocusedValue(\.composer) private var composer

    private var window: AppCommand.Window {
      .focused(
        composing: composer != nil, mainWindow: model != nil,
        sheetOverMain: mainWindowHasSheet == true)
    }

    var body: some Commands {
      CommandMenu("Message") {
        if AppCommand.send.isLive(in: window), let composer {
          Button("Send", systemImage: "paperplane") { Task { await composer.send() } }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(!composer.canSend)
          Divider()
        }
        if AppCommand.reply.isLive(in: window), let model {
          ResponseMenuItems(model: model, message: model.reader.messageID, shortcuts: true)
          Divider()
          MessageActionsMenu(
            model: model, ids: model.messageList?.selectedIDs ?? [], shortcuts: true)
        } else {
          Group {
            Button("Reply", systemImage: "arrowshape.turn.up.left") {}
            Button("Reply All", systemImage: "arrowshape.turn.up.left.2") {}
            Button("Forward", systemImage: "arrowshape.turn.up.right") {}
          }
          .disabled(true)
          Divider()
          MessageActionsMenu.Placeholder()
        }
      }
    }
  }

  /// The actions on messages, as menu items: in the Message menu, in the list's context menu
  /// and in the reading view's. Each acts on `ids` (the selection, or the message clicked).
  /// None reaches the network itself: each changes the store, and sync sends it (0020).
  struct MessageActionsMenu: View {
    let model: AppModel
    let ids: Set<MessageID>
    var shortcuts = false

    var body: some View {
      let marksRead = model.readActionMarksRead(ids)
      let flags = model.flagActionFlags(ids)
      Button(
        marksRead ? "Mark as Read" : "Mark as Unread",
        systemImage: marksRead ? "envelope.open" : "envelope.badge"
      ) {
        run { await model.setRead(marksRead, on: ordered) }
      }
      .keyboardShortcut(shortcuts ? KeyboardShortcut("u", modifiers: [.command, .shift]) : nil)
      .disabled(ids.isEmpty)
      Button(flags ? "Flag" : "Unflag", systemImage: flags ? "flag" : "flag.slash") {
        run { await model.setFlagged(flags, on: ordered) }
      }
      .keyboardShortcut(shortcuts ? KeyboardShortcut("l", modifiers: [.command, .shift]) : nil)
      .disabled(ids.isEmpty)
      Divider()
      MoveMenu(model: model, ids: ids, ordered: ordered)
      Divider()
      Button("Delete", systemImage: "trash", role: .destructive) {
        run { await model.delete(ordered) }
      }
      .keyboardShortcut(shortcuts ? KeyboardShortcut(.delete, modifiers: .command) : nil)
      .disabled(ids.isEmpty)
    }

    /// `ids` in the list's order (the ones not loaded last).
    private var ordered: [MessageID] {
      let loaded = model.messageList?.messages.map(\.id).filter(ids.contains) ?? []
      return loaded + ids.subtracting(loaded).sorted { $0.rawValue < $1.rawValue }
    }

    private func run(_ action: @escaping @MainActor () async -> Void) {
      Task { await action() }
    }

    /// The Message menu while no main window is focused: every item disabled, and without its
    /// key equivalent, so the keys go to the focused window (a compose window's text).
    struct Placeholder: View {
      var body: some View {
        Group {
          Button("Mark as Read", systemImage: "envelope.open") {}
          Button("Flag", systemImage: "flag") {}
          Divider()
          Menu("Move To", systemImage: "folder") {}
          Divider()
          Button("Delete", systemImage: "trash") {}
        }
        .disabled(true)
      }
    }
  }

  /// "Move To", with the mailboxes of the messages' account. A move never crosses accounts
  /// (0011): a selection of several accounts' messages would need a target for each, which
  /// this menu does not ask for, so it is disabled then.
  struct MoveMenu: View {
    let model: AppModel
    let ids: Set<MessageID>
    let ordered: [MessageID]

    var body: some View {
      let targets = model.moveTargets(for: ids)
      Menu("Move To", systemImage: "folder") {
        if targets.count == 1, let only = targets.first {
          ForEach(only.mailboxes) { item in
            Button(String(repeating: "    ", count: item.depth) + item.name) {
              let ids = ordered
              Task { await model.move(ids, to: item) }
            }
          }
        }
      }
      .disabled(targets.count != 1 || targets.first?.mailboxes.isEmpty != false)
    }
  }

  /// The actions on the selection, in the window's toolbar above the reading view.
  struct MessageToolbar: ToolbarContent {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some ToolbarContent {
      let ids = model.messageList?.selectedIDs ?? []
      let marksRead = model.readActionMarksRead(ids)
      let flags = model.flagActionFlags(ids)
      let ordered = model.messageList?.selectedMessages.map(\.id) ?? []
      let shown = model.reader.messageID
      ToolbarItemGroup {
        Button("Reply", systemImage: "arrowshape.turn.up.left") {
          Composing.reply(to: shown, all: false, in: model, with: openWindow)
        }
        .help("Reply to the sender (⌘R)")
        .disabled(shown == nil)
        Button("Reply All", systemImage: "arrowshape.turn.up.left.2") {
          Composing.reply(to: shown, all: true, in: model, with: openWindow)
        }
        .help("Reply to everyone (⇧⌘R)")
        .disabled(shown == nil)
        Button("Forward", systemImage: "arrowshape.turn.up.right") {
          Composing.forward(shown, in: model, with: openWindow)
        }
        .help("Forward with its attachments (⇧⌘F)")
        .disabled(shown == nil)
      }
      ToolbarItemGroup {
        Button(
          marksRead ? "Mark as Read" : "Mark as Unread",
          systemImage: marksRead ? "envelope.open" : "envelope.badge"
        ) {
          Task { await model.setRead(marksRead, on: ordered) }
        }
        .help(marksRead ? "Mark as read (⇧⌘U)" : "Mark as unread (⇧⌘U)")
        .disabled(ordered.isEmpty)
        Button(flags ? "Flag" : "Unflag", systemImage: flags ? "flag" : "flag.slash") {
          Task { await model.setFlagged(flags, on: ordered) }
        }
        .help(flags ? "Flag (⇧⌘L)" : "Unflag (⇧⌘L)")
        .disabled(ordered.isEmpty)
        MoveMenu(model: model, ids: ids, ordered: ordered)
          .help("Move to another mailbox of the account")
        Button("Delete", systemImage: "trash") {
          Task { await model.delete(ordered) }
        }
        .help("Move to the Trash; in the Trash, delete permanently (⌘⌫)")
        .disabled(ordered.isEmpty)
      }
    }
  }

  /// The questions a delete asks (0020), and why an action could not be done.
  struct ActionPrompts: ViewModifier {
    let model: AppModel

    func body(content: Content) -> some View {
      content
        .confirmationDialog(
          removal?.title ?? "", isPresented: removalShown, titleVisibility: .visible,
          presenting: removal
        ) { confirmation in
          Button("Delete Permanently", role: .destructive) {
            Task { await model.confirmRemoval(confirmation) }
          }
          Button("Cancel", role: .cancel) { model.cancelPrompt() }
        } message: { confirmation in
          Text(confirmation.message)
        }
        .sheet(item: trashChoice) { choice in
          TrashChoiceView(model: model, choice: choice)
        }
        .alert("The Action Was Not Done", isPresented: failureShown) {
          Button("OK") { model.dismissActionFailure() }
        } message: {
          Text(model.actionFailure ?? "")
        }
    }

    private var removal: RemovalConfirmation? {
      if case .confirmRemoval(let confirmation) = model.prompt { confirmation } else { nil }
    }

    private var removalShown: Binding<Bool> {
      Binding(
        get: { removal != nil },
        set: { if !$0, removal != nil { model.cancelPrompt() } })
    }

    private var trashChoice: Binding<TrashChoiceItem?> {
      Binding(
        get: {
          if case .chooseTrash(let choice) = model.prompt {
            TrashChoiceItem(choice: choice)
          } else {
            nil
          }
        },
        set: { if $0 == nil, case .chooseTrash = model.prompt { model.cancelPrompt() } })
    }

    private var failureShown: Binding<Bool> {
      Binding(
        get: { model.actionFailure != nil },
        set: { if !$0 { model.dismissActionFailure() } })
    }
  }

  /// A Trash choice as a sheet's item.
  struct TrashChoiceItem: Identifiable {
    let choice: TrashChoice
    var id: AccountID { choice.account }
  }

  /// Asks for the Trash of an account whose server marks none, for a delete to go on; or,
  /// instead, to delete that account's messages permanently, which the removal confirmation
  /// then asks about.
  private struct TrashChoiceView: View {
    let model: AppModel
    let choice: TrashChoiceItem
    @State private var selected: MailboxID?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
      VStack(alignment: .leading, spacing: 12) {
        Text("Choose a Trash for \(choice.choice.accountName)")
          .font(.headline)
        Text(choice.choice.message)
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
        Picker("Trash", selection: $selected) {
          Text("Choose a mailbox").tag(MailboxID?.none)
          ForEach(choice.choice.mailboxes) { item in
            Text(String(repeating: "    ", count: item.depth) + item.name)
              .tag(MailboxID?.some(item.id))
          }
        }
        HStack {
          // Not the default: it asks to confirm removing the account's messages for good.
          Button("Delete Permanently…", role: .destructive) {
            let choice = choice.choice
            Task { await model.chooseRemovalForGood(for: choice) }
            dismiss()
          }
          Spacer()
          Button("Cancel", role: .cancel) {
            model.cancelPrompt()
            dismiss()
          }
          .keyboardShortcut(.cancelAction)
          Button("Use as Trash and Delete") {
            guard let selected else { return }
            let choice = choice.choice
            Task { await model.chooseTrash(selected, for: choice) }
            dismiss()
          }
          .keyboardShortcut(.defaultAction)
          .disabled(selected == nil)
        }
      }
      .padding(20)
      .frame(width: 420)
      .onAppear { selected = choice.choice.suggested }
    }
  }

  /// The user's actions that were undone, each once, with its message and why, until the
  /// user dismisses them (0020).
  struct UndoneActionsBanner: View {
    let model: AppModel

    var body: some View {
      if !model.undoneActions.isEmpty {
        VStack(alignment: .leading, spacing: 6) {
          HStack {
            Label(
              model.undoneActions.count == 1
                ? "A Change Was Undone" : "\(model.undoneActions.count) Changes Were Undone",
              systemImage: "arrow.uturn.backward.circle"
            )
            .font(.headline)
            Spacer()
            if model.undoneActions.count > 1 {
              Button("Dismiss All") {
                let ids = model.undoneActions.map(\.id)
                Task { await model.dismissUndoneActions(ids) }
              }
              .controlSize(.small)
            }
          }
          ScrollView {
            VStack(alignment: .leading, spacing: 6) {
              ForEach(model.undoneActions) { item in
                HStack(alignment: .firstTextBaseline) {
                  VStack(alignment: .leading, spacing: 1) {
                    Text(item.text).font(.callout)
                    Text("\(item.subject) · \(item.sender)")
                      .font(.caption)
                      .foregroundStyle(.secondary)
                  }
                  .lineLimit(2)
                  Spacer(minLength: 8)
                  Button("Dismiss") {
                    Task { await model.dismissUndoneActions([item.id]) }
                  }
                  .controlSize(.small)
                }
              }
            }
          }
          .frame(maxHeight: 130)
          .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
      }
    }
  }
#endif
