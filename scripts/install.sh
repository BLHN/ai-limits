#!/bin/zsh
# Installs a built "AI Limits.app" into ~/Applications and opens it.
# Usage: scripts/install.sh [build_dir]    (default: ./build next to build.sh)
set -euo pipefail
repo_dir="${0:A:h:h}"
build_dir="${1:-$repo_dir/build}"
source_app="${build_dir:A}/AI Limits.app"
target_dir="$HOME/Applications"
target_app="$target_dir/AI Limits.app"

if [[ ! -d "$source_app" ]]; then
  print -u2 "error: $source_app not found. Run ./build.sh first."
  exit 1
fi
if ! codesign --verify --deep --strict "$source_app"; then
  print -u2 "error: $source_app has no valid signature. Run ./build.sh again."
  exit 1
fi
bundle_id="$(plutil -extract CFBundleIdentifier raw "$source_app/Contents/Info.plist")"

# The new app is copied and checked here while the old one still runs. Inside ~/Applications, so
# that the swap below only renames; hidden, so that macOS does not register a second copy.
staging_dir="$target_dir/.ai-limits-install.$$"
new_app="$staging_dir/AI Limits.app"
old_app="$staging_dir/previous.app"

# Runs on every way out. An old app that waits in the folder while its place is empty goes back;
# if that fails, the folder stays, because it holds the only copy.
cleanup() {
  trap '' INT TERM HUP PIPE
  if [[ ( -e "$old_app" || -L "$old_app" ) && ! -e "$target_app" ]]; then
    if mv "$old_app" "$target_app"; then
      rm -rf "$staging_dir"
      print -u2 "error: the new app was not put in place. The previous one is back, open it again."
    else
      print -u2 "error: the previous app could not be moved back to $target_app. It is kept as $old_app"
    fi
  else
    rm -rf "$staging_dir"
  fi
}
trap cleanup EXIT
# Left alone, a signal ends zsh without the EXIT trap, or (HUP) runs it while ditto still copies.
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
trap 'exit 141' PIPE

mkdir -p "$target_dir"
# One installation at a time, from any clone: during the swap of another one, mv would put this app
# inside that one. The lock is on ~/Applications itself and ends with the process that holds it.
# macOS has no flock command; should it ever come without perl, the installer works without the lock.
exec {lock_fd}<"$target_dir"
if [[ -x /usr/bin/perl ]] && ! /usr/bin/perl -e 'open(my $dir, "<&=", $ARGV[0]) or die "$!\n"; flock($dir, 2 | 4) or die "$!\n"' $lock_fd; then
  print -u2 "error: Another installation is running. Wait for it to finish and run this again."
  exit 1
fi
mkdir "$staging_dir"
ditto "$source_app" "$new_app"
codesign --verify --deep --strict "$new_app"

# Ask a running copy to quit through Apple Events so it can save state; never force-kill it.
if pgrep -xq AILimits; then
  osascript -e "tell application id \"$bundle_id\" to quit" >/dev/null 2>&1 || true
  for _ in {1..20}; do
    pgrep -xq AILimits || break
    sleep 0.25
  done
  if pgrep -xq AILimits; then
    print -u2 "error: AI Limits is still running. Quit it from the menu bar and run this again."
    exit 1
  fi
fi

if [[ -e "$target_app" || -L "$target_app" ]]; then
  mv "$target_app" "$old_app"
fi
mv "$new_app" "$target_app"
# The old copy goes first: with two copies on disk macOS may start the old widget.
rm -rf "$staging_dir"
# A widget extension process started from the previous copy keeps running the old code,
# and macOS keeps showing its timeline. Stop it; WidgetKit starts the new one on demand.
pkill -f "$target_app/Contents/PlugIns/AILimitsWidget.appex/Contents/MacOS/AILimitsWidget" 2>/dev/null || true
open "$target_app"
print "Installed: $target_app"
