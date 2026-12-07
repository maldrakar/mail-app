#if canImport(SwiftUI)
  import Foundation
  import MailAppModel
  import MailModel
  import SwiftUI
  import UniformTypeIdentifiers

  /// Opening compose windows: each shows one ``ComposeModel`` of the app model, by its
  /// identifier. Several can be open at once.
  @MainActor
  enum Composing {
    /// The compose windows' scene identifier.
    static let windowID = "compose"

    /// Opens (or brings forward) the window of `composer`, if there is one.
    static func show(_ composer: ComposeModel?, with openWindow: OpenWindowAction) {
      guard let composer else { return }
      openWindow(id: windowID, value: composer.id)
    }

    /// Opens a window for a new message.
    static func newMessage(in model: AppModel, with openWindow: OpenWindowAction) {
      show(model.composeNewMessage(), with: openWindow)
    }

    /// Opens a window replying to `message` (with `all`, to everyone).
    static func reply(
      to message: MessageID?, all: Bool, in model: AppModel, with openWindow: OpenWindowAction
    ) {
      guard let message else { return }
      Task { show(await model.composeReply(to: message, all: all), with: openWindow) }
    }

    /// Opens a window forwarding `message`.
    static func forward(
      _ message: MessageID?, in model: AppModel, with openWindow: OpenWindowAction
    ) {
      guard let message else { return }
      Task { show(await model.composeForward(of: message), with: openWindow) }
    }

    /// Opens a stored draft, or brings forward the window that shows it.
    static func open(_ draft: DraftID, in model: AppModel, with openWindow: OpenWindowAction) {
      Task { show(await model.openDraft(draft), with: openWindow) }
    }
  }

  /// File > New Message (⌘N) and New Viewer Window (⌥⌘N), in place of the new-window item.
  /// New Message is disabled while it cannot work; the main window says why with the store's
  /// failure, or with the accounts (``MailAppModel/AppModel/newMessageUnavailableReason``).
  struct ComposeCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
      CommandGroup(replacing: .newItem) {
        Button("New Message") { Composing.newMessage(in: model, with: openWindow) }
          .keyboardShortcut("n", modifiers: .command)
          .disabled(model.newMessageUnavailableReason != nil)
          .help(model.newMessageUnavailableReason ?? "")
        Button("New Viewer Window") { openWindow(id: MailAppScene.mainWindowID) }
          .keyboardShortcut("n", modifiers: [.command, .option])
      }
    }
  }

  /// Reply (⌘R), Reply All (⇧⌘R) and Forward (⇧⌘F) for `message`, as menu items.
  struct ResponseMenuItems: View {
    let model: AppModel
    let message: MessageID?
    var shortcuts = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
      Button("Reply", systemImage: "arrowshape.turn.up.left") {
        Composing.reply(to: message, all: false, in: model, with: openWindow)
      }
      .keyboardShortcut(shortcuts ? KeyboardShortcut("r", modifiers: .command) : nil)
      .disabled(message == nil)
      Button("Reply All", systemImage: "arrowshape.turn.up.left.2") {
        Composing.reply(to: message, all: true, in: model, with: openWindow)
      }
      .keyboardShortcut(shortcuts ? KeyboardShortcut("r", modifiers: [.command, .shift]) : nil)
      .disabled(message == nil)
      Button("Forward", systemImage: "arrowshape.turn.up.right") {
        Composing.forward(message, in: model, with: openWindow)
      }
      .keyboardShortcut(shortcuts ? KeyboardShortcut("f", modifiers: [.command, .shift]) : nil)
      .disabled(message == nil)
    }
  }

  /// A compose window's root: the message it was opened for, kept while the window is open
  /// (the app model lets it go once it is sent, closed or discarded).
  struct ComposeWindowView: View {
    let model: AppModel
    @State private var composer: ComposeModel?

    init(model: AppModel, id: UUID?) {
      self.model = model
      _composer = State(initialValue: id.flatMap { model.composer($0) })
    }

    var body: some View {
      Group {
        if let composer {
          ComposeView(composer: composer)
        } else {
          // A window the system reopened: compose windows are not restored, their drafts are.
          ContentUnavailableView(
            "No Message", systemImage: "square.and.pencil",
            description: Text("Unsent messages are kept in their account’s Drafts."))
        }
      }
      .frame(minWidth: 520, minHeight: 360)
      // Not the app model: the Message menu's commands on the main window's selection must
      // not act from here (AppCommand). File > New Message uses the scene's model.
    }
  }

  /// A message being written: From, To, Cc, Bcc, Subject, attachments, plain text. Changes are
  /// saved as they are typed; closing the window keeps the draft.
  struct ComposeView: View {
    @Bindable var composer: ComposeModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var importing = false
    @State private var dropTargeted = false
    @State private var asksToDiscard = false

    var body: some View {
      VStack(spacing: 0) {
        header
          .padding(.horizontal, 14)
          .padding(.vertical, 10)
        notices
        if !composer.attachments.isEmpty || composer.attachmentsBeingAdded > 0 {
          ComposeAttachmentsView(composer: composer)
        }
        Divider()
        TextEditor(text: $composer.text)
          .font(.body)
          .scrollContentBackground(.hidden)
          .padding(8)
          .disabled(!composer.isEditable)
          .accessibilityLabel("Message")
      }
      .overlay {
        if dropTargeted {
          RoundedRectangle(cornerRadius: 6)
            .stroke(Color.accentColor, lineWidth: 3)
            .padding(2)
            .allowsHitTesting(false)
        }
      }
      .dropDestination(for: URL.self) { urls, _ in
        let files = urls.filter(\.isFileURL)
        attach(files)
        return !files.isEmpty
      } isTargeted: {
        dropTargeted = $0 && composer.isEditable
      }
      .navigationTitle(composer.title)
      .focusedSceneValue(\.composer, composer)
      .toolbar { toolbar }
      .fileImporter(
        isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true
      ) { result in
        if case .success(let urls) = result { attach(urls) }
      }
      .confirmationDialog(
        "Discard this message?", isPresented: $asksToDiscard, titleVisibility: .visible
      ) {
        Button("Discard", role: .destructive) { Task { await composer.discard() } }
        Button("Cancel", role: .cancel) {}
      } message: {
        Text("The draft and its attachments are deleted from this Mac.")
      }
      .onChange(of: composer.state) {
        if composer.state == .finished { dismiss() }
      }
      .onDisappear {
        // The window closed: keep the draft (a new message with nothing in it is not kept).
        // While it is being sent, sending goes on.
        // When the draft cannot be saved, the window opens again with the reason. A window
        // whose message is in the outbox closes without saving.
        guard composer.state == .editing || composer.state == .queued else { return }
        let composer = composer
        let openWindow = openWindow
        Task {
          if await !composer.close() { Composing.show(composer, with: openWindow) }
        }
      }
    }

    private var header: some View {
      Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 6) {
        GridRow {
          Text("From:").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
          from
        }
        ForEach(AddressField.allCases, id: \.self) { field in
          GridRow {
            Text("\(field.title):").foregroundStyle(.secondary)
            TextField(field.title, text: binding(field), prompt: Text(prompt(field)))
              .textFieldStyle(.plain)
              .labelsHidden()
              .disabled(!composer.isEditable)
              .accessibilityLabel(field.title)
          }
          if let problem = composer.problem(for: field) {
            GridRow {
              Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
              Text(problem).font(.caption).foregroundStyle(.red)
            }
          }
        }
        GridRow {
          Text("Subject:").foregroundStyle(.secondary)
          TextField("Subject", text: $composer.subject)
            .textFieldStyle(.plain)
            .labelsHidden()
            .disabled(!composer.isEditable)
            .accessibilityLabel("Subject")
        }
      }
    }

    /// A picker for a new message when there are several accounts; otherwise the account, with
    /// why it cannot change for a reply or forward (0026).
    @ViewBuilder private var from: some View {
      if let reason = composer.fixedAccountReason {
        VStack(alignment: .leading, spacing: 2) {
          Text(composer.account.map(Self.label) ?? "")
            .accessibilityLabel("From")
          if composer.accounts.count > 1 {
            Text(reason).font(.caption).foregroundStyle(.secondary)
          }
        }
        .help(reason)
      } else if composer.accounts.count > 1 {
        Picker("From", selection: fromBinding) {
          ForEach(composer.accounts) { account in
            Text(Self.label(account)).tag(account.id)
          }
        }
        .labelsHidden()
        .fixedSize()
        .disabled(!composer.canChangeAccount)
        .accessibilityLabel("From")
      } else {
        Text(composer.account.map(Self.label) ?? "")
          .accessibilityLabel("From")
      }
    }

    @ViewBuilder private var notices: some View {
      VStack(alignment: .leading, spacing: 6) {
        if let notice = composer.returnedNotice {
          Label(notice, systemImage: "arrow.uturn.backward.circle")
            .foregroundStyle(.orange)
        }
        if let queued = composer.queuedNotice {
          VStack(alignment: .leading, spacing: 4) {
            Label(queued, systemImage: "tray.and.arrow.up")
              .foregroundStyle(.orange)
            Button("Close") { Task { await composer.close() } }
          }
        }
        if let gone = composer.draftGoneNotice {
          VStack(alignment: .leading, spacing: 4) {
            Label(gone, systemImage: "exclamationmark.triangle")
              .foregroundStyle(.orange)
            HStack {
              Button("Keep as New Draft") { Task { await composer.keepAsNewDraft() } }
              Button("Close Without Saving", role: .destructive) {
                composer.closeWithoutSaving()
              }
            }
          }
        }
        if let failure = composer.failure {
          HStack(alignment: .firstTextBaseline) {
            Label(failure, systemImage: "exclamationmark.triangle")
              .foregroundStyle(.red)
            Spacer()
            Button("Dismiss", systemImage: "xmark") { composer.dismissFailure() }
              .labelStyle(.iconOnly)
              .buttonStyle(.borderless)
          }
        } else if let failure = composer.saveFailure {
          Label(failure, systemImage: "exclamationmark.triangle")
            .foregroundStyle(.red)
        }
        if composer.state == .sending {
          HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("Sending…").foregroundStyle(.secondary)
          }
        } else if composer.isChangingAccount {
          HStack(spacing: 6) {
            ProgressView().controlSize(.small)
            Text("Moving the message to the other account…").foregroundStyle(.secondary)
          }
        }
      }
      .font(.callout)
      .lineLimit(4)
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding(.horizontal, 14)
      .padding(.bottom, 6)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
      ToolbarItemGroup(placement: .primaryAction) {
        Button("Attach Files", systemImage: "paperclip") { importing = true }
          .help("Attach files; you can also drop them on the window")
          .disabled(!composer.isEditable)
        Button("Discard", systemImage: "trash") { asksToDiscard = true }
          .help("Delete this message")
          .disabled(composer.state != .editing)
        Button("Send", systemImage: "paperplane") { Task { await composer.send() } }
          .help("Send (⇧⌘D, in the Message menu)")
          .disabled(!composer.canSend)
      }
    }

    private var fromBinding: Binding<AccountID> {
      Binding(
        get: { composer.accountID },
        set: { account in Task { await composer.changeAccount(to: account) } })
    }

    private func binding(_ field: AddressField) -> Binding<String> {
      switch field {
      case .to: $composer.to
      case .cc: $composer.cc
      case .bcc: $composer.bcc
      }
    }

    private func prompt(_ field: AddressField) -> String {
      field == .bcc ? "Hidden from the other recipients" : ""
    }

    /// Attaches files chosen or dropped; files from outside the sandbox are read under their
    /// security scope until they are copied.
    private func attach(_ urls: [URL]) {
      guard composer.isEditable, !urls.isEmpty else { return }
      let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
      Task {
        await composer.addAttachments(urls)
        for url in scoped { url.stopAccessingSecurityScopedResource() }
      }
    }

    static func label(_ account: Account) -> String {
      account.displayName == account.emailAddress
        ? account.emailAddress : "\(account.displayName) <\(account.emailAddress)>"
    }
  }

  /// The message's attachments, each with its size and a button that removes it.
  private struct ComposeAttachmentsView: View {
    let composer: ComposeModel

    var body: some View {
      ScrollView(.horizontal) {
        HStack(spacing: 8) {
          ForEach(composer.attachments) { attachment in
            HStack(spacing: 4) {
              Image(systemName: "doc").accessibilityHidden(true)
              Text(attachment.name).lineLimit(1)
              Text(ComposeModel.size(of: attachment)).foregroundStyle(.secondary)
              Button("Remove \(attachment.name)", systemImage: "xmark.circle.fill") {
                Task { await composer.removeAttachment(attachment.id) }
              }
              .labelStyle(.iconOnly)
              .buttonStyle(.borderless)
              .disabled(!composer.isEditable)
            }
            .font(.callout)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.quaternary, in: Capsule())
          }
          if composer.attachmentsBeingAdded > 0 {
            ProgressView().controlSize(.small)
              .accessibilityLabel("Attaching files")
          }
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
      }
    }
  }
#endif
