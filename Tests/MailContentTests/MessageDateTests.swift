import Foundation
import Testing

@testable import MailContent

@Suite struct MessageDateTests {
  private func date(_ text: String) -> Date? { MessageDate.parse(text) }

  @Test func parsesRFC5322Dates() {
    let expected = Date(timeIntervalSince1970: 1_780_056_000)  // 2026-05-29 12:00:00 UTC
    #expect(date("Fri, 29 May 2026 12:00:00 +0000") == expected)
    #expect(date("29 May 2026 15:00:00 +0300") == expected)
    #expect(date("Fri, 29 May 2026 08:00:00 -0400 (EDT)") == expected)
    #expect(date("Fri, 29 May 2026 12:00 GMT") == expected)
    #expect(date("Fri, 29 May 26 12:00:00 UT") == expected)
    #expect(date("Fri,29 May 2026 12:00:00 +0000") == expected)
  }

  @Test func unreadableDatesAreNil() {
    #expect(date("") == nil)
    #expect(date("yesterday") == nil)
    #expect(date("32 May 2026 12:00:00 +0000") == nil)
    #expect(date("29 Foo 2026 12:00:00 +0000") == nil)
  }

  @Test func civilDaysMatchKnownValues() {
    #expect(MessageDate.daysFromCivil(year: 1970, month: 1, day: 1) == 0)
    #expect(MessageDate.daysFromCivil(year: 2000, month: 3, day: 1) == 11_017)
    #expect(MessageDate.daysFromCivil(year: 1969, month: 12, day: 31) == -1)
  }
}
