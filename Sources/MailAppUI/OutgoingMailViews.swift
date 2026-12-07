#if canImport(SwiftUI)
  import MailAppModel
  import MailEngine
  import MailModel
  import SwiftUI

  /// An account's drafts, newest change first; opening one opens its compose window.
  struct DraftsListView: View {
    let model: AppModel
    let account: AccountID
    @State private var selection: Set<DraftID> = []
    @Environment(\.openWindow) private var openWindow

    var body: some View {
      let drafts = (model.drafts[account] ?? []).sorted { $0.updatedAt > $1.updatedAt }
      if drafts.isEmpty {
        ContentUnavailableView(
          "No Drafts", systemImage: "doc.text",
          description: Text("Messages you write are kept here until you send them."))
      } else {
        List(drafts, selection: $selection) { draft in
          DraftRow(draft: draft)
        }
        .contextMenu(forSelectionType: DraftID.self) { ids in
          Button("Open") { open(ids) }
        } primaryAction: { ids in
          open(ids)
        }
        .navigationTitle("Drafts")
      }
    }

    private func open(_ ids: Set<DraftID>) {
      for id in ids.sorted() { Composing.open(id, in: model, with: openWindow) }
    }
  }

  /// A draft in a list: subject, recipients, when it last changed, and whether it came back
  /// unsent.
  private struct DraftRow: View {
    let draft: Draft

    var body: some View {
      VStack(alignment: .leading, spacing: 2) {
        HStack {
          Text(subject).fontWeight(.semibold).lineLimit(1)
          Spacer()
          Text(draft.updatedAt, format: .dateTime.day().month().hour().minute())
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Text(recipients).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        if draft.returned != nil {
          Label("Came back unsent", systemImage: "arrow.uturn.backward.circle")
            .font(.caption)
            .foregroundStyle(.orange)
        }
      }
      .padding(.vertical, 2)
    }

    private var subject: String {
      let subject = draft.content.subject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return subject.isEmpty ? "(No Subject)" : subject
    }

    private var recipients: String {
      let all = draft.content.to + draft.content.cc + draft.content.bcc
      return all.isEmpty ? "No recipients" : "To: " + AddressText.text(all)
    }
  }

  /// An account's outbox: the messages waiting to be sent with their last error and what can
  /// be done with them, the hold on its sending, the messages that came back unsent, and the
  /// Sent copies kept on this Mac.
  struct OutboxView: View {
    let model: AppModel
    let outbox: OutboxModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
      List {
        if let notice = outbox.holdNotice {
          Section {
            VStack(alignment: .leading, spacing: 6) {
              Label(notice, systemImage: "pause.circle")
                .foregroundStyle(.orange)
              Button("Try Again") { Task { await outbox.retrySending() } }
                .disabled(outbox.actionsUnderWay > 0)
            }
          }
        }
        if let failure = outbox.failure {
          Section {
            HStack(alignment: .firstTextBaseline) {
              Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
              Spacer()
              Button("Dismiss", systemImage: "xmark") { outbox.dismissFailure() }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
            }
          }
        }
        Section("Waiting to Be Sent") {
          if outbox.items.isEmpty {
            Text("Nothing is waiting to be sent.").foregroundStyle(.secondary)
          }
          ForEach(outbox.items) { item in
            OutboxRow(item: item, outbox: outbox)
          }
        }
        if !outbox.returnedDrafts.isEmpty {
          Section("Came Back Unsent") {
            ForEach(outbox.returnedDrafts) { draft in
              HStack {
                DraftRow(draft: draft)
                Button("Open") { Composing.open(draft.id, in: model, with: openWindow) }
              }
            }
          }
        }
        if !outbox.keptCopies.isEmpty {
          Section("Sent Copies Kept on This Mac") {
            ForEach(outbox.keptCopies) { copy in
              KeptCopyRow(copy: copy, outbox: outbox)
            }
          }
        }
      }
      .navigationTitle("Outbox")
    }
  }

  /// A message of the outbox, with what can be done with it.
  private struct OutboxRow: View {
    let item: OutboxItem
    let outbox: OutboxModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
      VStack(alignment: .leading, spacing: 3) {
        Text(item.subject).fontWeight(.semibold).lineLimit(1)
        Text(item.recipients).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        Text(item.status)
          .font(.callout)
          .foregroundStyle(item.needsAnswer ? Color.orange : Color.secondary)
        if let error = item.lastError {
          Text(error).font(.caption).foregroundStyle(.secondary).lineLimit(4)
        }
        if let sentCopy = item.sentCopy {
          Text(sentCopy).font(.caption).foregroundStyle(.secondary).lineLimit(4)
        }
        if !item.actions.isEmpty {
          HStack {
            ForEach(item.actions, id: \.self) { action in
              Button(action.title, role: action == .discard ? .destructive : nil) {
                Task { await outbox.perform(action, on: item.id) }
              }
            }
          }
          .controlSize(.small)
          .disabled(outbox.actionsUnderWay > 0)
        }
      }
      .padding(.vertical, 2)
    }
  }

  /// A Sent copy the server does not hold, with Save Again and Discard.
  private struct KeptCopyRow: View {
    let copy: KeptSentCopy
    let outbox: OutboxModel

    var body: some View {
      VStack(alignment: .leading, spacing: 3) {
        Text(subject).fontWeight(.semibold).lineLimit(1)
        Text(reason).font(.callout).foregroundStyle(.secondary)
        if let answer = copy.serverAnswer {
          Text("The server said: \(answer)").font(.caption).foregroundStyle(.secondary)
            .lineLimit(3)
        }
        HStack {
          Button("Save Again") { Task { await outbox.retry(copy.id) } }
          Button("Discard Copy", role: .destructive) { Task { await outbox.discard(copy.id) } }
        }
        .controlSize(.small)
        .disabled(outbox.actionsUnderWay > 0)
      }
      .padding(.vertical, 2)
    }

    private var subject: String {
      let subject = copy.subject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return subject.isEmpty ? "(No Subject)" : subject
    }

    private var reason: String {
      let sent = copy.sentAt.formatted(date: .abbreviated, time: .shortened)
      return switch copy.reason {
      case .refused: "Sent \(sent); the server refused its copy for the Sent mailbox."
      case .failed: "Sent \(sent); its copy could not be saved in the Sent mailbox."
      case .sentMailboxGone: "Sent \(sent); the Sent mailbox it was kept in is gone."
      }
    }
  }

  /// The questions about outgoing mail, whichever view is shown: a message that may have been
  /// sent, removing an account (naming the unsent mail it would discard), and why a compose
  /// window could not be opened or an account removed. A compose window opened elsewhere (a
  /// message taken back from the outbox) is shown too.
  struct OutgoingPrompts: ViewModifier {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
      let pending = model.accounts.lazy.compactMap { model.outboxes[$0.id] }
        .compactMap { outbox in outbox.prompt.map { (outbox, $0) } }.first
      content
        .alert(
          pending?.1.title ?? "", isPresented: promptShown(pending), presenting: pending
        ) { outbox, prompt in
          ForEach(prompt.choices, id: \.self) { action in
            Button(action.title, role: action == .discard ? .destructive : nil) {
              Task { await outbox.perform(action, on: prompt.id) }
            }
          }
          Button("Decide Later", role: .cancel) { outbox.postpone(prompt.id) }
        } message: { _, prompt in
          Text(prompt.message)
        }
        .confirmationDialog(
          model.accountPrompt?.title ?? "", isPresented: accountPromptShown,
          titleVisibility: .visible, presenting: model.accountPrompt
        ) { prompt in
          Button(prompt.confirmTitle, role: .destructive) {
            Task { await model.confirmAccountRemoval(prompt) }
          }
          Button("Cancel", role: .cancel) { model.cancelAccountPrompt() }
        } message: { prompt in
          Text(prompt.message)
        }
        .alert(
          "The Message Could Not Be Opened", isPresented: shown(model.composeFailure),
          presenting: model.composeFailure
        ) { _ in
          Button("OK") { model.dismissComposeFailure() }
        } message: {
          Text($0)
        }
        .alert(
          "The Account Could Not Be Removed", isPresented: shown(model.accountFailure),
          presenting: model.accountFailure
        ) { _ in
          Button("OK") { model.dismissAccountFailure() }
        } message: {
          Text($0)
        }
        .onChange(of: Set(model.composers.keys)) { old, new in
          for id in new.subtracting(old) { openWindow(id: Composing.windowID, value: id) }
        }
    }

    /// Dismissing the question by other means puts it off.
    private func promptShown(_ pending: (OutboxModel, OutboxPrompt)?) -> Binding<Bool> {
      Binding(
        get: { pending != nil },
        set: { shown in
          if !shown, let (outbox, prompt) = pending { outbox.postpone(prompt.id) }
        })
    }

    private var accountPromptShown: Binding<Bool> {
      Binding(
        get: { model.accountPrompt != nil },
        set: { if !$0 { model.cancelAccountPrompt() } })
    }

    private func shown(_ text: String?) -> Binding<Bool> {
      Binding(get: { text != nil }, set: { _ in })
    }
  }

  /// An account's settings: its outgoing server, where its sent mail is kept, and removing it.
  struct AccountSettingsView: View {
    let model: AppModel
    let account: Account
    @State private var form: OutgoingServerForm
    @State private var submitting: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss

    init(model: AppModel, account: Account) {
      self.model = model
      self.account = account
      _form = State(initialValue: model.makeOutgoingServerForm(for: account))
    }

    var body: some View {
      VStack(spacing: 0) {
        Form {
          Section {
            LabeledContent("Address", value: account.emailAddress)
            LabeledContent("Receiving", value: AppModel.serverLabel(account))
          }
          Section {
            OutgoingFieldsView(fields: $form.fields, asksForPassword: false)
            Picker("Password", selection: $form.passwordChoice) {
              ForEach(OutgoingServerForm.PasswordChoice.allCases, id: \.self) { choice in
                Text(choice.title).tag(choice)
              }
            }
            if form.passwordChoice == .separate {
              SecureField("Sending password", text: $form.fields.password)
            }
            ForEach(form.visibleProblems, id: \.self) { problem in
              Text(problem.message).foregroundStyle(.red)
            }
            outgoingStatus
            Button("Check and Save") {
              submitting = Task { await form.submit() }
            }
            .disabled(!form.canSubmit)
          } header: {
            Text("Outgoing Server")
          } footer: {
            Text("Saving signs in to the server once; nothing is sent.")
              .foregroundStyle(.secondary)
          }
          .disabled(form.state == .checking)
          if let outbox = model.outboxes[account.id] {
            SentSettingsSection(outbox: outbox)
          }
          Section {
            Button("Remove Account…", role: .destructive) {
              let id = account.id
              dismiss()
              Task { await model.requestRemoval(of: id) }
            }
          }
        }
        .formStyle(.grouped)
        HStack {
          Spacer()
          Button("Done") {
            submitting?.cancel()
            dismiss()
          }
          .keyboardShortcut(.defaultAction)
        }
        .padding()
      }
      .frame(width: 500, height: 620)
    }

    @ViewBuilder private var outgoingStatus: some View {
      switch form.state {
      case .editing:
        LabeledContent("Now", value: AppModel.outgoingServerLabel(account))
      case .checking:
        HStack(spacing: 6) {
          ProgressView().controlSize(.small)
          Text("Signing in…").foregroundStyle(.secondary)
        }
      case .failed(let failure):
        Text(failure.message).foregroundStyle(.red)
      case .saved:
        Label("Saved", systemImage: "checkmark.circle").foregroundStyle(.green)
      }
    }
  }

  /// The outgoing server's details: server, encryption, port, user name and, in the
  /// add-account flow, a password of its own.
  struct OutgoingFieldsView: View {
    @Binding var fields: OutgoingServerFields
    /// Whether a separate password can be entered here.
    let asksForPassword: Bool

    var body: some View {
      TextField("SMTP server", text: $fields.host, prompt: Text("smtp.example.com"))
      Picker("Encryption", selection: $fields.security) {
        Text("TLS").tag(ConnectionSecurity.tls)
        Text("STARTTLS").tag(ConnectionSecurity.startTLS)
        Text("None (local servers only)").tag(ConnectionSecurity.none)
      }
      TextField("Port", value: $fields.port, format: .number.grouping(.never))
      TextField(
        "User name", text: $fields.username, prompt: Text("Same as for receiving"))
      if asksForPassword {
        Toggle("Use a different password for sending", isOn: $fields.usesSeparatePassword)
        if fields.usesSeparatePassword {
          SecureField("Sending password", text: $fields.password)
        }
      }
    }
  }

  /// Where an account's sent mail is kept: its Sent mailbox, who files the copy, and the
  /// largest message its outgoing server takes.
  private struct SentSettingsSection: View {
    let outbox: OutboxModel

    var body: some View {
      Section {
        if outbox.serverMarksSentMailbox {
          LabeledContent("Sent mailbox", value: name(of: outbox.settings?.markedMailbox))
        } else {
          Picker("Sent mailbox", selection: mailbox) {
            Text("None").tag(MailboxID?.none)
            ForEach(outbox.mailboxes) { item in
              Text(String(repeating: "    ", count: item.depth) + item.name)
                .tag(MailboxID?.some(item.id))
            }
          }
        }
        Picker("Sent copies", selection: copyMode) {
          ForEach(Self.modes, id: \.self) { mode in
            Text(OutboxModel.title(of: mode)).tag(mode)
          }
        }
        if let limit = outbox.settings?.outgoingSizeLimit {
          LabeledContent(
            "Largest message the server takes", value: MessageReader.byteCount(limit))
        }
      } header: {
        Text("Sent Mail")
      } footer: {
        if outbox.settings?.copyMode == nil, outbox.effectiveCopyMode != nil {
          Text("The provider’s default now: \(OutboxModel.title(of: outbox.effectiveCopyMode)).")
            .foregroundStyle(.secondary)
        } else if outbox.serverMarksSentMailbox {
          Text("The server names its Sent mailbox.").foregroundStyle(.secondary)
        }
      }
      .disabled(outbox.actionsUnderWay > 0)
    }

    private static let modes: [SentCopyMode?] = [nil, .append, .providerFiles, .some(.none)]

    private var mailbox: Binding<MailboxID?> {
      Binding(
        get: { outbox.settings?.chosenMailbox },
        set: { id in Task { await outbox.setSentMailbox(id) } })
    }

    private var copyMode: Binding<SentCopyMode?> {
      Binding(
        get: { outbox.settings?.copyMode },
        set: { mode in Task { await outbox.setCopyMode(mode) } })
    }

    private func name(of id: MailboxID?) -> String {
      outbox.mailboxes.first { $0.id == id }?.name ?? "Sent"
    }
  }
#endif
