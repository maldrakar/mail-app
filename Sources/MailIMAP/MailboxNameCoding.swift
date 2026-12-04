import MailContent

/// IMAP's modified UTF-7 for mailbox names (RFC 3501 section 5.1.3): printable ASCII stands for
/// itself, `&` is written `&-`, and other characters are UTF-16 in Base64 (with `,` for `/`)
/// between `&` and `-`.
enum ModifiedUTF7 {
  /// Decodes a mailbox name, or returns `nil` when it is not valid modified UTF-7.
  static func decode(_ bytes: [UInt8]) -> String? {
    var result = ""
    var index = 0
    while index < bytes.count {
      let byte = bytes[index]
      guard byte >= 0x20, byte < 0x7F else { return nil }
      guard byte == UInt8(ascii: "&") else {
        result.unicodeScalars.append(Unicode.Scalar(byte))
        index += 1
        continue
      }
      guard let end = bytes[(index + 1)...].firstIndex(of: UInt8(ascii: "-")) else { return nil }
      if end == index + 1 {
        result += "&"
      } else {
        let base64 = bytes[(index + 1)..<end].map {
          $0 == UInt8(ascii: ",") ? UInt8(ascii: "/") : $0
        }
        guard !base64.contains(UInt8(ascii: "=")), let raw = Base64.decode(base64),
          raw.count % 2 == 0
        else { return nil }
        var units: [UInt16] = []
        for pair in stride(from: 0, to: raw.count, by: 2) {
          units.append(UInt16(raw[pair]) << 8 | UInt16(raw[pair + 1]))
        }
        // Printable ASCII must not be encoded, and the decoded text must be valid UTF-16.
        guard let text = String(validating: units, as: UTF16.self),
          !text.unicodeScalars.contains(where: { $0.value >= 0x20 && $0.value < 0x7F })
        else { return nil }
        result += text
      }
      index = end + 1
    }
    return result
  }

  /// Encodes a mailbox name.
  static func encode(_ string: String) -> [UInt8] {
    var result: [UInt8] = []
    var pending: [UInt16] = []
    func flush() {
      guard !pending.isEmpty else { return }
      var raw: [UInt8] = []
      for unit in pending {
        raw.append(UInt8(unit >> 8))
        raw.append(UInt8(unit & 0xFF))
      }
      let base64 = Base64.encode(raw).utf8.filter { $0 != UInt8(ascii: "=") }
        .map { $0 == UInt8(ascii: "/") ? UInt8(ascii: ",") : $0 }
      result.append(UInt8(ascii: "&"))
      result.append(contentsOf: base64)
      result.append(UInt8(ascii: "-"))
      pending.removeAll()
    }
    for scalar in string.unicodeScalars {
      if scalar.value >= 0x20, scalar.value < 0x7F {
        flush()
        result.append(UInt8(scalar.value))
        if scalar == "&" { result.append(UInt8(ascii: "-")) }
      } else {
        pending.append(contentsOf: String(scalar).utf16)
      }
    }
    flush()
    return result
  }

  /// A mailbox name as received: modified UTF-7 when valid, otherwise UTF-8 (servers with UTF-8
  /// names), otherwise ISO-8859-1. The decoded name can contain control characters, line
  /// feeds included (`&AAo-` decodes to U+000A), so it must be sanitised before it is shown.
  static func decodeLeniently(_ bytes: [UInt8]) -> String {
    decode(bytes) ?? HeaderText.plainText(bytes)
  }
}
