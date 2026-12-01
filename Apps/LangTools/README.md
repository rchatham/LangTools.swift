# LangTools app

The official LangTools app for **macOS 14.6+** and **iOS 18+**. It uses the
LangTools library for multi-provider chat, agents, content cards, and voice input.
The app was previously located at `Examples/LangTools_Example`.

## Build and run

From the repository root:

```bash
git submodule update --init --recursive
open LangTools.xcworkspace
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
- `Modules/ChatHistory`: persistent conversations for any LangTools host (see below).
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

## Chat history

`ChatHistory` makes stored conversations a standard feature. A host creates one
of each per process and shares them across windows:

```swift
let storage = try SwiftDataChatHistoryStorage(location: .applicationSupport(directory: "MyApp"))
let sessions = ChatSessionManager(
    storage: storage,
    hooks: .standard(networkClient: myClient, agents: myAgents)
)
let library = ChatHistoryLibrary(sessions: sessions, exporter: ChatHistoryExporter(appName: "MyApp"))

// One live session per conversation; ChatView<ChatSession> renders it.
let session = sessions.draftSession(ConversationDraft())   // stored on its first message
```

- **Storage.** `ChatHistoryStorage` has SwiftData and in-memory backends that
  share one row codec, so they behave identically. Messages are flat rows whose
  payload is the full `Message` JSON. Stores use an explicit file URL, never the
  process-wide `default.store`, and never enable CloudKit implicitly.
- **Sessions.** `ChatSession` debounces streaming saves (0.5 s, at most 2 s
  late), saves a finished send immediately, and retries a failed save without
  repeating the request. Retry, stop markers and message deletes are persisted.
- **Ownership.** `ConversationOwner` and `threadKind` let a host attach
  conversations to its own entities (Botsworth uses them for bots) and filter
  lists with `ConversationQuery`, without ChatHistory knowing what they are.
- **Settings.** `ConversationSettingsOverrides` (model, system prompt, context
  limits) apply per conversation through `ChatSettingsResolving`.
  `MessageService.requestPreparer` is the hook for compaction and memory.
- **Retention.** `ChatRetentionPolicy` defaults to keep forever. Pinned,
  `isRetentionExempt` and live conversations are never deleted. Opt-in expiry uses
  the latest of creation, title/settings/metadata/message activity and archiving. A chat
  expires only strictly before the calendar-day cutoff; archiving never shortens
  its lifetime. A failed deletion preview leaves the existing policy unchanged.
- **Export.** Markdown, plain text, and a versioned JSON document that
  `ChatHistoryLibrary.importDocument` restores losslessly.
- **Views.** `ChatHistoryListView`, `ChatHistorySettingsView` and
  `CustomSettingsTab.chatHistory(library:)`.

## Compatibility

The application bundle ID remains `com.reidchatham.LangTools-Example`, and the keychain
service remains `com.reidchatham.LangTools_Example`. This intentionally preserves
existing preferences, app-container identity, and credential lookup. The test bundle
IDs, signing team, deployment versions, and sandbox entitlements are also retained.
A future identifier change needs an explicit migration/distribution decision.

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

`testOpensOnNewChatAndBrowsesHistory` and `testHistorySettingsShowRetention` cover chat history:
the app opens on a new chat, History opens over it, and Settings shows the retention picker.
They launch with `-sampleHistory` (Debug only), which uses three in-memory sample conversations
instead of the real store. Their screenshots and video are in
[`docs/testing/chat-history-review`](../../docs/testing/chat-history-review/README.md).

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
