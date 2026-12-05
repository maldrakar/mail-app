#if canImport(SwiftUI)
  import MailAppModel
  import MailContent
  import MailModel
  import SwiftUI

  /// The messages of a mailbox, newest first, a page at a time: reaching the end of the list
  /// reads the next page. Selecting a message reads it in the reading view (`select`).
  struct MessageListView: View {
    let list: MessageList
    let title: String
    let select: @MainActor @Sendable (MessageID?) -> Void
    /// Decodes the charsets the built-in tables lack in the stored headers.
    var additionalCharsets: (any CharsetDecoder)?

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
        List(selection: Binding(get: { list.selection }, set: { select($0) })) {
          ForEach(list.messages) { message in
            MessageRow(message: message, additionalCharsets: additionalCharsets)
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
    let additionalCharsets: (any CharsetDecoder)?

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
            Text(MessageList.sender(of: message, additionalCharsets: additionalCharsets))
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
          Text(MessageList.subject(of: message, additionalCharsets: additionalCharsets))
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
