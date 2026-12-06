import Foundation
import MailContent
import MailEngine

/// What `show` writes of a message read through the engine (0021): its text, or its sanitised
/// HTML. The text is the sender's: it reaches a terminal only through
/// ``TextWidth/sanitizeLines(_:)``.
enum ReadableText {
  /// The message's text: its plain-text body, else the text of its sanitised HTML; `nil` when
  /// it has neither (only attachments, say).
  static func text(of message: OpenedMessage) -> String? {
    if let plain = message.content.plainText { return trimmed(plain) }
    if case .html(let html) = message.display { return HTMLText.text(from: html.html) }
    return nil
  }

  /// The message's sanitised HTML document; for a message without HTML, a document that holds
  /// its text (escaped), or an empty one.
  static func html(of message: OpenedMessage) -> String {
    switch message.display {
    case .html(let html): html.html
    case .plain(let text): HTMLText.document(text: text)
    case .empty: HTMLText.document(text: "")
    }
  }

  /// `text` without the blank lines and spaces at its end.
  static func trimmed(_ text: String) -> String {
    let scalars = text.unicodeScalars
    var end = scalars.endIndex
    while end > scalars.startIndex {
      let previous = scalars.index(before: end)
      guard [" ", "\n", "\t", "\r"].contains(scalars[previous]) else { break }
      end = previous
    }
    return String(scalars[..<end])
  }
}
