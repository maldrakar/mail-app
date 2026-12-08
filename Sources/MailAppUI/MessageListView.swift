#if canImport(SwiftUI)
  import MailAppModel
  import MailModel
  import MailTrace
  import SwiftUI

  /// The messages of a mailbox, newest first, a page at a time: reaching the end of the list
  /// reads the next page. Selecting one message reads it in the reading view (and marks it
  /// read); the actions apply to every selected message (context menu, Delete key).
  struct MessageListView: View {
    let model: AppModel
    let list: MessageList
    let title: String
    /// Marks `list.first_row` once for this list (the view is made anew for each mailbox).
    @State private var firstRow = FirstRowMark()

    var body: some View {
      content
        .navigationTitle(title)
    }

    @ViewBuilder private var content: some View {
      if let failure = list.failure {
        ContentUnavailableView {
          Label("The Messages Could Not Be Read", systemImage: "exclamationmark.triangle")
        } description: {
          Text(failure)
        } actions: {
          Button("Try Again") { list.retry() }
        }
      } else if list.isLoading {
        ProgressView()
      } else if list.messages.isEmpty {
        ContentUnavailableView(
          "No Messages", systemImage: "tray",
          description: Text("Messages appear here as they are synced."))
      } else {
        List(selection: Binding(get: { list.selectedIDs }, set: { model.selectMessages($0) })) {
          ForEach(list.messages) { message in
            MessageRow(message: message)
              .onAppear {
                firstRow.mark(on: model.tracer)
                if message.id == list.messages.last?.id { list.loadMore() }
              }
          }
          if list.hasMore {
            ProgressView()
              .controlSize(.small)
              .frame(maxWidth: .infinity)
              .onAppear { list.loadMore() }
          }
        }
        .contextMenu(forSelectionType: MessageID.self) { ids in
          MessageActionsMenu(model: model, ids: ids)
        }
        .onDeleteCommand {
          let ids = list.selectedMessages.map(\.id)
          Task { await model.delete(ids) }
        }
      }
    }
  }

  /// Whether a list's first row has appeared. A plain object, not observed: marking it changes
  /// nothing on screen.
  @MainActor private final class FirstRowMark {
    private var marked = false

    /// Marks `list.first_row` on `tracer` the first time it is called.
    func mark(on tracer: any Tracer) {
      guard !marked else { return }
      marked = true
      tracer.event(.listFirstRow)
    }
  }

  /// A message in the list: sender, subject, date, and whether it is unread or flagged.
  private struct MessageRow: View {
    let message: Message

    var body: some View {
      let unread = MessageList.isUnread(message)
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        Circle()
          .fill(unread ? Color.accentColor : Color.clear)
          .frame(width: 8, height: 8)
          .accessibilityLabel(unread ? "Unread" : "")
          .accessibilityHidden(!unread)
        VStack(alignment: .leading, spacing: 2) {
          HStack(alignment: .firstTextBaseline) {
            Text(MessageList.sender(of: message))
              .fontWeight(unread ? .semibold : .regular)
              .lineLimit(1)
            Spacer(minLength: 8)
            if MessageList.isFlagged(message) {
              Image(systemName: "flag.fill")
                .foregroundStyle(.orange)
                .accessibilityLabel("Flagged")
            }
            Text(message.header.receivedDate, format: Self.format(message.header.receivedDate))
              .font(.caption)
              .foregroundStyle(.secondary)
          }
          Text(MessageList.subject(of: message))
            .lineLimit(1)
            .foregroundStyle(.secondary)
        }
      }
      .padding(.vertical, 2)
    }

    /// The time for today's messages, the date for older ones.
    private static func format(_ date: Date) -> Date.FormatStyle {
      Calendar.current.isDateInToday(date)
        ? .dateTime.hour().minute() : .dateTime.day().month(.abbreviated).year()
    }
  }
#endif
