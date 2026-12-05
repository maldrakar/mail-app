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
    /// The types whose files run code, install something or open a location when opened.
    static let runningTypes: [UTType] = [
      .executable, .application, .applicationBundle, .applicationExtension, .unixExecutable,
      .exe, .script, .shellScript, .bundle, .pluginBundle, .framework, .systemPreferencesPane,
      .diskImage, .internetLocation, .internetShortcut, .xpcService, .spotlightImporter,
      .quickLookGenerator,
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
        kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherAttachment as String,
      ]
      try file.setResourceValues(values)
    }

    /// Asks where to save `item` (a save panel) and saves it there. A file the panel returns
    /// that exists already is one the user chose to replace (the panel asked): that file, and
    /// no other, is replaced. Returns `false` when the user cancelled.
    static func save(_ item: AttachmentItem, reader: MessageReader) async throws(AttachmentFailure)
      -> Bool
    {
      let panel = NSSavePanel()
      panel.nameFieldStringValue = item.name
      panel.canCreateDirectories = true
      panel.isExtensionHidden = false
      let response = await withCheckedContinuation { continuation in
        panel.begin { continuation.resume(returning: $0) }
      }
      guard response == .OK, let file = panel.url else { return false }
      // Taken at once: the file the user saw when they confirmed the panel.
      let replacing = FileIdentity(of: file)
      try await reader.save(item, to: file, replacing: replacing)
      return true
    }
  }
#endif
