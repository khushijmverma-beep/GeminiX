# Mac browser automation architecture (candidate)

## Decision

ORISIS on macOS uses the same product architecture validated on Windows at
`fce032bb1fca8d71291f9ee0c441fc6e4f1f3de0`:

```text
user request
  -> deterministic classifier (direct URL / automation / ask)
  -> BrowserAutomationCoordinator (plan → act → observe → verify)
  -> Chrome Helper 2.1.18 (MV3) via native messaging
  -> Unix-domain socket bridge to the running ORISIS app
```

This intentionally differs from the earlier Mac research preference for a
Playwright+CDP sidecar as the default. The bakeoff showed that an MV3 helper
attached to the user’s everyday Chrome profile is the better distribution path
for ordinary Mac users: existing logins, no separate automation browser, and a
packaging model Chrome already supports.

Playwright/CDP remain optional future fallbacks, not the default product path.

## Reused from Windows

- Helper protocol version `2.1.18` and fixed extension identity
- Poll/command_result framed native messaging
- Task-owned Chrome tab IDs
- prepare → orange highlight → commit
- Classifier, safety policy, verifier, semantic ranker concepts
- Loop budgets and no-progress detection
- Non-activating progress / timer popups
- Cancellation that remains authoritative even if the helper disconnects

## Redesigned for macOS

- Native host ↔ app bridge uses a per-user Unix domain socket under
  `~/Library/Application Support/keyboard.wtf/` instead of Windows named pipes
- Native host registration writes Chrome’s macOS
  `NativeMessagingHosts/wtf.keyboard.browser.json`
- Trusted paste uses Accessibility + CGEvent Cmd+V instead of Win32 SendInput
- Progress/timer HUD uses non-activating `NSPanel`s
- Swift Package / AppKit composition instead of WinForms

## Supported surface (candidate)

- Google Chrome (primary helper path)
- Existing `open_url` / `web_search` / AppleScript tab-close remain intact
- macOS 14+, Apple silicon packaging target unchanged

## Onboarding

1. Install candidate app locally (do not replace published production until verified)
2. Settings → Browser → Install / Reconnect Helper
3. Load unpacked helper in Chrome
4. Grant Accessibility for trusted paste / Mac actions; Screen Recording only for vision fallback
5. Open a normal webpage and confirm Connected

## Release boundary

This branch must not publish, deploy, replace `~/Applications/keyboard.wtf.app`
production install, update the website, or create a public release until the
user personally verifies the candidate.
