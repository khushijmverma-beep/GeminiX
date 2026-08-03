# ORISIS Chrome Helper (macOS)

Version **2.1.18** — adapted from the Windows keyboard.wtf Chrome Helper for ORISIS on macOS.

## What it does

Lets ORISIS act in Chrome tabs you explicitly ask it to control, using your existing Chrome window/profile. It does not open a separate automation browser.

## Install (candidate / developer flow)

1. Open ORISIS → Settings → Browser → **Install / Reconnect Helper**.
2. Click **Reveal Helper Folder**.
3. Open Chrome and go to `chrome://extensions`.
4. Enable **Developer mode**.
5. Choose **Load unpacked** and select the revealed `orisis-chrome-helper` folder.
6. Keep at least one normal `http`/`https` tab open so the helper can heartbeat.
7. Confirm Settings shows **Connected** with version `2.1.18`.

## Permissions

The extension uses `nativeMessaging`, `tabs`, `scripting`, `alarms`, `webNavigation`, `storage`, and `clipboardWrite` so it can reconnect after ORISIS/Chrome restarts, lease task-owned tabs, scan controls, highlight click targets in orange, and return structured receipts.

## Safety

- Idle until ORISIS starts a task lease.
- Does not export cookies, passwords, or API keys.
- Click highlights are non-blocking (`pointer-events: none`) and short-lived.
- DOM actions prefer the leased tab without forcing the macOS window forward except when trusted paste into rich editors is required.
