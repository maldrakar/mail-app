#if canImport(AppKit) && canImport(UniformTypeIdentifiers)
  import AppKit
  import CoreServices
  import Foundation
  import MailAppModel
  import UniformTypeIdentifiers

  /// Opening and saving attachments on macOS.
  ///
  /// An attachment opens from a temporary copy (``MailAppModel/MessageReader/temporaryCopy(of:)``:
  /// owner-only, mode 0600 so never executable, in the app's container), marked as quarantined
  /// with the app as the agent that received it, as mail apps do, so that Gatekeeper checks it
  /// before any code in it runs. Types that run programs or install something are not opened at
  /// all, by their extension (``MailAppModel/AttachmentNames/runsOrInstalls(_:)``) and by what
  /// the system knows of the type (``runsCode(_:)``): they can only be saved.
  @MainActor
  enum AttachmentOpening {
    /// The types whose files run code, install something or open a location when opened; and
    /// web documents (HTML, SVG, web archives, XML, which a browser may show with its style
    /// sheets), which a browser opens from `file:` with their scripts.
    static let runningTypes: [UTType] = [
      .executable, .application, .applicationBundle, .applicationExtension, .unixExecutable,
      .exe, .script, .shellScript, .bundle, .pluginBundle, .framework, .systemPreferencesPane,
      .diskImage, .internetLocation, .internetShortcut, .xpcService, .spotlightImporter,
      .quickLookGenerator, .html, .svg, .webArchive, .xml,
    ]

    /// Whether the app opens a file named `name` in its default app: not for a type that runs
    /// code (by the model's list of extensions, or because the system's type for its extension
    /// is one of ``runningTypes``).
    static func opens(_ name: String) -> Bool {
      !AttachmentNames.runsOrInstalls(name) && !runsCode(name)
    }

    /// Whether the system's type for the extension of `name` runs code, installs something or
    /// opens a location; also for an extension the system does not know.
    static func runsCode(_ name: String) -> Bool {
      let pathExtension = (name as NSString).pathExtension
      guard !pathExtension.isEmpty, let type = UTType(filenameExtension: pathExtension) else {
        return true
      }
      if type.isDynamic { return true }
      return runningTypes.contains { type.conforms(to: $0) }
    }

    /// Writes the temporary copy of `item`, quarantines it and opens it in its default app.
    static func open(_ item: AttachmentItem, reader: MessageReader) async throws(AttachmentFailure)
    {
      guard item.opensInDefaultApp, opens(item.name) else {
        throw AttachmentFailure(
          "\(item.name) was not opened: this kind of file can run programs or change settings "
            + "on this Mac. Save it instead, and open it only if you trust it.")
      }
      let file = try await reader.temporaryCopy(of: item)
      do {
        try quarantine(file)
      } catch {
        throw AttachmentFailure(
          "\(item.name) was not opened: it could not be marked as "
            + "received from outside this Mac (\(error.localizedDescription)).")
      }
      guard NSWorkspace.shared.open(file) else {
        throw AttachmentFailure("\(item.name) could not be opened: no app opens this kind of file.")
      }
    }

    /// Marks `file` as received in a mail attachment, with this app as the agent.
    static func quarantine(_ file: URL) throws {
      var file = file
      var values = URLResourceValues()
      let agent =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Mail"
      values.quarantineProperties = [
        kLSQuarantineAgentNameKey as String: agent,
        kLSQuarantineTypeKey as String: kLSQuarantineTypeEmailAttachment as String,
      ]
      try file.setResourceValues(values)
    }

    /// Asks where to save `item` (a save panel) and saves it there. Only a file that was at the
    /// chosen place when the user clicked Save, and still the same when the panel ended (so the
    /// panel asked whether to replace it, and the user said yes), is replaced
    /// (``ConfirmationNotes``). Returns `false` when the user cancelled.
    static func save(_ item: AttachmentItem, reader: MessageReader) async throws(AttachmentFailure)
      -> Bool
    {
      let panel = NSSavePanel()
      panel.nameFieldStringValue = item.name
      panel.canCreateDirectories = true
      panel.isExtensionHidden = false
      let notes = ConfirmationNotes()
      panel.delegate = notes
      let response = await withCheckedContinuation { continuation in
        panel.begin { continuation.resume(returning: $0) }
      }
      panel.delegate = nil
      guard response == .OK, let file = panel.url else { return false }
      try await reader.save(item, to: file, replacing: notes.confirmed(file))
      return true
    }
  }

  /// What a save panel's delegate sees of the place the user chose: what was there when the
  /// user clicked Save (`panel(_:userEnteredFilename:confirmed:)`, before the panel checks for
  /// an existing item and asks whether to replace it), and what was there when the panel
  /// validated the choice, just before it ended.
  @MainActor
  final class ConfirmationNotes: NSObject, NSOpenSavePanelDelegate {
    struct Note: Equatable {
      let file: URL
      let item: ConfirmedItem
    }

    private(set) var entered: Note?
    private(set) var validated: Note?

    func panel(_ sender: Any, userEnteredFilename filename: String, confirmed okFlag: Bool)
      -> String?
    {
      if okFlag, let folder = (sender as? NSSavePanel)?.directoryURL {
        let file = folder.appendingPathComponent(filename, isDirectory: false)
        entered = Note(file: file, item: ConfirmedItem(at: file))
      }
      return filename
    }

    func panel(_ sender: Any, validate url: URL) throws {
      validated = Note(file: url, item: ConfirmedItem(at: url))
    }

    /// What the user confirmed at `file`.
    func confirmed(_ file: URL) -> ConfirmedItem {
      Self.confirmed(file, entered: entered, validated: validated)
    }

    /// What the user confirmed at `file`: an item both notes saw there, the same; a folder or
    /// link either saw (refused with its own message); nothing otherwise, so that an item that
    /// appeared after the user clicked Save, or one the app could not see, is never replaced.
    static func confirmed(_ file: URL, entered: Note?, validated: Note?) -> ConfirmedItem {
      let path = file.standardizedFileURL.path
      let seen = [entered, validated].map { note -> ConfirmedItem? in
        guard let note, note.file.standardizedFileURL.path == path else { return nil }
        return note.item
      }
      if seen.contains(.notAFile) { return .notAFile }
      if let first = seen[0], first == seen[1] { return first }
      return .nothing
    }
  }
#endif
