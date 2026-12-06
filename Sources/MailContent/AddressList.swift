import MailModel

/// Reads an address-list header (From, To, Cc, ...) leniently, in one pass.
///
/// Handles display names (quoted or not, with encoded-words), `<angle>` addresses, the old
/// `address (Name)` form, comments, and groups (`team: a@x, b@y;`, whose members are listed in
/// place of the group, as for the IMAP envelope). An entry with no address is dropped.
///
/// An address is given without white space, except white space inside a quoted string, and
/// without the quotes and backslashes of its quoted strings: `"john doe"@example.com` is
/// `john doe@example.com`, `"a\"b"@example.com` is `a"b@example.com`.
enum AddressList {
  static func parse(_ raw: [UInt8], additional: (any CharsetDecoder)?) -> [EmailAddress] {
    let bytes = HeaderText.unfold(raw)
    var result: [EmailAddress] = []
    var phrase: [UInt8] = []
    /// For each byte of `phrase`, whether it came from inside a quoted string.
    var phraseQuoted: [Bool] = []
    var angle: [UInt8]?
    /// For each byte of `angle`, whether it came from inside a quoted string.
    var angleQuoted: [Bool] = []
    var comment: [UInt8] = []
    var inAngle = false
    var index = 0

    func finish() {
      defer {
        phrase.removeAll()
        phraseQuoted.removeAll()
        angle = nil
        angleQuoted.removeAll()
        comment.removeAll()
        inAngle = false
      }
      if let angle {
        let address = addressText(angle, quoted: angleQuoted)
        guard !address.isEmpty else { return }
        let name = HeaderText.decode(phrase, additional: additional).trimmingASCIIWhitespace()
        result.append(EmailAddress(name: name.isEmpty ? nil : name, address: address))
      } else {
        // Without angle brackets the entry is the address itself: words with space between
        // them are a name without an address. Space inside a quoted string separates no
        // words when an `@` outside quotes makes it a local part (`"john doe"@example.com`).
        let hasAt = zip(phrase, phraseQuoted).contains { $0 == ASCII.at && !$1 }
        let quoted = hasAt ? phraseQuoted : Array(repeating: false, count: phrase.count)
        guard wordCount(phrase, quoted: quoted) == 1 else { return }
        let address = addressText(phrase, quoted: phraseQuoted)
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
        if inAngle {
          angle?.append(contentsOf: quoted)
          angleQuoted.append(contentsOf: repeatElement(true, count: quoted.count))
        } else {
          phrase.append(contentsOf: quoted)
          phraseQuoted.append(contentsOf: repeatElement(true, count: quoted.count))
        }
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
        if !inAngle {
          phrase.append(ASCII.space)
          phraseQuoted.append(false)
        }
        continue
      case ASCII.lessThan where !inAngle:
        inAngle = true
        angle = []
        angleQuoted = []
      case ASCII.greaterThan where inAngle:
        inAngle = false
      case ASCII.comma where !inAngle, ASCII.semicolon where !inAngle:
        finish()
      case ASCII.colon where !inAngle && angle == nil:
        // A group's name: its members follow.
        phrase.removeAll()
        phraseQuoted.removeAll()
        comment.removeAll()
      default:
        if inAngle {
          angle?.append(byte)
          angleQuoted.append(false)
        } else if angle == nil {
          phrase.append(byte)
          phraseQuoted.append(false)
        }
      }
      index += 1
    }
    finish()
    return result
  }

  /// The number of words in `bytes`, separated by white space that is not quoted.
  private static func wordCount(_ bytes: [UInt8], quoted: [Bool]) -> Int {
    var count = 0
    var inWord = false
    for (byte, isQuoted) in zip(bytes, quoted) {
      if ASCII.isWhitespace(byte) && !isQuoted {
        inWord = false
      } else if !inWord {
        inWord = true
        count += 1
      }
    }
    return count
  }

  /// An address without white space outside quoted strings, and without an obsolete source
  /// route (`@a,@b:`).
  private static func addressText(_ bytes: [UInt8], quoted: [Bool]) -> String {
    var cleaned: [UInt8] = []
    cleaned.reserveCapacity(bytes.count)
    for (byte, isQuoted) in zip(bytes, quoted) where isQuoted || !ASCII.isWhitespace(byte) {
      cleaned.append(byte)
    }
    if cleaned.first == ASCII.at, let colon = cleaned.firstIndex(of: ASCII.colon) {
      cleaned.removeSubrange(...colon)
    }
    return HeaderText.plainText(cleaned)
  }
}
