/// Text for people: the client's own words, with values from outside put in by string
/// interpolation (server messages, error details, mailbox names and paths, account names and
/// addresses, header fields, anything read from the database or a provider).
///
/// The literals are ours and are shown as written; only they (and the argument parser's usage
/// and help, ``init(parserMessage:)``) may break a line. Every interpolated value is shown
/// sanitised (``TextWidth/sanitize(_:)``: no control characters, no line breaks of any kind),
/// so it stays inside its line and cannot forge one or move the cursor. The one exception is a
/// message's body text, put in with `\(lines: text)`: its line breaks are kept, everything else a
/// terminal would act on is removed (``TextWidth/sanitizeLines(_:)``). ``raw`` keeps every
/// value exact, for JSON, whose encoder escapes it.
///
/// The functions that write human output take this type, not `String`: a value can reach them
/// only through an interpolation, which sanitises it, however the value was built.
struct HumanText: Hashable, Sendable, ExpressibleByStringInterpolation,
  CustomStringConvertible
{
  fileprivate enum Piece: Hashable, Sendable {
    /// Our own words, shown as written, in a style when one is given.
    case ours(String, Style?)
    /// A value from outside, shown sanitised.
    case outside(String)
    /// Text from outside whose lines are kept (a message's body), shown sanitised line by line.
    case outsideLines(String)
  }

  private var pieces: [Piece]

  init(stringLiteral value: String) {
    pieces = [.ours(value, nil)]
  }

  init(stringInterpolation: Interpolation) {
    pieces = stringInterpolation.pieces
  }

  /// The argument parser's usage error or help: its line breaks are kept, every other control
  /// character is not. Its words are ours and the user's own arguments.
  init(parserMessage: String) {
    pieces = []
    for (index, line) in parserMessage.split(separator: "\n", omittingEmptySubsequences: false)
      .enumerated()
    {
      if index > 0 { pieces.append(.ours("\n", nil)) }
      pieces.append(.outside(String(line)))
    }
  }

  struct Interpolation: StringInterpolationProtocol {
    fileprivate var pieces: [Piece] = []

    init(literalCapacity: Int, interpolationCount: Int) {
      pieces.reserveCapacity(interpolationCount * 2 + 1)
    }

    mutating func appendLiteral(_ literal: String) {
      pieces.append(.ours(literal, nil))
    }

    /// Text built the same way: its own words stay ours, its values stay sanitised.
    mutating func appendInterpolation(_ text: HumanText) {
      pieces += text.pieces
    }

    /// A word of ours in a style (shown in it when colours are on).
    mutating func appendInterpolation(_ word: StaticString, style: Style) {
      pieces.append(.ours("\(word)", style))
    }

    /// Any other value: from outside, so shown sanitised.
    mutating func appendInterpolation<Value>(_ value: Value) {
      pieces.append(.outside(String(describing: value)))
    }

    /// Text from outside that keeps its line breaks: a message's body, and nothing else. It
    /// is shown as ``TextWidth/sanitizeLines(_:)`` shows it: no control character, no escape
    /// sequence; its lines are the only ones from outside that reach human output.
    mutating func appendInterpolation(lines text: String) {
      pieces.append(.outsideLines(text))
    }
  }

  /// Joins two texts, each keeping what is ours and what is not.
  static func + (lhs: HumanText, rhs: HumanText) -> HumanText {
    var joined = lhs
    joined.pieces += rhs.pieces
    return joined
  }

  /// The text exactly as built, values unchanged: for JSON.
  var raw: String {
    pieces.map { piece in
      switch piece {
      case .ours(let text, _), .outside(let text), .outsideLines(let text): text
      }
    }.joined()
  }

  var description: String { raw }

  /// The text as shown to people, with its styles when `colors` is on.
  func rendered(colors: Bool) -> String {
    pieces.map { piece in
      switch piece {
      case .ours(let text, let style): style?.apply(text, enabled: colors) ?? text
      case .outside(let text): TextWidth.sanitize(text)
      case .outsideLines(let text): TextWidth.sanitizeLines(text)
      }
    }.joined()
  }

  /// The text as shown to people, without styles.
  var shown: String { rendered(colors: false) }
}
