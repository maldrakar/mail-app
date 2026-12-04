/// A Content-Type or Content-Disposition value: a leading token (`text/plain`, `attachment`)
/// and its parameters, read leniently from unfolded header bytes.
///
/// Comments are skipped, quoted strings unescaped, and an unquoted value runs to the next `;`
/// (real mail puts spaces in unquoted file names). Parameters split per RFC 2231 (`name*0`,
/// `name*1*`, ...) and RFC 2231 extended values (`name*=utf-8''%D0%B0`) are joined and decoded;
/// RFC 2047 encoded-words in a value are decoded too (not standard, but common in file names).
struct StructuredValue {
  /// The leading token in lower case: `text/plain`, `attachment`; empty when there is none.
  var value: String
  /// The parameters in order, names in lower case, values as raw bytes.
  var parameters: [(name: String, value: [UInt8])]

  /// The longest RFC 2231 continuation read: `name*0` to `name*999`.
  static let maximumSections = 1_000

  init(_ raw: [UInt8]) {
    let bytes = HeaderText.unfold(raw)
    var reader = Reader(bytes: bytes)
    reader.skipWhitespaceAndComments()
    value = String(decoding: reader.readUntil { $0 == ASCII.semicolon }, as: UTF8.self)
      .trimmingASCIIWhitespace().lowercased()
    parameters = []
    while reader.index < bytes.count {
      reader.index += 1  // the `;`
      reader.skipWhitespaceAndComments()
      let name = reader.readUntil { $0 == ASCII.equals || $0 == ASCII.semicolon }
      let trimmedName = String(decoding: name, as: UTF8.self).trimmingASCIIWhitespace()
        .lowercased()
      guard reader.index < bytes.count, bytes[reader.index] == ASCII.equals else { continue }
      reader.index += 1
      reader.skipWhitespaceAndComments()
      let parameterValue: [UInt8]
      if reader.index < bytes.count, bytes[reader.index] == ASCII.quote {
        parameterValue = reader.readQuoted()
        _ = reader.readUntil { $0 == ASCII.semicolon }  // anything after the closing quote
      } else {
        parameterValue = Array(
          String(decoding: reader.readUntil { $0 == ASCII.semicolon }, as: UTF8.self)
            .trimmingASCIIWhitespace().utf8)
      }
      if !trimmedName.isEmpty { parameters.append((trimmedName, parameterValue)) }
    }
  }

  /// The first parameter's raw value with exactly this name (lower case), not decoded.
  func rawParameter(_ name: String) -> [UInt8]? {
    parameters.first { $0.name == name }?.value
  }

  /// A parameter's text: the RFC 2231 form when present (joined from its sections, decoded in
  /// its charset), else the plain value with encoded-words decoded. `nil` when absent.
  func parameter(_ name: String, additional: (any CharsetDecoder)?) -> String? {
    if let extended = extendedParameter(name, additional: additional) { return extended }
    guard let raw = rawParameter(name) else { return nil }
    return HeaderText.decode(raw, additional: additional)
  }

  private func extendedParameter(_ name: String, additional: (any CharsetDecoder)?) -> String? {
    // name* (one extended value), or name*N / name*N* sections.
    var sections: [Int: (value: [UInt8], extended: Bool)] = [:]
    let prefix = name + "*"
    for parameter in parameters where parameter.name.hasPrefix(prefix) {
      var rest = Substring(parameter.name.dropFirst(prefix.count))
      let extended = rest.hasSuffix("*") || rest.isEmpty
      if rest.hasSuffix("*") { rest = rest.dropLast() }
      let number: Int
      if rest.isEmpty {
        number = 0
      } else {
        guard rest.count <= 3, rest.allSatisfy(\.isASCII), let value = Int(rest) else { continue }
        number = value
      }
      guard number < Self.maximumSections, sections[number] == nil else { continue }
      sections[number] = (parameter.value, extended)
    }
    guard !sections.isEmpty else { return nil }
    var bytes: [UInt8] = []
    var charset: String?
    var number = 0
    while let section = sections[number] {
      var value = section.value[...]
      if section.extended {
        if number == 0 {
          // charset'language'value
          if let first = value.firstIndex(of: ASCII.apostrophe) {
            let afterFirst = value.index(after: first)
            if let second = value[afterFirst...].firstIndex(of: ASCII.apostrophe) {
              charset = String(decoding: value[..<first], as: UTF8.self)
              value = value[value.index(after: second)...]
            }
          }
        }
        bytes.append(contentsOf: Self.percentDecoded(value))
      } else {
        bytes.append(contentsOf: value)
      }
      number += 1
    }
    guard number > 0 else { return nil }
    if let charset, !charset.isEmpty {
      return BodyTextDecoder(additional: additional).decode(bytes, charset: charset).text
    }
    return HeaderText.decode(bytes, additional: additional)
  }

  private static func percentDecoded(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
    var result: [UInt8] = []
    result.reserveCapacity(bytes.count)
    var index = bytes.startIndex
    while index < bytes.endIndex {
      let byte = bytes[index]
      if byte == ASCII.percent, index + 2 < bytes.endIndex,
        let high = hexValue(bytes[index + 1]), let low = hexValue(bytes[index + 2])
      {
        result.append(high << 4 | low)
        index += 3
      } else {
        result.append(byte)
        index += 1
      }
    }
    return result
  }

  static func hexValue(_ byte: UInt8) -> UInt8? {
    switch byte {
    case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
    case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
    case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
    default: nil
    }
  }
}

/// A cursor over header bytes.
struct Reader {
  let bytes: [UInt8]
  var index = 0

  /// Skips white space and comments (nested, with quoted pairs), in one pass.
  mutating func skipWhitespaceAndComments() {
    var depth = 0
    while index < bytes.count {
      let byte = bytes[index]
      if byte == ASCII.openParenthesis {
        depth += 1
      } else if depth > 0, byte == ASCII.closeParenthesis {
        depth -= 1
      } else if depth > 0, byte == ASCII.backslash {
        index += 1
      } else if depth == 0, !ASCII.isWhitespace(byte) {
        return
      }
      index += 1
    }
  }

  /// The bytes up to the first that `stop` accepts (not consumed) or the end.
  mutating func readUntil(_ stop: (UInt8) -> Bool) -> ArraySlice<UInt8> {
    let start = index
    while index < bytes.count, !stop(bytes[index]) { index += 1 }
    return bytes[start..<index]
  }

  /// A quoted string starting at the opening quote, unescaped; an unclosed one runs to the end.
  mutating func readQuoted() -> [UInt8] {
    var result: [UInt8] = []
    index += 1
    while index < bytes.count {
      let byte = bytes[index]
      index += 1
      if byte == ASCII.quote { return result }
      if byte == ASCII.backslash, index < bytes.count {
        result.append(bytes[index])
        index += 1
      } else {
        result.append(byte)
      }
    }
    return result
  }
}
