#if canImport(SwiftUI)
  import MailAppModel
  import MailModel
  import SwiftUI

  /// The messages of a mailbox, newest first, a page at a time: reaching the end of the list
  /// reads the next page.
  struct MessageListView: View {
    @Bindable var list: MessageList
    let title: String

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
        List(selection: $list.selection) {
          ForEach(list.messages) { message in
            MessageRow(message: message)
              .onAppear {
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
      }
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

  /// Where a message will be read: reading comes with a later version of the app.
  struct MessagePlaceholderView: View {
    let list: MessageList?

    var body: some View {
      if let message = selectedMessage {
        ContentUnavailableView {
          Label(MessageList.subject(of: message), systemImage: "envelope.open")
        } description: {
          Text(
            "From \(MessageList.sender(of: message)). Reading messages comes in a later version "
              + "of the app.")
        }
      } else {
        ContentUnavailableView(
          "No Message Selected", systemImage: "envelope",
          description: Text("Reading messages comes in a later version of the app."))
      }
    }

    private var selectedMessage: Message? {
      guard let list, let id = list.selection else { return nil }
      return list.messages.first { $0.id == id }
    }
  }
#endif
