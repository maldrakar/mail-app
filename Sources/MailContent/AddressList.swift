import MailModel

/// Reads an address-list header (From, To, Cc, ...) leniently, in one pass.
///
/// Handles display names (quoted or not, with encoded-words), `<angle>` addresses, the old
/// `address (Name)` form, comments, and groups (`team: a@x, b@y;`, whose members are listed in
/// place of the group, as for the IMAP envelope). An entry with no address is dropped.
enum AddressList {
  static func parse(_ raw: [UInt8], additional: (any CharsetDecoder)?) -> [EmailAddress] {
    let bytes = HeaderText.unfold(raw)
    var result: [EmailAddress] = []
    var phrase: [UInt8] = []
    var angle: [UInt8]?
    var comment: [UInt8] = []
    var inAngle = false
    var index = 0

    func finish() {
      defer {
        phrase.removeAll()
        angle = nil
        comment.removeAll()
        inAngle = false
      }
      if let angle {
        let address = addressText(angle)
        guard !address.isEmpty else { return }
        let name = HeaderText.decode(phrase, additional: additional).trimmingASCIIWhitespace()
        result.append(EmailAddress(name: name.isEmpty ? nil : name, address: address))
      } else {
        // Without angle brackets the entry is the address itself: words with space between
        // them are a name without an address.
        let words = phrase.split(whereSeparator: ASCII.isWhitespace)
        guard words.count == 1 else { return }
        let address = addressText(phrase)
        guard !address.isEmpty else { return }
        let name = HeaderText.decode(comment, additional: additional).trimmingASCIIWhitespace()
        result.append(EmailAddress(name: name.isEmpty ? nil : name, address: address))
      }
    }

    while index < bytes.count {
      let byte = bytes[index]
      switch byte {
      case ASCII.quote:
        var reader = Reader(bytes: bytes, index: index)
        let quoted = reader.readQuoted()
        if inAngle { angle?.append(contentsOf: quoted) } else { phrase.append(contentsOf: quoted) }
        index = reader.index
        continue
      case ASCII.openParenthesis:
        // A comment, nested; its text may name the address in the old form.
        var depth = 0
        var text: [UInt8] = []
        while index < bytes.count {
          let current = bytes[index]
          if current == ASCII.openParenthesis {
            depth += 1
            if depth > 1 { text.append(current) }
          } else if current == ASCII.closeParenthesis {
            depth -= 1
            if depth == 0 {
              index += 1
              break
            }
            text.append(current)
          } else if current == ASCII.backslash, index + 1 < bytes.count {
            index += 1
            text.append(bytes[index])
          } else {
            text.append(current)
          }
          index += 1
        }
        if comment.isEmpty { comment = text }
        if !inAngle { phrase.append(ASCII.space) }
        continue
      case ASCII.lessThan where !inAngle:
        inAngle = true
        angle = []
      case ASCII.greaterThan where inAngle:
        inAngle = false
      case ASCII.comma where !inAngle, ASCII.semicolon where !inAngle:
        finish()
      case ASCII.colon where !inAngle && angle == nil:
        // A group's name: its members follow.
        phrase.removeAll()
        comment.removeAll()
      default:
        if inAngle { angle?.append(byte) } else if angle == nil { phrase.append(byte) }
      }
      index += 1
    }
    finish()
    return result
  }

  /// An address without white space, and without an obsolete source route (`@a,@b:`).
  private static func addressText(_ bytes: [UInt8]) -> String {
    var cleaned = bytes.filter { !ASCII.isWhitespace($0) }
    if cleaned.first == ASCII.at, let colon = cleaned.firstIndex(of: ASCII.colon) {
      cleaned.removeSubrange(...colon)
    }
    return HeaderText.plainText(cleaned)
  }
}
