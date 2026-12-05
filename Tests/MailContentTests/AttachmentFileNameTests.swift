import Testing

@testable import MailContent

/// The one cleaner of attachment names, which the command-line client and the app share.
struct AttachmentFileNameTests {
  private func safe(_ name: String?, index: Int = 3, type: String = "application/pdf") -> String {
    AttachmentFileName.safe(name, index: index, mediaType: type)
  }

  @Test func namesAreMadeSafe() {
    let cases: [(String?, String)] = [
      ("report.pdf", "report.pdf"),
      // Never a path: only what follows the last separator, either kind.
      ("../../escape.txt", "escape.txt"),
      ("a/../../b.pdf", "b.pdf"),
      ("/etc/passwd", "passwd"),
      ("C:\\Windows\\evil.dll", "evil.dll"),
      ("a\\b:c", "b_c"),
      ("report/", "attachment-3.pdf"),
      // Never hidden, never `.` or `..`.
      (".hidden", "hidden"),
      ("...bashrc", "bashrc"),
      ("..", "attachment-3.pdf"),
      (". . .", "attachment-3.pdf"),
      ("name. . ", "name"),
      ("  spaced.txt  ", "spaced.txt"),
      ("", "attachment-3.pdf"),
      (nil, "attachment-3.pdf"),
      // Control characters, NUL included, are removed.
      ("a\u{0}b.txt", "ab.txt"),
      ("a\u{0}b\u{7}c\n d.txt", "abc d.txt"),
      ("\u{1B}[2J\u{7}", "[2J"),
      ("a\u{85}b\u{9F}.txt", "ab.txt"),
      // Characters other systems forbid.
      ("a:b?c*d<e>f|g\"h.txt", "a_b_c_d_e_f_g_h.txt"),
      // Nothing invisible that could hide or reorder the extension.
      ("\u{202E}fdp.exe", "fdp.exe"),
      ("photo\u{202E}gpj.app", "photogpj.app"),
      ("zero\u{200B}width\u{FEFF}.txt", "zerowidth.txt"),
      ("a\u{3164}b\u{115F}c\u{1160}d\u{FFA0}e.txt", "abcde.txt"),
      ("tag\u{E0041}\u{E007F}s\u{180E}\u{061C}.txt", "tags.txt"),
      ("\u{200E}l\u{200F}r\u{061C}m\u{00AD}.txt", "lrm.txt"),
      ("i\u{2066}s\u{2069}o.txt", "iso.txt"),
      ("line\u{2028}para\u{2029}.txt", "linepara.txt"),
      ("\u{3164}", "attachment-3.pdf"),
      // Default-ignorable code points outside the format category: a filler, a variation
      // selector, a combining grapheme joiner.
      ("report.pdf\u{3164}", "report.pdf"),
      ("x.command\u{FE0F}", "x.command"),
      ("a\u{034F}b.txt", "ab.txt"),
      // Format characters that are not default-ignorable.
      ("\u{0600}x\u{FFF9}.txt", "x.txt"),
      // Private-use characters, which show as nothing or as anything a font draws there.
      ("a\u{E000}b\u{F8FF}c\u{F0000}\u{10FFFD}.txt", "abc.txt"),
      ("\u{E000}", "attachment-3.pdf"),
      // Names Windows reserves.
      ("CON", "_CON"), ("con.txt", "_con.txt"), ("Lpt9.log", "_Lpt9.log"), ("nul", "_nul"),
      ("COM10.txt", "COM10.txt"), ("console.txt", "console.txt"),
      ("Résumé.pdf", "Résumé.pdf"),
    ]
    for (name, expected) in cases {
      #expect(safe(name) == expected, "\(name.debugDescription)")
    }
    #expect(safe(nil, index: 1, type: "application/x-unknown") == "attachment-1")
    #expect(safe(nil, index: 2, type: "message/rfc822") == "attachment-2.eml")
    #expect(safe(nil, index: 1, type: "image/png") == "attachment-1.png")
  }

  /// A reserved name is caught however it comes about: with white space or dots around its
  /// stem, or left by the cut of a long name (which trims what follows the stem), and the `_`
  /// it gets never takes the name over the limit.
  @Test func reservedNamesAreCaughtAfterTheCut() {
    let cases = [
      ("CON .txt", "_CON .txt"), ("con.", "_con"), ("nul ", "_nul"), (" aux.pdf", "_aux.pdf"),
      ("CON" + String(repeating: " ", count: 250) + "x.txt", "_CON.txt"),
      ("nul" + String(repeating: "\u{3000}", count: 80) + "y.pdf", "_nul.pdf"),
      ("COM1" + String(repeating: ".", count: 250) + "z.log", "_COM1.log"),
    ]
    for (name, expected) in cases {
      #expect(safe(name) == expected, "\(name.debugDescription)")
    }
    let long = safe("CON." + String(repeating: "a", count: 300))
    #expect(long.utf8.count == AttachmentFileName.maximumBytes)
    #expect(long.hasPrefix("_CON.aaa"))
  }

  @Test func longNamesAreCutKeepingTheirExtension() {
    let long = safe(String(repeating: "é", count: 300) + ".pdf")
    #expect(long.utf8.count <= AttachmentFileName.maximumBytes)
    #expect(long.hasSuffix("é.pdf"))
    let noExtension = safe(String(repeating: "日", count: 300))
    #expect(noExtension.utf8.count <= AttachmentFileName.maximumBytes)
    #expect(noExtension.unicodeScalars.allSatisfy { $0 == "日" })

    // A name that is one long grapheme cluster is cut between its scalars: never down to its
    // extension alone (a hidden file), never to nothing.
    let cluster = "a" + String(repeating: "\u{0301}", count: 300)
    // (Compared by scalars: as Characters, the whole cluster is one.)
    let clustered = safe(cluster + ".pdf")
    #expect(
      Array(clustered.unicodeScalars)
        == Array(("a" + String(repeating: "\u{0301}", count: 97) + ".pdf").unicodeScalars))
    #expect(clustered.utf8.count == 199)
    let bare = safe(cluster)
    #expect(
      Array(bare.unicodeScalars)
        == Array(("a" + String(repeating: "\u{0301}", count: 99)).unicodeScalars))

    // Cutting never leaves a dot or a space at the end of the stem.
    let dotted = safe(
      String(repeating: "a", count: 190) + String(repeating: ". ", count: 20) + ".pdf")
    #expect(dotted == String(repeating: "a", count: 190) + ".pdf")
    // An extension longer than 16 bytes is not one: the whole name is cut.
    let longExtension = safe(
      String(repeating: "a", count: 250) + "." + String(repeating: "b", count: 17))
    #expect(longExtension == String(repeating: "a", count: 200))
  }
}
