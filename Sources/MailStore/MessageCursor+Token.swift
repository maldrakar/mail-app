import MailModel

extension MessageCursor {
  /// The cursor as a short opaque string, for callers that hand it to someone else and get it
  /// back later (the command-line client prints it so that a script can ask for the next page).
  ///
  /// Read it back with ``init(token:)``. The format belongs to the store: callers must not
  /// build or take apart tokens themselves.
  public var token: String { "\(receivedDate).\(id)" }

  /// Reads a cursor from a ``token``, or returns `nil` when the string is not one.
  public init?(token: String) {
    let parts = token.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 2, let receivedDate = Int64(parts[0]), let id = Int64(parts[1]),
      String(receivedDate) == parts[0], String(id) == parts[1]
    else { return nil }
    self.init(receivedDate: receivedDate, id: id)
  }

  /// The cursor just after `message`, a message read from the store: a page read after it
  /// starts with the message that follows `message` in the newest-first order, whatever was
  /// written since. (Such a page's `nextCursor`, when it ends at `message`, is this cursor.)
  public init(after message: Message) {
    self.init(receivedDate: Rows.millis(message.header.receivedDate), id: message.id.rawValue)
  }
}
