import Foundation
import MailModel

/// A seeded random generator (SplitMix64), so that every run builds the same store.
public struct SeededGenerator: RandomNumberGenerator {
  private var state: UInt64

  public init(seed: UInt64) {
    state = seed
  }

  public mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var value = state
    value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
    value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
    return value ^ (value >> 31)
  }
}

/// Headers shaped like real mail: a few hundred senders, subjects of varying length (some
/// replies and forwards, some not in English, a few very long), one to three recipients and
/// sometimes copies, threads' references, most old mail read and some recent mail unread, a few
/// flagged or answered, and a body structure as sync stores it.
public struct HeaderFactory {
  /// The newest received date of the generated mail; dates go back six years from it.
  public static let end = Date(timeIntervalSince1970: 1_796_000_000)
  public static let span: TimeInterval = 6 * 365 * 86_400

  static let words = [
    "quarterly", "report", "meeting", "invoice", "update", "project", "review", "draft",
    "schedule", "notes", "budget", "release", "plan", "question", "feedback", "agenda", "team",
    "contract", "proposal", "summary", "weekly", "launch", "design", "issue", "travel", "order",
    "confirmation", "payment", "reminder", "invitation", "newsletter", "results", "follow-up",
  ]
  static let otherLanguages = [
    "Отчёт за квартал", "Grüße aus München", "会議の議事録", "Réunion de l'équipe",
    "Ενημέρωση έργου", "Zamówienie nr", "Informe semanal",
  ]
  static let names = [
    "Anna", "Ben", "Chloé", "Dmitri", "Eva", "Felix", "Grace", "Hiro", "Ines", "Jonas", "Kira",
    "Liam", "Maria", "Noah", "Olga", "Pavel", "Quinn", "Rosa", "Sven", "Tara",
  ]
  static let surnames = [
    "Smith", "Müller", "Ivanova", "Tanaka", "García", "Rossi", "Nowak", "Dubois", "Kowalski",
    "Novak", "Jensen", "Silva", "Kim", "Okafor", "Larsen", "Petrov", "Haddad", "Moreau",
  ]
  static let domains = ["example.com", "example.org", "mail.example.net", "lists.example.io"]

  private var random: SeededGenerator
  private let senders: [EmailAddress]

  public init(seed: UInt64) {
    var random = SeededGenerator(seed: seed)
    senders = (0..<400).map { index in
      let name = Self.names[Int.random(in: 0..<Self.names.count, using: &random)]
      let surname = Self.surnames[Int.random(in: 0..<Self.surnames.count, using: &random)]
      let domain = Self.domains[index % Self.domains.count]
      return EmailAddress(
        name: index % 7 == 0 ? nil : "\(name) \(surname)",
        address: "\(name.lowercased()).\(index)@\(domain)")
    }
    self.random = random
  }

  /// The received date of the `index`th of `count` messages of a mailbox, oldest first, spread
  /// over six years with up to half an hour of disorder.
  public static func date(of index: Int, in count: Int) -> Date {
    let jitter = Double((index &* 7_919) % 3_600) - 1_800
    return end.addingTimeInterval(-span + span * Double(index) / Double(count) + jitter)
  }

  private mutating func chance(_ percent: Int) -> Bool {
    Int.random(in: 0..<100, using: &random) < percent
  }

  private mutating func sender() -> EmailAddress {
    senders[Int.random(in: 0..<senders.count, using: &random)]
  }

  private mutating func subject() -> String {
    var subject: String
    if chance(10) {
      subject =
        Self.otherLanguages[Int.random(in: 0..<Self.otherLanguages.count, using: &random)]
        + " \(Int.random(in: 1...9_999, using: &random))"
    } else {
      subject = (0..<Int.random(in: 2...10, using: &random)).map { _ in
        Self.words[Int.random(in: 0..<Self.words.count, using: &random)]
      }.joined(separator: " ")
    }
    if chance(1) { subject = Array(repeating: subject, count: 12).joined(separator: " ") }
    if chance(20) { return "Re: " + subject }
    if chance(4) { return "Fwd: " + subject }
    return subject
  }

  public mutating func header(uid: UInt32, date: Date, owner: EmailAddress) -> MessageHeader {
    let recent = Self.end.timeIntervalSince(date) < 30 * 86_400
    var flags: MessageFlags = []
    if chance(recent ? 60 : 98) { flags.insert(.seen) }
    if chance(2) { flags.insert(.flagged) }
    if chance(8) { flags.insert(.answered) }
    let references =
      chance(25)
      ? (0..<Int.random(in: 1...6, using: &random)).map { _ in
        "<\(Int.random(in: 1...1_000_000, using: &random))@example.org>"
      } : []
    let recipients = Int.random(in: 0...2, using: &random)
    let copies = chance(20) ? Int.random(in: 1...3, using: &random) : 0
    let structureBytes = Int.random(in: 150...450, using: &random)
    return MessageHeader(
      uid: uid,
      messageIDHeader: "<\(uid).\(random.next() % 1_000_000_007)@example.com>",
      inReplyTo: references.last,
      references: references,
      subject: subject(),
      from: [sender()],
      to: [owner] + (0..<recipients).map { _ in sender() },
      cc: (0..<copies).map { _ in sender() },
      sentDate: date.addingTimeInterval(-Double(Int.random(in: 0...300, using: &random))),
      receivedDate: date,
      size: Int64.random(in: 2_000...250_000, using: &random),
      flags: flags,
      keywords: chance(3) ? ["$Forwarded"] : [],
      bodyStructure: Data(
        (0..<structureBytes).map { _ in UInt8.random(in: 32...126, using: &random) })
    )
  }
}
