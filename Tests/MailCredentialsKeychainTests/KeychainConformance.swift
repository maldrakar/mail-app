#if canImport(Security)
  import MailCredentials
  import MailModel
  import Testing

  /// The cases every credential store passes for separate outgoing secrets (0026), as
  /// `OutgoingSecretTests` in `MailCredentialsTests` runs them on the in-memory store; a copy,
  /// as test targets cannot share code. Keep the two the same.
  enum KeychainConformance {
    /// What an account holds: its secret and its separate outgoing secret.
    struct Held: Equatable, CustomStringConvertible {
      var secret: AccountSecret?
      var outgoing: AccountSecret?

      var description: String { "secret: \(secret != nil), outgoing: \(outgoing != nil)" }
    }

    /// Every combination of held secrets, each with values of its own.
    static func combinations(_ tag: String) -> [Held] {
      [
        Held(secret: nil, outgoing: nil),
        Held(secret: .password("\(tag)-in-1"), outgoing: nil),
        Held(secret: nil, outgoing: .appPassword("\(tag)-out-2")),
        Held(secret: .password("\(tag)-in-3"), outgoing: .appPassword("\(tag)-out-3")),
      ]
    }

    /// Expects `store` to report exactly `held` for `account`, in every way it can be asked.
    static func expect(
      _ store: any CredentialStore, _ account: AccountID, holds held: Held,
      sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
      #expect(try await store.secret(for: account) == held.secret, sourceLocation: sourceLocation)
      #expect(
        try await store.separateOutgoingSecret(for: account) == held.outgoing,
        sourceLocation: sourceLocation)
      #expect(
        try await store.hasSeparateOutgoingSecret(for: account) == (held.outgoing != nil),
        sourceLocation: sourceLocation)
      // The secret to send with: the separate one, else the account's.
      #expect(
        try await store.outgoingSecret(for: account) == (held.outgoing ?? held.secret),
        sourceLocation: sourceLocation)
    }

    /// Stores `held` for `account` in an empty `store`.
    static func store(_ held: Held, for account: AccountID, in store: any CredentialStore)
      async throws
    {
      if let secret = held.secret { try await store.setSecret(secret, for: account) }
      if let outgoing = held.outgoing {
        try await store.setSeparateOutgoingSecret(outgoing, for: account)
      }
    }

    /// The cases every store passes. `accounts` are fresh, with nothing stored; at least four.
    static func conformance(_ store: any CredentialStore, accounts: [AccountID]) async throws {
      try await settingReadingAndRemoving(store, accounts[0], accounts[1])
      try await accountsNeverMix(store, Array(accounts.prefix(4)))
    }

    /// One account's outgoing secret through its life, beside another account's secrets.
    static func settingReadingAndRemoving(
      _ store: any CredentialStore, _ account: AccountID, _ other: AccountID
    ) async throws {
      try await expect(store, account, holds: Held())
      try await store.setSecret(.password("other-in"), for: other)
      try await store.setSeparateOutgoingSecret(.password("other-out"), for: other)
      let others = Held(secret: .password("other-in"), outgoing: .password("other-out"))

      // Without a separate one, the account sends with its secret.
      try await store.setSecret(.password("in"), for: account)
      try await expect(store, account, holds: Held(secret: .password("in")))

      try await store.setSeparateOutgoingSecret(.appPassword("out"), for: account)
      try await expect(
        store, account, holds: Held(secret: .password("in"), outgoing: .appPassword("out")))

      // Overwriting either leaves the other as it was.
      try await store.setSeparateOutgoingSecret(.appPassword("out-2"), for: account)
      try await store.setSecret(.password("in-2"), for: account)
      try await expect(
        store, account, holds: Held(secret: .password("in-2"), outgoing: .appPassword("out-2")))

      // Removing only the separate one goes back to the account's secret; twice is fine.
      try await store.deleteSeparateOutgoingSecret(for: account)
      try await store.deleteSeparateOutgoingSecret(for: account)
      try await expect(store, account, holds: Held(secret: .password("in-2")))

      // Removing the account's secrets removes both.
      try await store.setSeparateOutgoingSecret(.appPassword("out-3"), for: account)
      try await store.deleteSecret(for: account)
      try await expect(store, account, holds: Held())
      try await store.deleteSecret(for: account)

      // An outgoing secret without the account's secret is read as the secret to send with,
      // and removing the account's secrets removes it.
      try await store.setSeparateOutgoingSecret(.password("orphan"), for: account)
      try await expect(store, account, holds: Held(outgoing: .password("orphan")))
      try await store.deleteSecret(for: account)
      try await expect(store, account, holds: Held())

      try await expect(store, other, holds: others)
      try await store.deleteSecret(for: other)
      try await expect(store, other, holds: Held())
    }

    /// Accounts in every combination of held secrets side by side: each reads only its own,
    /// and changing one (setting, overwriting, removing the separate one, removing both)
    /// changes no other.
    static func accountsNeverMix(_ store: any CredentialStore, _ accounts: [AccountID])
      async throws
    {
      var held = combinations("a")
      for (account, secrets) in zip(accounts, held) {
        try await Self.store(secrets, for: account, in: store)
      }
      func expectAll(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for (account, secrets) in zip(accounts, held) {
          try await expect(store, account, holds: secrets, sourceLocation: sourceLocation)
        }
      }
      try await expectAll()

      for (index, account) in accounts.enumerated() {
        try await store.setSeparateOutgoingSecret(.password("b-out-\(index)"), for: account)
        held[index].outgoing = .password("b-out-\(index)")
        try await expectAll()
        try await store.deleteSeparateOutgoingSecret(for: account)
        held[index].outgoing = nil
        try await expectAll()
        try await store.setSecret(.password("b-in-\(index)"), for: account)
        held[index].secret = .password("b-in-\(index)")
        try await expectAll()
        try await store.deleteSecret(for: account)
        held[index] = Held()
        try await expectAll()
      }
    }
  }
#endif
