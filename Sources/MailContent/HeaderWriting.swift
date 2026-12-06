import Foundation
import MailModel

/// One header field being written, `Name: value`, folded as it is built (RFC 5322 2.2.3): a
/// line break goes only before white space that is already in the value, so unfolding gives
/// the value back; lines keep to ``preferredLength`` where a fold allows it and never pass
/// ``maximumLength`` bytes (checked by ``finished()``).
struct HeaderFieldWriter {
  /// The length a line keeps to where it can (RFC 5322 2.1.1), without its CRLF.
  static let preferredLength = 78
  /// The length no line may pass (RFC 5322 2.1.1), in bytes, without its CRLF.
  static let maximumLength = 998

  /// The field's name, for errors.
  let name: String
  private(set) var bytes: [UInt8]
  /// The length of the current line so far, in bytes.
  private(set) var column: Int
  private var longest: Int
  /// Whether a word follows the field name, so that a fold may come before the next one (never
  /// right after the name).
  private(set) var hasWord = false

  init(_ name: String) {
    self.name = name
    bytes = Array(name.utf8) + [ASCII.colon]
    column = bytes.count
    longest = column
  }

  /// Appends `word`, which is never broken, after the white space `leading`. A fold goes
  /// before `leading` when `fold` says so or, when it is `nil`, when the word would pass the
  /// preferred length; only before white space, and never right after the field name.
  mutating func append(_ word: [UInt8], leading: [UInt8] = [ASCII.space], fold: Bool? = nil) {
    let wanted = fold ?? (column + leading.count + word.count > Self.preferredLength)
    if wanted, !leading.isEmpty, hasWord {
      bytes.append(ASCII.cr)
      bytes.append(ASCII.lf)
      column = 0
    }
    bytes.append(contentsOf: leading)
    bytes.append(contentsOf: word)
    column += leading.count + word.count
    longest = max(longest, column)
    hasWord = true
  }

  /// The field with its final CRLF.
  func finished() throws -> [UInt8] {
    guard longest <= Self.maximumLength else { throw MessageWriterError.headerTooLong(field: name) }
    return bytes + [ASCII.cr, ASCII.lf]
  }

  // MARK: Text

  /// Unstructured text (a subject, RFC 5322 3.2.5): as it is when ``HeaderValue/isPlain(_:)``,
  /// else all of it as encoded-words.
  mutating func appendText(_ text: String) {
    guard !text.isEmpty else { return }
    guard HeaderValue.isPlain(text) else {
      appendEncodedWords(text)
      return
    }
    for (index, word) in HeaderValue.words(text).enumerated() {
      append(word.text, leading: index == 0 ? [ASCII.space] : word.space)
    }
  }

  /// A display name (an RFC 5322 phrase): atoms when every word is one, else a quoted string
  /// (which may fold at its spaces, RFC 5322 3.2.4), and encoded-words when the name is not
  /// ``HeaderValue/isPlain(_:)``.
  mutating func appendPhrase(_ name: String) {
    guard HeaderValue.isPlain(name) else {
      appendEncodedWords(name)
      return
    }
    let words = HeaderValue.words(name)
    let atoms = words.allSatisfy { $0.text.allSatisfy(HeaderValue.isAtext) }
    for (index, word) in words.enumerated() {
      var text = atoms ? word.text : HeaderValue.escaped(word.text)
      if !atoms, index == 0 { text.insert(ASCII.quote, at: 0) }
      if !atoms, index == words.count - 1 { text.append(ASCII.quote) }
      append(text, leading: index == 0 ? [ASCII.space] : word.space)
    }
  }

  /// Addresses separated by commas, each with its display name when it has one.
  mutating func appendAddresses(_ addresses: [CheckedAddress]) {
    for (index, address) in addresses.enumerated() {
      let comma: [UInt8] = index < addresses.count - 1 ? [ASCII.comma] : []
      if let name = address.name {
        appendPhrase(name)
        append([ASCII.lessThan] + address.bytes + [ASCII.greaterThan] + comma)
      } else {
        append(address.bytes + comma)
      }
    }
  }

  // MARK: Encoded-words

  /// `text` as RFC 2047 encoded-words in UTF-8, each preceded by a space (where a fold may go):
  /// Q or B, whichever is shorter for the whole text; no word over 75 characters, sized to the
  /// room left on its line; never splitting a character (a grapheme cluster, or a Unicode
  /// scalar of one too long for a word) between words. A decoder drops the white space between
  /// adjacent encoded-words, so the spaces of `text` are encoded inside the words.
  ///
  /// `prefix` is glued before the first word and `suffix` after the last (a parameter's
  /// `name="` and `"`).
  mutating func appendEncodedWords(_ text: String, prefix: [UInt8] = [], suffix: [UInt8] = []) {
    typealias Words = EncodedWords
    let bytes = Array(text.utf8)
    var remainingBytes = bytes.count
    var remainingQ = Words.qCost(bytes)
    let encoding: Words.Encoding =
      remainingQ <= Words.bCost(remainingBytes) ? .q : .base64
    let pieces = Words.pieces(text, encoding)
    func cost(_ count: Int, _ q: Int) -> Int {
      encoding == .base64 ? Words.bCost(count) : q
    }
    var index = 0
    while index < pieces.count {
      let fixed = 1 + (index == 0 ? prefix.count : 0) + Words.overhead + suffix.count
      var room = min(Words.maximumPayload, Self.preferredLength - column - fixed)
      let next = cost(pieces[index].count, Words.qCost(pieces[index]))
      let remaining = cost(remainingBytes, remainingQ)
      // A new line when the next piece does not fit, or when the rest does not fit and only a
      // short word would.
      var fold = false
      if hasWord, room < next || (room < remaining && room < Words.maximumPayload / 3) {
        fold = true
        room = min(Words.maximumPayload, Self.preferredLength - fixed)
      }
      room = max(room, next)
      var count = 0
      var q = 0
      var end = index
      while end < pieces.count {
        let nextCount = count + pieces[end].count
        let nextQ = q + Words.qCost(pieces[end])
        if end > index, cost(nextCount, nextQ) > room { break }
        count = nextCount
        q = nextQ
        end += 1
      }
      var token = index == 0 ? prefix : []
      token += Words.word(Array(pieces[index..<end].joined()), encoding)
      if end == pieces.count { token += suffix }
      append(token, leading: [ASCII.space], fold: fold)
      remainingBytes -= count
      remainingQ -= q
      index = end
    }
  }
}

/// RFC 2047 encoded-words in UTF-8.
enum EncodedWords {
  enum Encoding {
    case base64
    case q
  }

  /// The longest encoded-word (RFC 2047 2).
  static let maximumLength = 75
  /// `=?UTF-8?B?` and `?=`.
  static let overhead = 12
  /// The most encoded text one word holds.
  static let maximumPayload = maximumLength - overhead
  /// A grapheme cluster whose encoding is longer than this is split between its scalars.
  static let largestPiece = 40

  /// The UTF-8 bytes of each character of `text`; a character whose `encoding` is too long to
  /// share a word goes as one piece per scalar (at most 4 bytes, 12 characters encoded).
  static func pieces(_ text: String, _ encoding: Encoding) -> [[UInt8]] {
    var result: [[UInt8]] = []
    for character in text {
      let bytes = Array(character.utf8)
      let cost = encoding == .base64 ? bCost(bytes.count) : qCost(bytes)
      if cost <= largestPiece {
        result.append(bytes)
      } else {
        for scalar in character.unicodeScalars { result.append(Array(String(scalar).utf8)) }
      }
    }
    return result
  }

  /// Whether `byte` stands for itself in the Q encoding. The set RFC 2047 5 (3) allows in a
  /// phrase, the strictest place, is used everywhere.
  static func isQLiteral(_ byte: UInt8) -> Bool {
    switch byte {
    case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
      UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "!"), UInt8(ascii: "*"),
      UInt8(ascii: "+"), UInt8(ascii: "-"), UInt8(ascii: "/"):
      true
    default: false
    }
  }

  /// The length of `bytes` in the Q encoding.
  static func qCost(_ bytes: [UInt8]) -> Int {
    var cost = 0
    for byte in bytes { cost += isQLiteral(byte) || byte == ASCII.space ? 1 : 3 }
    return cost
  }

  /// The length of `count` bytes in Base64.
  static func bCost(_ count: Int) -> Int { (count + 2) / 3 * 4 }

  /// One encoded-word holding `bytes`.
  static func word(_ bytes: [UInt8], _ encoding: Encoding) -> [UInt8] {
    switch encoding {
    case .base64:
      return Array("=?UTF-8?B?".utf8) + Array(Base64.encode(bytes).utf8) + Array("?=".utf8)
    case .q:
      var result = Array("=?UTF-8?Q?".utf8)
      for byte in bytes {
        if byte == ASCII.space {
          result.append(UInt8(ascii: "_"))
        } else if isQLiteral(byte) {
          result.append(byte)
        } else {
          result += Hex.escaped(byte, marker: ASCII.equals)
        }
      }
      return result + Array("?=".utf8)
    }
  }
}

/// Upper-case hexadecimal escapes (`=3D`, `%2A`).
enum Hex {
  static let digits = Array("0123456789ABCDEF".utf8)

  static func escaped(_ byte: UInt8, marker: UInt8) -> [UInt8] {
    [marker, digits[Int(byte >> 4)], digits[Int(byte & 0x0F)]]
  }
}

/// Header values: what can be written as it is, and its words.
enum HeaderValue {
  /// The longest run of letters or of spaces written as it is: with the space before it, it
  /// fits a line of its own.
  static let longestPlainRun = HeaderFieldWriter.preferredLength - 2

  /// Whether `text` can be written as it is: printable ASCII and spaces only, nothing a decoder
  /// could take for an encoded-word (`=?`; ours decodes them anywhere, even inside quoted
  /// strings), and no run of letters or spaces too long to fold. Anything else is encoded.
  static func isPlain(_ text: String) -> Bool {
    var previous: UInt8 = 0
    var run = 0
    for byte in text.utf8 {
      guard byte >= 0x20, byte < 0x7F else { return false }
      if previous == ASCII.equals, byte == UInt8(ascii: "?") { return false }
      run = (byte == ASCII.space) == (previous == ASCII.space) ? run + 1 : 1
      if run > longestPlainRun { return false }
      previous = byte
    }
    return true
  }

  /// The words of `text` (spaces only between them, none at either end), each with the spaces
  /// before it.
  static func words(_ text: String) -> [(space: [UInt8], text: [UInt8])] {
    var result: [(space: [UInt8], text: [UInt8])] = []
    var space: [UInt8] = []
    var word: [UInt8] = []
    for byte in text.utf8 {
      if byte == ASCII.space {
        if !word.isEmpty {
          result.append((space, word))
          space = []
          word = []
        }
        space.append(byte)
      } else {
        word.append(byte)
      }
    }
    if !word.isEmpty { result.append((space, word)) }
    return result
  }

  /// Whether `byte` is RFC 5322 atext (in ASCII).
  static func isAtext(_ byte: UInt8) -> Bool {
    switch byte {
    case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
      UInt8(ascii: "0")...UInt8(ascii: "9"):
      true
    default: Array("!#$%&'*+-/=?^_`{|}~".utf8).contains(byte)
    }
  }

  /// `text` for a quoted string: `"` and `\` escaped.
  static func escaped(_ text: [UInt8]) -> [UInt8] {
    var result: [UInt8] = []
    result.reserveCapacity(text.count)
    for byte in text {
      if byte == ASCII.quote || byte == ASCII.backslash { result.append(ASCII.backslash) }
      result.append(byte)
    }
    return result
  }

  /// Whether `text` holds a CR or an LF, which would end the header line: refused, so that no
  /// value can add a header field.
  static func hasLineBreak(_ text: String) -> Bool {
    text.utf8.contains { $0 == ASCII.cr || $0 == ASCII.lf }
  }

  /// `text` without spaces and tabs at either end.
  static func trimmed(_ text: String) -> String {
    let scalars = text.unicodeScalars
    guard let first = scalars.firstIndex(where: { $0 != " " && $0 != "\t" }),
      let last = scalars.lastIndex(where: { $0 != " " && $0 != "\t" })
    else { return "" }
    return String(scalars[first...last])
  }
}

/// An address checked to be an addr-spec, ready to write.
struct CheckedAddress {
  /// The display name, trimmed; `nil` when it has none.
  var name: String?
  /// The addr-spec as written (UTF-8).
  var bytes: [UInt8]
  /// Whether the addr-spec is not all ASCII (sending it needs SMTPUTF8, RFC 6531).
  var needsUTF8: Bool
  /// The domain, as written.
  var domain: String
}

/// The syntax of addresses (RFC 5322 3.4.1, with RFC 6532's UTF-8) and message ids (3.6.4).
enum AddressSyntax {
  /// Checks an address of the field `field`.
  static func check(_ address: EmailAddress, field: String) throws -> CheckedAddress {
    let name = address.name.map(HeaderValue.trimmed)
    if HeaderValue.hasLineBreak(address.address) || name.map(HeaderValue.hasLineBreak) == true {
      throw MessageWriterError.lineBreakInHeader(field: field)
    }
    guard let domain = domain(ofAddrSpec: address.address) else {
      throw MessageWriterError.invalidAddress(field: field, address: address.address)
    }
    return CheckedAddress(
      name: name?.isEmpty == false ? name : nil, bytes: Array(address.address.utf8),
      needsUTF8: !address.address.utf8.allSatisfy { $0 < 0x80 }, domain: domain)
  }

  /// The domain of `text` when it is an addr-spec: a dot-atom or quoted-string local part, `@`,
  /// and a dot-atom or domain-literal domain; else `nil`. Characters outside ASCII are allowed
  /// where RFC 6532 allows them, except C1 controls and the line and paragraph separators.
  static func domain(ofAddrSpec text: String) -> String? {
    let scalars = Array(text.unicodeScalars)
    guard let at = scalars.lastIndex(of: "@") else { return nil }
    let local = scalars[..<at]
    let domain = scalars[(at + 1)...]
    let localValid = local.first == "\"" ? isQuotedString(local) : isDotAtom(local)
    let domainValid = domain.first == "[" ? isDomainLiteral(domain) : isDotAtom(domain)
    guard localValid, domainValid else { return nil }
    return String(String.UnicodeScalarView(domain))
  }

  /// Whether `scalars` are dot-atom-text: atext runs separated by single dots.
  static func isDotAtom(_ scalars: ArraySlice<Unicode.Scalar>) -> Bool {
    var afterDot = true
    for scalar in scalars {
      if scalar == "." {
        if afterDot { return false }
        afterDot = true
      } else {
        guard isAtext(scalar) else { return false }
        afterDot = false
      }
    }
    return !afterDot
  }

  private static func isQuotedString(_ scalars: ArraySlice<Unicode.Scalar>) -> Bool {
    guard scalars.count >= 2, scalars.first == "\"", scalars.last == "\"" else { return false }
    var escaped = false
    for scalar in scalars.dropFirst().dropLast() {
      let isText = scalar == " " || scalar == "\t" || isVisible(scalar)
      if escaped {
        guard isText else { return false }
        escaped = false
      } else if scalar == "\\" {
        escaped = true
      } else {
        guard isText, scalar != "\"" else { return false }
      }
    }
    return !escaped
  }

  private static func isDomainLiteral(_ scalars: ArraySlice<Unicode.Scalar>) -> Bool {
    guard scalars.count >= 2, scalars.first == "[", scalars.last == "]" else { return false }
    return scalars.dropFirst().dropLast().allSatisfy {
      isVisible($0) && $0 != "[" && $0 != "]" && $0 != "\\"
    }
  }

  /// RFC 5322 atext, with RFC 6532's UTF-8.
  static func isAtext(_ scalar: Unicode.Scalar) -> Bool {
    guard scalar.isASCII else { return isAllowedNonASCII(scalar) }
    return HeaderValue.isAtext(UInt8(scalar.value))
  }

  /// Printable ASCII other than space, or allowed UTF-8.
  static func isVisible(_ scalar: Unicode.Scalar) -> Bool {
    scalar.isASCII ? (0x21...0x7E).contains(scalar.value) : isAllowedNonASCII(scalar)
  }

  private static func isAllowedNonASCII(_ scalar: Unicode.Scalar) -> Bool {
    !(0x80...0x9F).contains(scalar.value) && scalar.value != 0x2028 && scalar.value != 0x2029
  }

  /// A message id the caller gives (In-Reply-To, References), with or without its angle
  /// brackets, as `<id>`. Lenient, since it comes from other mail: anything visible but angle
  /// brackets, so that it stays one token.
  static func reference(_ id: String, field: String) throws -> [UInt8] {
    if HeaderValue.hasLineBreak(id) { throw MessageWriterError.lineBreakInHeader(field: field) }
    let bare = withoutBrackets(id)
    guard !bare.isEmpty,
      bare.unicodeScalars.allSatisfy({ isVisible($0) && $0 != "<" && $0 != ">" })
    else { throw MessageWriterError.invalidMessageID(field: field, id: id) }
    return Array(("<" + bare + ">").utf8)
  }

  /// This message's own Message-ID as the caller gives it, strictly: `dot-atom-text "@"
  /// (dot-atom-text / no-fold-literal)`, with or without angle brackets.
  static func ownMessageID(_ id: String) throws -> [UInt8] {
    let field = "Message-ID"
    if HeaderValue.hasLineBreak(id) { throw MessageWriterError.lineBreakInHeader(field: field) }
    let scalars = Array(withoutBrackets(id).unicodeScalars)
    guard let at = scalars.lastIndex(of: "@"), isDotAtom(scalars[..<at]),
      scalars[(at + 1)...].first == "["
        ? isDomainLiteral(scalars[(at + 1)...]) : isDotAtom(scalars[(at + 1)...])
    else { throw MessageWriterError.invalidMessageID(field: field, id: id) }
    return Array(("<" + String(String.UnicodeScalarView(scalars)) + ">").utf8)
  }

  private static func withoutBrackets(_ id: String) -> String {
    guard id.hasPrefix("<"), id.hasSuffix(">"), id.count >= 2 else { return id }
    return String(id.dropFirst().dropLast())
  }
}

/// MIME parameters (RFC 2045 5.1, RFC 2231).
enum MediaParameters {
  /// The `name=` parameter of an attachment's Content-Type and the `filename` one of its
  /// Content-Disposition. A short printable name goes as a quoted string in both. Any other
  /// goes as RFC 2231 in the Content-Disposition (`filename*=UTF-8''...`, in sections when
  /// long) and, for clients that read only the old form, as RFC 2047 encoded-words inside the
  /// quoted `name=` (not allowed by RFC 2047 5, but what widely used clients write and read).
  static func appendName(_ fileName: String, to writer: inout HeaderFieldWriter) {
    if let quoted = plainQuoted(fileName, parameter: "name") {
      writer.append(quoted)
    } else {
      writer.appendEncodedWords(
        fileName, prefix: Array("name=\"".utf8), suffix: [ASCII.quote])
    }
  }

  /// See ``appendName(_:to:)``.
  static func appendFileName(_ fileName: String, to writer: inout HeaderFieldWriter) throws {
    if let quoted = plainQuoted(fileName, parameter: "filename") {
      writer.append(quoted)
      return
    }
    for section in try extendedSections(fileName, parameter: "filename") {
      writer.append(section)
    }
  }

  /// `parameter="value"` when the name is ``HeaderValue/isPlain(_:)`` and the parameter fits
  /// a line of its own; else `nil`.
  static func plainQuoted(_ value: String, parameter: String) -> [UInt8]? {
    guard HeaderValue.isPlain(value) else { return nil }
    let token =
      Array(parameter.utf8) + [ASCII.equals, ASCII.quote]
      + HeaderValue.escaped(Array(value.utf8)) + [ASCII.quote]
    // The space before it and the `;` after it.
    return token.count + 2 <= HeaderFieldWriter.preferredLength ? token : nil
  }

  /// The most sections a parameter is split into: readers (ours too) stop at `*999`.
  static let maximumSections = 1_000

  /// `parameter*=UTF-8''value` when it fits one line, else sections `parameter*0*=UTF-8''...`,
  /// `parameter*1*=...`, each on a line of its own, split between characters (Unicode
  /// scalars); every section but the last ends with `;`.
  static func extendedSections(_ value: String, parameter: String) throws -> [[UInt8]] {
    let charset = Array("UTF-8''".utf8)
    var pieces: [[UInt8]] = []
    for scalar in value.unicodeScalars {
      pieces.append(percentEncoded(Array(String(scalar).utf8)))
    }
    let encoded = Array(pieces.joined())
    let single = Array("\(parameter)*=".utf8) + charset + encoded
    if single.count + 2 <= HeaderFieldWriter.preferredLength { return [single] }
    var sections: [[UInt8]] = []
    var index = 0
    while index < pieces.count {
      guard sections.count < maximumSections else {
        throw MessageWriterError.headerTooLong(field: "Content-Disposition")
      }
      var section = Array("\(parameter)*\(sections.count)*=".utf8)
      if sections.isEmpty { section += charset }
      let limit = HeaderFieldWriter.preferredLength - 2
      var taken = 0
      while index < pieces.count, taken == 0 || section.count + pieces[index].count <= limit {
        section += pieces[index]
        index += 1
        taken += 1
      }
      sections.append(section)
    }
    for position in sections.indices.dropLast() { sections[position].append(ASCII.semicolon) }
    return sections
  }

  /// Whether `byte` stands for itself in an RFC 2231 extended value: an attribute-char (ASCII
  /// other than space, controls, `*`, `'`, `%` and the tspecials).
  static func isAttributeChar(_ byte: UInt8) -> Bool {
    byte > 0x20 && byte < 0x7F && !Array("*'%()<>@,;:\\\"/[]?=".utf8).contains(byte)
  }

  /// `bytes` with every byte that is not an attribute-char as `%XX`.
  static func percentEncoded(_ bytes: [UInt8]) -> [UInt8] {
    var result: [UInt8] = []
    for byte in bytes {
      if isAttributeChar(byte) {
        result.append(byte)
      } else {
        result += Hex.escaped(byte, marker: ASCII.percent)
      }
    }
    return result
  }

  /// A media type the caller gives, in lower case: `type/subtype`, both RFC 2045 tokens.
  /// Types that RFC 2045 and 2046 do not allow in Base64 (multiparts, and `message/rfc822`,
  /// `message/partial`, `message/external-body`) are refused.
  static func checkedMediaType(_ text: String) throws -> String {
    if HeaderValue.hasLineBreak(text) {
      throw MessageWriterError.lineBreakInHeader(field: "Content-Type")
    }
    let type = text.lowercased()
    let parts = type.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2,
      parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy(isTokenByte) })
    else { throw MessageWriterError.invalidMediaType(text) }
    if parts[0] == "multipart"
      || ["message/rfc822", "message/partial", "message/external-body"].contains(type)
    {
      throw MessageWriterError.unsupportedAttachmentType(type)
    }
    return type
  }

  /// `name` when it can be written as a `charset` parameter: an RFC 2045 token of at most
  /// ``maximumCharsetBytes`` (as every charset name IANA registers is); else `nil`.
  static func charsetName(_ name: String) -> String? {
    let bytes = name.utf8
    guard !bytes.isEmpty, bytes.count <= maximumCharsetBytes, bytes.allSatisfy(isTokenByte)
    else { return nil }
    return name
  }

  /// The longest charset name written, in bytes: IANA's names have at most 40 characters.
  static let maximumCharsetBytes = 64

  /// RFC 2045 token characters.
  private static func isTokenByte(_ byte: UInt8) -> Bool {
    byte > 0x20 && byte < 0x7F && !Array("()<>@,;:\\\"/[]?=".utf8).contains(byte)
  }
}

/// The Date field (RFC 5322 3.3), without calendars or locales.
enum DateText {
  /// The zone offsets written: `-2359` to `+2359`, all that readers (ours too) accept.
  static let zoneMinutes = -(23 * 60 + 59)...(23 * 60 + 59)

  /// `date` as `Sun, 06 Dec 2026 10:00:00 +0000` in the zone `zoneMinutes` east of UTC;
  /// fractions of a second are dropped.
  static func text(_ date: Date, zoneMinutes zone: Int) throws -> String {
    guard zoneMinutes.contains(zone) else {
      throw MessageWriterError.invalidZoneOffset(minutes: zone)
    }
    let interval = date.timeIntervalSince1970.rounded(.down)
    // Years 1 to 9999 lie well within ±3e11 seconds.
    guard interval.isFinite, abs(interval) < 4e11 else { throw MessageWriterError.dateOutOfRange }
    let seconds = Int(interval) + zone * 60
    let days = seconds >= 0 ? seconds / 86_400 : (seconds - 86_399) / 86_400
    let time = seconds - days * 86_400
    let (year, month, day) = civil(fromDays: days)
    guard MessageDate.years.contains(year) else { throw MessageWriterError.dateOutOfRange }
    let weekdays = ["Thu", "Fri", "Sat", "Sun", "Mon", "Tue", "Wed"]
    let months = [
      "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ]
    let weekday = weekdays[((days % 7) + 7) % 7]
    let sign = zone < 0 ? "-" : "+"
    return "\(weekday), \(two(day)) \(months[month - 1]) \(four(year)) "
      + "\(two(time / 3_600)):\(two(time / 60 % 60)):\(two(time % 60)) "
      + "\(sign)\(two(abs(zone) / 60))\(two(abs(zone) % 60))"
  }

  /// The calendar date of a day counted from 1970-01-01 (Howard Hinnant's algorithm, the
  /// inverse of ``MessageDate/daysFromCivil(year:month:day:)``).
  static func civil(fromDays days: Int) -> (year: Int, month: Int, day: Int) {
    let shifted = days + 719_468
    let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
    let dayOfEra = shifted - era * 146_097
    let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
    let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
    let monthIndex = (5 * dayOfYear + 2) / 153
    let day = dayOfYear - (153 * monthIndex + 2) / 5 + 1
    let month = monthIndex < 10 ? monthIndex + 3 : monthIndex - 9
    return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, day)
  }

  private static func two(_ value: Int) -> String { value < 10 ? "0\(value)" : "\(value)" }

  private static func four(_ value: Int) -> String {
    String(repeating: "0", count: max(0, 4 - String(value).count)) + String(value)
  }
}
