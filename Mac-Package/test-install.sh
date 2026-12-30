#!/bin/bash
# Installs a CaptionCentre .pkg on a throwaway Mac (the CI runner) and checks
# everything that can be checked without DaVinci Resolve.
#   Mac-Package/test-install.sh <CaptionCentre.pkg> <output folder>
set -uo pipefail
pkg="$1"; out="$2"; mkdir -p "$out"
repo="$(cd "$(dirname "$0")/.." && pwd)"
app="/Applications/CaptionCentre.app"; bin="$app/Contents/MacOS/captioncentre"
script="$HOME/Library/Application Support/Blackmagic Design/DaVinci Resolve/Fusion/Scripts/Utility/CaptionCentre.lua"
agent="$HOME/Library/LaunchAgents/com.captioncentre.app.resolve-launcher.plist"
data="$HOME/Library/Application Support/com.captioncentre.app"
fail=0
check() { # check "what" command...
  local what="$1"; shift
  if "$@"; then echo "PASS  $what"; else echo "FAIL  $what"; fail=1; fi
}
wait_for() { # wait_for seconds command...
  local n="$1"; shift
  for _ in $(seq "$n"); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1
}
gui_running() { ps -axo command= | grep -F "$bin" | grep -vE -- "--resolve-watcher|grep" >/dev/null; }

echo "== install"
# An AutoSubs script must survive the install.
mkdir -p "$(dirname "$script")"; echo "-- autosubs" > "$(dirname "$script")/AutoSubs.lua"
check "package installs" sudo installer -pkg "$pkg" -target / -verboseR
check "app is in /Applications" test -x "$bin"
check "signature is intact" codesign --verify --deep --strict "$app"
check "built for this Mac" bash -c "lipo -archs '$bin' | grep -qw '$(uname -m)'"
check "AutoSubs script untouched" grep -q autosubs "$(dirname "$script")/AutoSubs.lua"
otool -L "$bin" | tail -n +2 | grep -vE '^[[:space:]]+(/usr/lib/|/System/|@rpath/libswift)' && { echo "FAIL  links only to system libraries"; fail=1; }
otool -l "$bin" | grep -A4 LC_BUILD_VERSION

check "licence texts included" test -s "$app/Contents/Resources/licenses/FFmpeg-LGPL-2.1.txt"

echo "== Resolve script and helper"
check "Resolve script installed" test -s "$script"
check "Resolve script belongs to the user" test -O "$script"
check "no placeholder left in it" bash -c "! grep -q '__CC_[A-Z_]*__' '$script'"
check "login helper is valid" plutil -lint "$agent"
check "login helper has no AutoSubs name" bash -c "! grep -qi autosubs '$agent'"
check "helper process is running" wait_for 10 pgrep -f -- --resolve-watcher

echo "== command line"
check "version" "$bin" --version
say -v Samantha -o "$out/speech.aiff" "Hello and welcome. This is a test of the caption centre app running on a Mac. The quick brown fox jumps over the lazy dog."
transcribe() { # transcribe <options>: a hang counts as a failure
  local name; name="cli$(echo "$*" | tr ' ' '_')"
  echo "-- $*"
  perl -e 'alarm 900; exec @ARGV' "$bin" "$out/speech.aiff" "$@" --lang en > "$out/$name.txt" 2> "$out/$name.log"
  cat "$out/$name.txt"
  check "transcribes ($*)" grep -qi "brown fox" "$out/$name.txt"
}
transcribe --model tiny.en -f srt
transcribe --model tiny.en --no-gpu -f srt
transcribe --model large-v3-turbo -f srt # the default model in the app
transcribe --model moonshine-tiny -f srt # ONNX Runtime
transcribe --model parakeet -f srt       # ONNX Runtime
transcribe --model tiny.en --diarize -f text # speaker labels, ONNX Runtime
check "speaker label present" grep -q "Speaker 1" "$out/cli--model_tiny.en_--diarize_-f_text.txt"

echo "== Resolve bridge, using the installed script"
# The helper would open the app, which then answers instead of the test client.
pkill -f -- --resolve-watcher; sleep 1
harness="$repo/AutoSubs-App/tests/bridge_harness"
check "bridge talks to the installed script" python3 -I "$harness/run_bridge_test.py" "$(which luajit)" "$script"

echo "== clicking the Resolve menu entry opens the app and connects"
# Runs the installed script with a stand-in for Resolve, as Workspace > Scripts
# > CaptionCentre does. The helper must open the app, and the app must connect.
"$bin" --resolve-watcher >/dev/null 2>&1 &
sleep 3
cat "$harness/mock_resolve_env.lua" "$script" > "$out/as-resolve.lua"
luajit "$out/as-resolve.lua" > "$out/bridge.log" 2>&1 &
bridge=$!
check "helper opens the app" wait_for 30 gui_running
check "app connects to the script" wait_for 30 grep -q "Server\] GetVersion" "$out/bridge.log"
sleep 20
screencapture -x "$out/app.png" || true
check "app stays open" gui_running
osascript -e 'tell application id "com.captioncentre.app" to quit' || true
sleep 3
open "$app"; check "opens from Finder" wait_for 20 gui_running
sleep 5; screencapture -x "$out/app2.png" || true
kill "$bridge" 2>/dev/null; cat "$out/bridge.log"
pkill -f "$bin" || true
cp -R "$data/logs" "$out/app-logs" 2>/dev/null || true
cp "$HOME/Library/Logs/DiagnosticReports/"*aptioncentre* "$out/" 2>/dev/null && { echo "FAIL  crash report found"; fail=1; }
[ "$fail" = 0 ] && echo "ALL PASSED" || echo "SOME CHECKS FAILED"
exit "$fail"
