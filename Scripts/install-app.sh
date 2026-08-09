#!/bin/zsh
set -euo pipefail

# Installs the current signed build in the user's Applications folder. Launching
# it once registers the default Launch at Login setting with macOS.
root="$(cd "$(dirname "$0")/.." && pwd)"
"$root/Scripts/build-app.sh" release
destination="$HOME/Applications/keyboard.wtf.app"
mkdir -p "$HOME/Applications"
pkill -f "$root/.build/.*/keyboard-wtf" 2>/dev/null || true
pkill -f "ORISIS-browser-automation-candidate" 2>/dev/null || true
pkill -f "$destination/Contents/MacOS/keyboard.wtf" 2>/dev/null || true

# Prefer the Applications install for Login Items / TCC. The browser-automation
# candidate previously stole SMAppService registration and made Accessibility
# look “denied” after quit/reopen because a different binary came back.
candidate="$root/dist/candidates/ORISIS-browser-automation-candidate.app"
if [[ -d "$candidate" ]]; then
  rm -rf "${candidate}.disabled" 2>/dev/null || true
  mv "$candidate" "${candidate}.disabled"
  echo "Disabled stray candidate login identity: ${candidate}.disabled"
fi

rm -rf "$destination"
ditto "$root/dist/keyboard.wtf.app" "$destination"

# IMPORTANT: do NOT run `tccutil reset Accessibility/ScreenCapture` here.
# That was wiping the user's grant after every install, so Permissions flipped
# back to denied even though they had just allowed keyboard.wtf.
# Ad-hoc rebuilds still change the code signature; if Accessibility looks wrong
# after a rebuild, toggle ONLY this copy in System Settings:
#   $destination

# Launch as a fresh menu-bar agent. `-n` avoids LaunchServices returning
# -600 when the previous ad-hoc-signed instance was just replaced.
open -n "$destination"
echo "Installed and launched: $destination"
echo "Permissions are preserved across installs. If Accessibility still shows denied after a rebuild, enable only: $destination"
