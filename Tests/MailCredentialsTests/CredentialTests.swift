import Foundation
import MailCredentials
import MailModel
import Testing

@Suite(.timeLimit(.minutes(1)))
struct CredentialTests {
  static let password = "correct-horse-battery-staple"
  static let token = "ya29.access-token-value"
  static let refresh = "1//refresh-token-value"

  static let secrets: [AccountSecret] = [
    .password(password),
    .appPassword(password),
    .oauth(
      OAuthTokens(
        accessToken: token, refreshToken: refresh,
        expiresAt: Date(timeIntervalSince1970: 1_800_000_000))),
  ]

  /// Every way a value commonly ends up in a log.
  static func renderings(_ value: Any) -> [String] {
    var dumped = ""
    dump(value, to: &dumped)
    return [
      "\(value)", String(describing: value), String(reflecting: value), dumped,
      "\(Mirror(reflecting: value).children.map { "\($0.label ?? ""): \($0.value)" })",
    ]
  }

  @Test(arguments: secrets)
  func secretsNeverAppearInDescriptionsDumpsOrMirrors(secret: AccountSecret) {
    let wrapped: [String: AccountSecret] = ["account": secret]
    for value: Any in [secret, wrapped, [secret], Optional(secret) as Any] {
      for text in Self.renderings(value) {
        #expect(!text.contains(Self.password), "leaked: \(text)")
        #expect(!text.contains(Self.token), "leaked: \(text)")
        #expect(!text.contains(Self.refresh), "leaked: \(text)")
      }
    }
    #expect("\(secret)".contains("<redacted>"))
    #expect(Mirror(reflecting: secret).children.isEmpty)
    if case .oauth(let tokens) = secret {
      for text in Self.renderings(tokens) {
        #expect(!text.contains(Self.token) && !text.contains(Self.refresh), "leaked: \(text)")
      }
    }
  }

  @Test(arguments: secrets)
  func secretsRoundTripThroughTheStoredForm(secret: AccountSecret) {
    #expect(AccountSecret(keychainData: secret.keychainData()) == secret)
  }

  @Test func storedFormsOfOtherVersionsOrGarbageAreRejected() {
    #expect(AccountSecret(keychainData: Data("not json".utf8)) == nil)
    #expect(
      AccountSecret(
        keychainData: Data(#"{"version":2,"kind":"password","value":"x"}"#.utf8)) == nil)
  }

  @Test func theInMemoryStoreKeepsOneSecretPerAccount() async throws {
    let store = InMemoryCredentialStore()
    let first = AccountID()
    let second = AccountID()
    #expect(try await store.secret(for: first) == nil)
    try await store.setSecret(.password("one"), for: first)
    try await store.setSecret(.appPassword("two"), for: second)
    try await store.setSecret(.password("three"), for: first)
    #expect(try await store.secret(for: first) == .password("three"))
    #expect(try await store.secret(for: second) == .appPassword("two"))
    try await store.deleteSecret(for: first)
    try await store.deleteSecret(for: first)  // removing twice is fine
    #expect(try await store.secret(for: first) == nil)
    #expect(try await store.secret(for: second) == .appPassword("two"))
    // Instances are independent: nothing is global.
    #expect(try await InMemoryCredentialStore().secret(for: second) == nil)
    for text in Self.renderings(store) { #expect(!text.contains("two"), "leaked: \(text)") }
  }
}
