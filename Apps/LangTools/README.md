# LangTools app

The official LangTools app for **macOS 14.6+** and **iOS 18+**. It uses the
LangTools library for multi-provider chat, agents, content cards, and voice input.
The app was previously located at `Examples/LangTools_Example`.

## Build and run

From the repository root:

```bash
git submodule update --init --recursive
swift build --package-path cli   # macOS: the CLI and LangTools Helper the app bundles
open LangTools.xcworkspace
```

The macOS build copies two things from `cli/.build/debug` into the app's
`Contents/Helpers`: the `langtools` CLI (the build fails without it) and
`LangTools Helper.app` (the build warns without it).

### LangTools Helper

Codex account sign-in and worker subagents go through the
[LangTools Helper](../../cli/README.md#menu-bar-helper-app), a menu-bar app. The macOS
app starts the bundled copy for you: **Settings → General → Codex Helper** and
**Settings → Tools → Worker Subagents** show whether it is running, with a
**Launch Helper** button. The app also offers to launch it at start-up once you have
paired, and when a request fails because it isn't running. A build without the helper
shows the install steps instead.

| Stopped | Running |
| --- | --- |
| ![Worker Subagents in Settings → Tools, showing that the LangTools Helper isn't running, with a Launch Helper button.](../../docs/images/langtools-helper-status-stopped.png) | ![The same row after Launch Helper, showing that the LangTools Helper is running.](../../docs/images/langtools-helper-status-running.png) |

`LangToolsAppUITests/testHelperStatusScreenshots` captures these against the UI-test
fixture, which never starts a real helper. The fixture only runs in the dedicated
fixture bundle, so build the UI tests with its identifier:

```bash
xcodebuild -workspace LangTools.xcworkspace -scheme LangToolsAppUITests \
  -destination 'platform=macOS' \
  -only-testing:LangToolsAppUITests/LangToolsAppUITests/testHelperStatusScreenshots \
  -resultBundlePath /tmp/HelperStatus.xcresult \
  LANGTOOLS_APP_BUNDLE_IDENTIFIER=com.reidchatham.LangTools-Example-UIFixture \
  CODE_SIGN_IDENTITY=- test
xcrun xcresulttool export attachments --path /tmp/HelperStatus.xcresult --output-path /tmp/HelperStatus
```

Select **LangToolsApp**, then My Mac or an iOS simulator/device. The standalone
project is `Apps/LangTools/LangTools.xcodeproj`. Device installation and distribution
require your signing configuration; unsigned builds are useful for compilation checks.

```bash
xcodebuild -workspace LangTools.xcworkspace -scheme LangToolsApp \
  -destination 'platform=macOS' build CODE_SIGNING_ALLOWED=NO
xcodebuild -workspace LangTools.xcworkspace -scheme LangToolsApp \
  -destination 'generic/platform=iOS Simulator' build CODE_SIGNING_ALLOWED=NO
swift test
swift test --package-path Apps/LangTools
```

`swift build` inside this directory builds the supporting modules, **not** the
application executable. Build the app using Xcode/the workspace.

## Layout

- `Sources/LangToolsApp.swift`: shared SwiftUI entry point and chat container.
- `Sources/ContentCards`: app-specific content card views.
- `Modules/Chat`: conversation services, settings, and provider integration.
- `Modules/Audio`: voice-input adapters and recording.
- `Modules/ExampleAgents`: existing calendar, reminder, and research agents.
  Its module name is retained to avoid an unrelated API rename.
- `Modules/ToolKit`: tool registration and preferences.
- `ChatUI`: separately maintained submodule; do not vendor edits into this repo.
- `Tests`: hosted identity tests, UI launch tests, and package unit tests.

The core library remains in the repository's top-level `Sources` and `Package.swift`.
No app dependencies are added to library consumers. `LangToolsApp` is the internal
app target/Swift module and package name, preventing a collision with `import LangTools`.
The built application and user-visible name are **LangTools**.

## Compatibility

The application bundle ID remains `com.reidchatham.LangTools-Example`, and the keychain
service remains `com.reidchatham.LangTools_Example`. This intentionally preserves
existing preferences, app-container identity, and credential lookup. The test bundle
IDs, signing team, deployment versions, and sandbox entitlements are also retained.
A future identifier change needs an explicit migration/distribution decision.

### Keychain access

API keys, account sessions, and the Codex helper token are kept in one Keychain item
(`LangTools.secretVault.v1`) under that service, managed by `SecretVault`
(`Modules/ToolKit/SecretVault.swift`), so the app touches the Keychain as little as possible:

- Checking which providers are configured uses an attributes-only query. It never reads
  secret data, so launching the app and drawing the model picker never prompt.
- Secret data is read only when a value is needed (for example, the first request to a
  provider), at most once per launch, and from one item, so there is at most one access
  prompt per launch instead of one per credential per read.
- Writes that would not change a value are skipped.
- On macOS the item lives in the data protection Keychain when the build is signed with a
  team (the Xcode app target is). Those items never show the "wants to use your
  confidential information" dialog. Unsigned builds fall back to the login Keychain.

Credentials saved by earlier versions as one item each are moved into the vault the first
time each one is needed, so an upgrade can prompt once for each existing credential, one
time only.

The ChatUI gitlink revision is retained while its submodule section and checkout path
move to `Apps/LangTools/ChatUI`. For existing checkouts, save any submodule changes
before switching across the move, then synchronize and initialize the new path:

```bash
git submodule sync -- Apps/LangTools/ChatUI
git submodule update --init --recursive Apps/LangTools/ChatUI
```

An obsolete local `submodule.Examples/LangTools_Example/ChatUI` configuration entry may
remain harmlessly after migration. Do not delete a leftover old submodule directory
without checking it for work. Existing Xcode bookmarks/scheme selections may need updating.

The Xcode dependency lock now matches the app's already-declared JSON.swift `main`
dependency and existing SPM lock. No dependency requirement or ChatUI revision changes.
Historical reorganization notes retain the example's old name as historical context.

## Tests and visual verification

`LangToolsApp` runs the hosted identity test. `LangToolsAppUITests` provides a launch
smoke test that asserts the LangTools title and attaches a screenshot to the result bundle:

```bash
# Replace the destination with an available simulator from `xcrun simctl list devices`.
xcodebuild -workspace LangTools.xcworkspace -scheme LangToolsApp \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' test CODE_SIGNING_ALLOWED=NO
xcodebuild -project Apps/LangTools/LangTools.xcodeproj -scheme LangToolsAppUITests \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -only-testing:LangToolsAppUITests/LangToolsAppUITests/testPromotedAppLaunch \
  -resultBundlePath /tmp/LangToolsLaunch.xcresult test CODE_SIGNING_ALLOWED=NO
```

Promotion validation: macOS and iOS Simulator builds passed; 326 core tests (five
skipped locally: one Ollama Cloud smoke test and four opt-in tool-argument benchmarks),
223 app package tests, the simulator identity test, and simulator UI smoke test passed.
The core Swift package suite is covered by repository CI (serial run with a 30-minute
job timeout; platform-heavy audio suites are skipped on CI); the app-package and hosted
Xcode checks reported here were run manually on local macOS and simulator destinations. A clean, Apple Development-signed macOS hosted-test run also
passed the identity test and an ephemeral read/write/delete smoke test against the preserved
keychain service. The smoke test does not modify stored provider credentials. Unsigned
simulator launches may still log expected missing-keychain-entitlement warnings. Existing
build warnings include a missing AccentColor and retroactive content-card conformances.

The codex-backed account-login UI tests merged from `main` target macOS (`input.click()`
requires pointer events) and are compiled only for macOS. The macOS UI-test runner currently
hangs before connecting in local CLI runs (both signed and unsigned), a pre-existing
environment limitation, so this pass validated the iOS launch test and identity tests
instead; CI does not gate the UI tests.

The [iOS launch screenshot](../../docs/images/langtools-ios-launch.png) was exported
from the passing UI test. The [macOS launch screenshot](../../docs/images/langtools-macos-launch.png)
was captured from the signed Debug app. Only branding changes here; chat layout is
otherwise unchanged. See [voice input documentation](VOICE_INPUT_README.md) for existing
audio integration.
