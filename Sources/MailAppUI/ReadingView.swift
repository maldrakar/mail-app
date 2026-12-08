#if canImport(SwiftUI) && canImport(WebKit) && canImport(AppKit)
  import AppKit
  import MailAppModel
  import MailModel
  import MailTrace
  import SwiftUI
  import WebKit

  /// The reading view: the selected message's headers, the "remote images blocked" notice with
  /// its buttons, and its attachments, all native views above the web view that shows the
  /// message's document, so the message cannot draw over them or pass for them (it is confined
  /// to the web view's frame).
  struct ReadingView: View {
    let reader: MessageReader
    /// For the actions on the message shown (the header's context menu).
    let model: AppModel
    @State private var ruleLists: MailWebView.RuleLists?
    @State private var ruleListFailure: String?

    var body: some View {
      content
        .task {
          guard ruleLists == nil else { return }
          // `rules.compile`: 0 compiled, 1 failed.
          let tracer = model.tracer
          let compiling = tracer.begin(.rulesCompile)
          do {
            ruleLists = try await MailWebView.compileRuleLists()
            tracer.end(compiling, value: 0)
          } catch {
            ruleListFailure = String(describing: error)
            tracer.end(compiling, value: 1)
          }
        }
    }

    @ViewBuilder private var content: some View {
      switch reader.state {
      case .empty:
        ContentUnavailableView(
          "No Message Selected", systemImage: "envelope",
          description: Text("Select a message to read it."))
      case .loading(_, let progress):
        VStack(spacing: 8) {
          ProgressView()
          if let progress {
            Text(MessageReader.progressText(progress))
              .font(.callout)
              .foregroundStyle(.secondary)
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      case .failed(_, let failure):
        ContentUnavailableView {
          Label("The Message Could Not Be Read", systemImage: "exclamationmark.triangle")
        } description: {
          Text(failure.message)
        } actions: {
          Button("Try Again") { reader.retry() }
        }
      case .loaded(let message):
        LoadedMessageView(
          reader: reader, model: model, message: message, ruleLists: ruleLists,
          ruleListFailure: ruleListFailure)
      }
    }

  }

  /// A message that was read: native chrome above its web view.
  private struct LoadedMessageView: View {
    let reader: MessageReader
    let model: AppModel
    let message: ReadingMessage
    let ruleLists: MailWebView.RuleLists?
    let ruleListFailure: String?

    var body: some View {
      VStack(spacing: 0) {
        VStack(alignment: .leading, spacing: 10) {
          HeaderView(message: message)
            // The message's own area keeps the web view's menu (copy and speech only).
            .contextMenu {
              ResponseMenuItems(model: model, message: message.id)
              Divider()
              MessageActionsMenu(model: model, ids: [message.id])
            }
          RemoteImagesNotice(reader: reader, message: message)
          if let failure = reader.settingFailure {
            Text(failure).font(.callout).foregroundStyle(.red).lineLimit(3)
          }
          ForEach(message.problems, id: \.self) { problem in
            Label(problem, systemImage: "info.circle")
              .font(.callout)
              .foregroundStyle(.secondary)
              .lineLimit(3)
          }
          if !message.attachments.isEmpty {
            AttachmentsView(reader: reader, attachments: message.attachments) {
              // Shown by the main window, over any selection (MainView).
              reader.attachmentFailed($0)
            }
          }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
        Divider()
        // The chrome above is bounded (each text has a line limit, the attachments list
        // scrolls), so the message always keeps room of its own.
        document.frame(minHeight: 160)
      }
    }

    @ViewBuilder private var document: some View {
      if let failure = ruleListFailure {
        ContentUnavailableView(
          "The Message Cannot Be Shown", systemImage: "exclamationmark.triangle",
          description: Text("It is not shown, to keep it from loading anything: \(failure).")
        )
        // No web view loads the document: its `message.open` ends here, once per document.
        .task(id: message.documentIdentity) {
          if message.document != nil { reader.documentNotShown(message.id) }
        }
      } else if let text = message.document {
        if let ruleLists {
          MessageWebView(
            message: message, document: text, ruleLists: ruleLists, tracer: model.tracer,
            openExternally: { NSWorkspace.shared.open($0) },
            loaded: { [reader, id = message.id] shown in
              if shown { reader.rendered(id) } else { reader.documentNotShown(id) }
            }
          )
          // A new web view, with its rule list fixed before it loads, for each message and
          // each remote-image choice: the reader counts on it (DocumentIdentity).
          .id(message.documentIdentity)
        } else {
          ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      } else {
        ContentUnavailableView(
          "No Text", systemImage: "doc", description: Text("This message has no text to show."))
      }
    }
  }

  /// Subject, sender, recipients and date.
  private struct HeaderView: View {
    let message: ReadingMessage

    var body: some View {
      VStack(alignment: .leading, spacing: 4) {
        Text(message.subject)
          .font(.title3.weight(.semibold))
          .lineLimit(3)
          .truncationMode(.tail)
          .textSelection(.enabled)
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 2) {
          row("From", message.from)
          row("To", message.to)
          row("Cc", message.cc)
          GridRow {
            Text("Date").foregroundStyle(.secondary)
            Text(message.date, format: .dateTime.day().month().year().hour().minute())
          }
        }
        .font(.callout)
      }
    }

    @ViewBuilder private func row(_ title: String, _ values: [String]) -> some View {
      if !values.isEmpty {
        GridRow {
          Text(title).foregroundStyle(.secondary)
          Text(values.joined(separator: ", "))
            .lineLimit(3)
            .textSelection(.enabled)
        }
      }
    }
  }

  /// Says that remote images were blocked and why loading them matters (0009), with the
  /// buttons to load them once or always from this sender; or, for an opted-in sender, that
  /// they load and how to stop it.
  private struct RemoteImagesNotice: View {
    let reader: MessageReader
    let message: ReadingMessage

    var body: some View {
      if message.imagesBlocked {
        VStack(alignment: .leading, spacing: 6) {
          Label(blockedTitle, systemImage: "photo.badge.exclamationmark")
            .font(.callout.weight(.semibold))
          Text(ReadingMessage.remoteImagesWarning)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          HStack {
            Button("Load Images Once") { reader.loadRemoteImagesOnce() }
            if let sender = message.sender {
              Button {
                Task { await reader.alwaysLoadRemoteImages() }
              } label: {
                Text("Always Load Images from \(sender.address)")
                  .lineLimit(1)
                  .truncationMode(.middle)
              }
              .help("Always load remote images from \(sender.address)")
            }
          }
          .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.yellow.opacity(0.15), in: .rect(cornerRadius: 6))
      } else if message.offersSenderOptOut, let sender = message.sender {
        HStack {
          Label(
            "Remote images from \(sender.address) load automatically.",
            systemImage: "photo"
          )
          .font(.callout)
          .foregroundStyle(.secondary)
          .lineLimit(2)
          .truncationMode(.middle)
          Button("Stop Loading Them") { Task { await reader.stopLoadingRemoteImages() } }
            .controlSize(.small)
            .fixedSize()
        }
      }
    }

    private var blockedTitle: String {
      message.blockedRemoteImages == 1
        ? "1 remote image was blocked."
        : "\(message.blockedRemoteImages) remote images were blocked."
    }
  }

  /// The attachments, each with its size and buttons to open and save it.
  private struct AttachmentsView: View {
    let reader: MessageReader
    let attachments: [AttachmentItem]
    let failed: (AttachmentFailure) -> Void

    var body: some View {
      VStack(alignment: .leading, spacing: 4) {
        Text(attachments.count == 1 ? "1 Attachment" : "\(attachments.count) Attachments")
          .font(.callout.weight(.semibold))
        if attachments.count > 3 {
          // A message may carry any number of attachments: the list scrolls in a bounded height.
          ScrollView { list }.frame(maxHeight: 110)
        } else {
          list
        }
      }
    }

    private var list: some View {
      VStack(alignment: .leading, spacing: 4) {
        ForEach(attachments) { item in
          HStack(spacing: 8) {
            Image(systemName: "paperclip").foregroundStyle(.secondary)
            Text(item.name).lineLimit(1).truncationMode(.middle)
            Text(MessageReader.byteCount(Int64(item.size)))
              .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Button("Open") { run { try await AttachmentOpening.open(item, reader: reader) } }
              .disabled(!item.opensInDefaultApp || !AttachmentOpening.opens(item.name))
              .help(
                item.opensInDefaultApp && AttachmentOpening.opens(item.name)
                  ? "Open a copy in its default app"
                  : "This kind of file can run programs or change settings, so it is not opened; "
                    + "save it instead.")
            Button("Save…") { run { _ = try await AttachmentOpening.save(item, reader: reader) } }
          }
          .font(.callout)
          .controlSize(.small)
        }
      }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
      Task {
        do {
          try await action()
        } catch let failure as AttachmentFailure {
          failed(failure)
        } catch {
          failed(AttachmentFailure(String(describing: error)))
        }
      }
    }
  }
#endif
