import MailModel
import NIOIMAP

// MARK: - Changing messages

extension IMAPConnection {
  /// Whether the server moves messages in one command (`MOVE`, RFC 6851): each message is then
  /// either moved or untouched, whatever happens to the answer.
  public var supportsMove: Bool { capabilities.contains("MOVE") }

  /// Whether the server has UIDPLUS (RFC 4315): `UID EXPUNGE` of chosen messages, and `COPYUID`
  /// naming the UIDs a copy or a move assigned.
  public var supportsUIDPlus: Bool { capabilities.contains("UIDPLUS") }

  /// Adds or removes flags and keywords of the messages with the given UIDs in the selected
  /// mailbox, keeping their other flags (`UID STORE <uids> +FLAGS.SILENT (...)` or
  /// `-FLAGS.SILENT`). UIDs that do not exist are skipped by the server.
  ///
  /// - Parameters:
  ///   - update: Whether to add or remove.
  ///   - flags: System flags.
  ///   - keywords: Keywords; each must be an IMAP atom (for example `$Forwarded`).
  ///   - uids: UID ranges, as for ``uids(in:)`` but without `UInt32.max` (it would be sent as
  ///     `*`, which matches the highest UID even below the range). More than
  ///     ``maximumRangesPerCommand`` ranges are sent in several commands.
  /// - Throws: ``IMAPError/invalidArgument(_:)`` (no flag, an invalid keyword or UID range),
  ///   ``IMAPError/noMailboxSelected``, ``IMAPError/mailboxReadOnly(_:)`` (nothing sent),
  ///   ``IMAPError/commandFailed(command:response:)``, or a connection error. After a failure
  ///   of a later command, the earlier ones took effect.
  public func storeFlags(
    _ update: FlagUpdate, flags: MessageFlags, keywords: Set<String> = [],
    uids: [ClosedRange<UInt32>]
  ) async throws {
    let list = try Self.flagList(flags, keywords: keywords)
    let groups = try Self.writeGroups(uids)
    _ = try requireWritableSelection()
    let data: StoreFlags =
      switch update {
      case .add: .add(silent: true, list: list)
      case .remove: .remove(silent: true, list: list)
      }
    for group in groups {
      try await run(.uidStore(try Self.uidSet(group), [], .flags(data)), name: "UID STORE")
    }
  }

  /// Copies the messages with the given UIDs from the selected mailbox to `path`
  /// (`UID COPY`), leaving them in place. Works on a mailbox opened read-only too.
  ///
  /// - Parameters:
  ///   - uids: UID ranges, as for ``storeFlags(_:flags:keywords:uids:)``.
  ///   - path: The target mailbox's path as returned by ``listMailboxes()``.
  /// - Returns: The UIDs the copies received, when the server reported them with `COPYUID` for
  ///   every command; `nil` otherwise (no UIDPLUS, or an answer this client cannot trust: see
  ///   ``copiedUIDs(_:requested:messageCount:)``).
  /// - Throws: ``IMAPError/invalidArgument(_:)``, ``IMAPError/noMailboxSelected``,
  ///   ``IMAPError/commandFailed(command:response:)`` (a missing target is answered
  ///   `NO [TRYCREATE]`), or a connection error.
  public func copyMessages(uids: [ClosedRange<UInt32>], to path: String) async throws
    -> CopiedUIDs?
  {
    let groups = try Self.writeGroups(uids)
    _ = try requireSelection()
    return try await transfer(groups, to: path, move: false)
  }

  /// Moves the messages with the given UIDs from the selected mailbox to `path` in one command
  /// per group of ranges (`UID MOVE`, RFC 6851): each message is either moved or untouched.
  ///
  /// - Returns: As ``copyMessages(uids:to:)``.
  /// - Throws: ``IMAPError/unsupportedByServer(_:)`` without MOVE, and the errors of
  ///   ``copyMessages(uids:to:)`` and ``IMAPError/mailboxReadOnly(_:)``. Nothing was sent when
  ///   the error says so.
  public func moveMessages(uids: [ClosedRange<UInt32>], to path: String) async throws
    -> CopiedUIDs?
  {
    let groups = try Self.writeGroups(uids)
    guard supportsMove else {
      throw IMAPError.unsupportedByServer("MOVE (RFC 6851) is needed to move in one step")
    }
    _ = try requireWritableSelection()
    return try await transfer(groups, to: path, move: true)
  }

  /// Removes for good the messages with the given UIDs that are marked `\Deleted`, and no other
  /// (`UID EXPUNGE`, RFC 4315). Mark them first with ``storeFlags(_:flags:keywords:uids:)``.
  ///
  /// A plain `EXPUNGE` is never sent: it would remove every message marked deleted, other
  /// clients' included.
  ///
  /// - Parameter uids: UID ranges, as for ``storeFlags(_:flags:keywords:uids:)``.
  /// - Throws: ``IMAPError/unsupportedByServer(_:)`` without UIDPLUS (nothing sent),
  ///   ``IMAPError/invalidArgument(_:)``, ``IMAPError/noMailboxSelected``,
  ///   ``IMAPError/mailboxReadOnly(_:)``, ``IMAPError/commandFailed(command:response:)``, or a
  ///   connection error.
  public func expunge(uids: [ClosedRange<UInt32>]) async throws {
    let groups = try Self.writeGroups(uids)
    guard supportsUIDPlus else {
      throw IMAPError.unsupportedByServer(
        "UIDPLUS (RFC 4315) is needed to remove chosen messages only")
    }
    _ = try requireWritableSelection()
    for group in groups {
      try await run(.uidExpunge(try Self.uidSet(group)), name: "UID EXPUNGE")
    }
  }

  private func requireWritableSelection() throws -> SelectedMailbox {
    let selected = try requireSelection()
    guard !selected.isReadOnly else { throw IMAPError.mailboxReadOnly(selected.path) }
    return selected
  }

  /// Runs `UID COPY` or `UID MOVE` for each group and collects the `COPYUID` codes: in the
  /// tagged OK (COPY) or in an untagged OK before the expunges (MOVE; servers may send several).
  private func transfer(_ groups: [[ClosedRange<UInt32>]], to path: String, move: Bool)
    async throws -> CopiedUIDs?
  {
    let target = mailboxName(path)
    var result: CopiedUIDs?
    var reported = true
    for group in groups {
      let messageCount = selectedMailbox?.messageCount ?? 0
      var codes: [ResponseCodeCopy] = []
      let set = try Self.uidSet(group)
      let text = try await run(
        move ? .uidMove(set, target) : .uidCopy(set, target),
        name: move ? "UID MOVE" : "UID COPY"
      ) { response in
        if case .untagged(.conditionalState(.ok(let text))) = response,
          case .uidCopy(let code)? = text.code
        {
          codes.append(code)
        }
      }
      if case .uidCopy(let code)? = text.code { codes.append(code) }
      guard reported,
        let copied = Self.copiedUIDs(codes, requested: group, messageCount: messageCount)
      else {
        reported = false
        continue
      }
      if var merged = result {
        guard merged.destinationUIDValidity == copied.destinationUIDValidity else {
          reported = false
          continue
        }
        merged.destinationUIDs.merge(copied.destinationUIDs) { first, _ in first }
        result = merged
      } else {
        result = copied
      }
    }
    return reported ? result : nil
  }

  /// The UIDs named by the `COPYUID` codes of one command over `requested` (sorted, merged), or
  /// `nil` when there is none or they cannot be trusted: codes with different UIDVALIDITYs, a
  /// source and a destination set of different sizes, more UIDs than were requested or than the
  /// mailbox holds (`messageCount`, which also bounds the work), a source UID outside
  /// `requested`, or one named twice.
  static func copiedUIDs(
    _ codes: [ResponseCodeCopy], requested: [ClosedRange<UInt32>], messageCount: Int
  ) -> CopiedUIDs? {
    guard let validity = codes.first?.destinationUIDValidity,
      codes.allSatisfy({ $0.destinationUIDValidity == validity })
    else { return nil }
    let bound = min(uidCount(requested), messageCount)
    var total = 0
    for code in codes {
      let sources = code.sourceUIDs.reduce(0) { $0 + $1.count }
      let destinations = code.destinationUIDs.reduce(0) { $0 + $1.count }
      guard sources == destinations else { return nil }
      total += sources
      guard total <= bound else { return nil }
    }
    var map: [UInt32: UInt32] = [:]
    for code in codes {
      let sources = code.sourceUIDs.lazy.flatMap {
        $0.range.lowerBound.rawValue...$0.range.upperBound.rawValue
      }
      let destinations = code.destinationUIDs.lazy.flatMap {
        $0.range.lowerBound.rawValue...$0.range.upperBound.rawValue
      }
      for (source, destination) in zip(sources, destinations) {
        guard requested.contains(where: { $0.contains(source) }), map[source] == nil else {
          return nil
        }
        map[source] = destination
      }
    }
    return CopiedUIDs(destinationUIDValidity: UInt32(validity), destinationUIDs: map)
  }

  /// `ranges` sorted, merged and cut into commands of at most ``maximumRangesPerCommand``
  /// ranges, for a command that changes messages.
  ///
  /// - Throws: ``IMAPError/invalidArgument(_:)`` when `ranges` is empty, or a range starts at 0
  ///   or reaches `UInt32.max` (sent as `*`, which matches the highest UID even when that is
  ///   below the range: a change would hit a message not asked for).
  static func writeGroups(_ ranges: [ClosedRange<UInt32>]) throws -> [[ClosedRange<UInt32>]] {
    guard !ranges.isEmpty, ranges.allSatisfy({ $0.lowerBound >= 1 }) else {
      throw IMAPError.invalidArgument("UID ranges must be non-empty and start at 1 or above")
    }
    guard ranges.allSatisfy({ $0.upperBound < UInt32.max }) else {
      throw IMAPError.invalidArgument("a change names UIDs below \(UInt32.max) only")
    }
    var builder = UIDRangeBuilder()
    for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) { builder.insert(range) }
    return groups(of: builder.ranges)
  }

  /// Whether `keyword` can be sent as a keyword by ``storeFlags(_:flags:keywords:uids:)``: an
  /// IMAP atom that is not a system flag (`$Forwarded` can, `\Seen` and `two words` cannot).
  public static func canSendKeyword(_ keyword: String) -> Bool {
    Flag.Keyword(keyword) != nil
  }

  /// The flag list of a STORE: system flags in a fixed order, then keywords sorted.
  ///
  /// - Throws: ``IMAPError/invalidArgument(_:)`` when there is none, or a keyword is not an IMAP
  ///   atom (it could not be sent as it is).
  static func flagList(_ flags: MessageFlags, keywords: Set<String>) throws -> [Flag] {
    var list: [Flag] = []
    let system: [(MessageFlags, Flag)] = [
      (.seen, .seen), (.answered, .answered), (.flagged, .flagged), (.deleted, .deleted),
      (.draft, .draft),
    ]
    for (flag, imap) in system where flags.contains(flag) { list.append(imap) }
    for keyword in keywords.sorted() {
      guard let valid = Flag.Keyword(keyword) else {
        throw IMAPError.invalidArgument("\"\(keyword)\" cannot be sent as a keyword")
      }
      list.append(.keyword(valid))
    }
    guard !list.isEmpty else { throw IMAPError.invalidArgument("no flag to store") }
    return list
  }
}
