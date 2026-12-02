/// A colour or emphasis for human output, used only when the terminal allows colours.
enum Style: Hashable, Sendable {
  case green, red, yellow, bold, dim

  private var code: String {
    switch self {
    case .green: "32"
    case .red: "31"
    case .yellow: "33"
    case .bold: "1"
    case .dim: "2"
    }
  }

  /// `text` in this style when `enabled`, unchanged otherwise.
  func apply(_ text: String, enabled: Bool) -> String {
    enabled ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text
  }
}

/// A cell of a ``Table``. Its text is always sanitised (``TextWidth/sanitize(_:)``), so a cell
/// stays on its row whatever the text came from.
struct Cell: Hashable, Sendable, ExpressibleByStringLiteral {
  let text: String
  let style: Style?

  init(_ text: String, _ style: Style? = nil) {
    self.text = TextWidth.sanitize(text)
    self.style = style
  }

  init(stringLiteral value: String) {
    self.init(value)
  }
}

/// Columns aligned by display width. When a width limit is given, flexible columns shrink
/// (the widest first) and their cells are cut with an ellipsis so that every line fits.
struct Table {
  struct Column: Hashable, Sendable {
    var header: String
    /// Whether the column may shrink to fit the width.
    var flexible = false
    /// The narrowest a flexible column becomes.
    var minimum = 6
    /// Whether cells are aligned to the right (numbers).
    var alignRight = false
  }

  var columns: [Column]
  var rows: [[Cell]] = []
  /// Whether to print the header line.
  var showsHeader = true

  mutating func append(_ row: [Cell]) {
    rows.append(row)
  }

  /// The table as lines, each ending with a newline.
  ///
  /// - Parameters:
  ///   - width: The most columns a line may take, or `nil` for no limit.
  ///   - indent: Put before every line (counts towards the width).
  ///   - colors: Whether to apply the cells' styles.
  func render(width: Int?, indent: String = "", colors: Bool) -> String {
    var widths = columns.map { TextWidth.columns($0.header) }
    if !showsHeader { widths = widths.map { _ in 0 } }
    for row in rows {
      for (index, cell) in row.enumerated() where index < widths.count {
        widths[index] = max(widths[index], TextWidth.columns(cell.text))
      }
    }
    if let width {
      let gaps = 2 * max(columns.count - 1, 0) + TextWidth.columns(indent)
      var excess = widths.reduce(gaps, +) - width
      while excess > 0 {
        // The widest flexible column that can still shrink.
        let candidates = columns.indices.filter {
          columns[$0].flexible && widths[$0] > columns[$0].minimum
        }
        guard let widest = candidates.max(by: { widths[$0] < widths[$1] }) else { break }
        widths[widest] -= 1
        excess -= 1
      }
    }

    var lines: [[Cell]] = []
    if showsHeader { lines.append(columns.map { Cell($0.header, .bold) }) }
    lines += rows
    var output = ""
    for line in lines {
      var parts: [String] = []
      for (index, column) in columns.enumerated() {
        let cell = index < line.count ? line[index] : Cell("")
        let text = TextWidth.truncate(cell.text, to: widths[index])
        let isLast = index == columns.count - 1
        let padding = String(repeating: " ", count: max(widths[index] - TextWidth.columns(text), 0))
        let laidOut =
          column.alignRight ? padding + text : (isLast ? text : text + padding)
        parts.append(
          cell.style.map { style in
            // Style only the text, so padding stays plain.
            column.alignRight
              ? padding + style.apply(text, enabled: colors)
              : style.apply(text, enabled: colors) + (isLast ? "" : padding)
          } ?? laidOut)
      }
      var text = indent + parts.joined(separator: "  ")
      while text.hasSuffix(" ") { text.removeLast() }
      output += text + "\n"
    }
    return output
  }
}
