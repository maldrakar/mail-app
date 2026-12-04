import MailEngine
import Testing

@testable import MailCLI

/// The sign-in hints: the command-line client names its `--username` option, the shared hint
/// names no option.
@Suite struct PresetHintTests {
  @Test func theCommandLineHintNamesTheUserNameOption() {
    let iCloud = ProviderPreset.iCloud
    #expect(
      iCloud.commandLineSignInHint
        == "iCloud Mail needs an app-specific password (account.apple.com > Sign-In and Security > "
        + "App-Specific Passwords). The user name is the address without @icloud.com for some "
        + "accounts; try --username.")
    #expect(
      iCloud.signInHint
        == "iCloud Mail needs an app-specific password (account.apple.com > Sign-In and Security > "
        + "App-Specific Passwords). The user name is the address without @icloud.com for some "
        + "accounts.")
    for preset in ProviderPreset.all where preset.userNameHint == nil {
      #expect(preset.commandLineSignInHint == preset.signInHint)
      #expect(preset.signInHint == preset.passwordHint)
    }
    for preset in ProviderPreset.all {
      #expect(preset.signInHint?.contains("--") == false)
    }
  }
}
