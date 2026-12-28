# ChatHistory review media

Screenshots and video of the LangTools app's chat history, produced by the UI tests in
`Apps/LangTools/Tests/LangToolsAppUITests/LangToolsAppUITests.swift` on an iPhone 17 Pro
simulator (iOS 26.3.1). The tests launch the app with `-sampleHistory`, which gives it three
sample conversations in memory, so no real store, account or network is involved.

![The app opens on a new chat, History opens as a sheet, and picking a conversation opens it](launch-and-history.gif)

`launch-and-history.mp4` is the same recording as a video.

| File | Shows | Test |
|---|---|---|
| `launch-new-chat-light.png`, `-dark.png` | The app opens on a new chat. History is at the top right, next to Settings. | `testOpensOnNewChatAndBrowsesHistory` |
| `history-sheet-light.png`, `-dark.png` | History opens as a sheet over the chat. | same |
| `opened-from-history-light.png`, `-dark.png` | Picking a conversation closes the sheet and opens it. | same |
| `settings-history-light.png` | Settings → History, with the retention picker. | `testHistorySettingsShowRetention` |

## Regenerating

```bash
swift build --package-path cli --product langtools
xcodebuild test -workspace LangTools.xcworkspace -scheme LangToolsAppUITests \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' \
  -skipMacroValidation -skipPackagePluginValidation -parallel-testing-enabled NO \
  -only-testing:LangToolsAppUITests/LangToolsAppUITests/testOpensOnNewChatAndBrowsesHistory \
  -only-testing:LangToolsAppUITests/LangToolsAppUITests/testHistorySettingsShowRetention \
  -resultBundlePath /tmp/LangToolsHistory.xcresult
xcrun xcresulttool export attachments --path /tmp/LangToolsHistory.xcresult --output-path /tmp/LangToolsHistory
```

The export holds the named screenshots. Copy them over the files here, so old captures are
replaced. For the dark set, run `xcrun simctl ui <udid> appearance dark` first. iPad and macOS
layouts are not captured.

Xcode keeps a screen recording only for some tests, so the video comes from the simulator. Run
`xcrun simctl io <udid> recordVideo --codec h264 --force history.mp4` while
`testOpensOnNewChatAndBrowsesHistory` runs alone, stop it with Ctrl-C, then cut from the app's
first frame (about 15 s in, after install and launch):

```bash
ffmpeg -i history.mp4 -ss 15 -t 19 -vf "fps=20,scale=390:-2" -c:v libx264 -crf 30 -pix_fmt yuv420p -an launch-and-history.mp4
ffmpeg -i history.mp4 -ss 15 -t 19 -vf "fps=10,scale=300:-2:flags=lanczos,split[a][b];[a]palettegen=max_colors=96[p];[b][p]paletteuse=dither=bayer" launch-and-history.gif
```
