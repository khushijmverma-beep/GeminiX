# Test report

## Implemented checks

`Tests/KeyboardWtfCoreTests` covers phase/tone mapping, confirmation expiry, key redaction, OpenAI and Gemini output parsing, Gemini PCM conversion, provider defaults, Gmail safety, hotkey normalization, SQLite memory/workflow persistence, Jarvis cancellation/restart/recovery, and typed action boundaries. `Scripts/scan-secrets.sh` is suitable for local and CI secret scans.

Expected verification commands on an Xcode 16/macOS 14 machine:

```bash
bash Scripts/scan-secrets.sh
swift build -c debug
swift test
swift build -c release
bash Scripts/generate-project.sh
xcodebuild -project keyboard.wtf.xcodeproj -scheme keyboard.wtf -configuration Release archive -archivePath build/keyboard.wtf.xcarchive
```

## Actual result in this build session

On the current machine, `sw_vers` reports macOS 26.5.2, `xcode-select -p` reports `/Applications/Xcode.app/Contents/Developer`, and Swift 6.3.3 is active. Secret scanning passed. `swift test` passed 23 tests with 3 opt-in live tests skipped. `bash Scripts/build-app.sh release` passed, producing an arm64 ad-hoc-signed `.app`; `codesign --verify --deep --strict` passed. The app bundle was launched as a process smoke check. No Gemini or OpenAI key is present in the environment, so paid live API/audio tests were not attempted and no claim is made for real provider connectivity, microphone hardware, TCC permissions, or another Mac.
