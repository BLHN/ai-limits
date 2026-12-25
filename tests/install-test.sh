#!/bin/zsh
# Tests scripts/install.sh and the signing part of build.sh in a temporary home folder, on tiny
# stand-in apps signed ad hoc. Needs no Xcode, opens nothing, never touches the real ~/Applications.
# Usage: tests/install-test.sh    (one line per case, exit code 1 if any case fails)
set -uo pipefail
repo_dir="${0:A:h:h}"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/ai-limits-install-test.XXXXXX")" || exit 1
work_dir="${work_dir:A}"
trap 'rm -rf "$work_dir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

case_dir="$work_dir/case"               # made anew for every case
applications="$case_dir/home/Applications"
installed_app="$applications/AI Limits.app"
build_dir="$case_dir/build"
built_app="$build_dir/AI Limits.app"
old_app="$work_dir/old/AI Limits.app"   # originals to compare with
new_app="$work_dir/new/AI Limits.app"
export HOME="$case_dir/home"            # only for the scripts under test, see run
cases=0
failures=0

# make_bundle <bundle> <executable> <version>: a signed bundle whose program does nothing.
make_bundle() {
  mkdir -p "$1/Contents/MacOS"
  print -r -- $'#!/bin/sh\nexit 0' > "$1/Contents/MacOS/$2"
  chmod +x "$1/Contents/MacOS/$2"
  cat > "$1/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.ai-limits.install-test.$2</string>
  <key>CFBundleExecutable</key><string>$2</string>
  <key>CFBundleShortVersionString</key><string>$3</string>
</dict>
</plist>
EOF
  /usr/bin/codesign --force --sign - --timestamp=none "$1"
}

make_app() {
  make_bundle "$1/Contents/PlugIns/AILimitsWidget.appex" AILimitsWidget "$2" \
    && make_bundle "$1" AILimits "$2"
}

# stub <folder> <command>: a stand-in for a system command, the body comes from stdin.
stub() {
  mkdir -p "$1"
  { print -r -- '#!/bin/zsh -f'; cat; } > "$1/$2"
  chmod +x "$1/$2"
}

# begin <case>: version 1.0 is installed and running, a build of version 2.0 is ready.
begin() {
  case_name="$1"
  problems=()
  rm -rf "$case_dir"
  mkdir -p "$applications" "$build_dir" "$case_dir/faults" "$case_dir/tmp"
  ditto "$old_app" "$installed_app"
  ditto "$new_app" "$built_app"
  touch "$case_dir/calls" "$case_dir/running"
}

# run <script> [argument...]: runs a script under test. Stubs of the case come first in PATH.
# install.sh replaces the app in $HOME/Applications, so it never gets another home folder.
run() {
  if [[ -z "$work_dir" || "$HOME" != "$work_dir/case/home" ]]; then
    print -u2 "error: HOME is $HOME, not the temporary folder of this test. Nothing was run."
    exit 2
  fi
  env -i HOME="$HOME" TMPDIR="$case_dir/tmp" TEST_DIR="$work_dir" DEVELOPER_DIR="$work_dir/Xcode" \
    AI_LIMITS_BUNDLE_ID=local.ai-limits.install-test.AILimits \
    PATH="$case_dir/faults:$work_dir/stubs:/usr/bin:/bin:/usr/sbin:/sbin" \
    "$@" > "$case_dir/output" 2>&1
  exit_code=$?
}

# expect <what is wrong if it fails> <command...>
expect() {
  "${@:2}" > /dev/null 2>&1 || problems+=("$1")
}

finish() {
  (( cases += 1 ))
  if (( ${#problems} == 0 )); then
    print -r -- "ok    $case_name"
  else
    (( failures += 1 ))
    print -r -- "FAIL  $case_name: ${(j:; :)problems} [exit code $exit_code, last line: $(tail -n 1 "$case_dir/output")]"
  fi
}

is_signed() { /usr/bin/codesign --verify --deep --strict "$1"; }
differs() { ! diff -r "$1" "$2"; }
not_called() { ! grep -q "^$1 " "$case_dir/calls"; }
printed() { grep -qF -- "$1" "$case_dir/output"; }
# Hidden files count too, also those in the temporary folder.
applications_hold() { [[ "$(ls -A "$applications")" == "$1" && -z "$(ls -A "$case_dir/tmp")" ]]; }
build_dir_is_clean() {
  [[ -z "$(find "$build_dir" -mindepth 1 -maxdepth 1 ! -name 'AI Limits.app' ! -name AILimits ! -name widget)" ]]
}

# After a failed installation.
expect_untouched() {
  expect "exit code 0" test $exit_code -ne 0
  expect "the old app is gone or changed" diff -r "$old_app" "$installed_app"
  expect "the installed app has no valid signature" is_signed "$installed_app"
  expect "open was called" not_called open
  expect "something is left next to the app" applications_hold "AI Limits.app"
}

# After a successful one.
expect_installed() {
  expect "exit code $exit_code" test $exit_code -eq 0
  expect "the new app is not in place" diff -r "$new_app" "$installed_app"
  expect "the installed app has no valid signature" is_signed "$installed_app"
  expect "something is left next to the app" applications_hold "AI Limits.app"
  expect "wrong last line" test "$(tail -n 1 "$case_dir/output")" = "Installed: $installed_app"
}

# After a failed build.
expect_old_build() {
  expect "exit code 0" test $exit_code -ne 0
  expect "the previous build is gone or changed" diff -r "$old_app" "$built_app"
  expect "the build has no valid signature" is_signed "$built_app"
  expect "open was called" not_called open
  expect "something is left in the build folder" build_dir_is_clean
}

make_app "$old_app" 1.0 2> /dev/null && make_app "$new_app" 2.0 2> /dev/null \
  && is_signed "$old_app" && is_signed "$new_app" \
  || { print -u2 "error: could not make the stand-in apps"; exit 2; }

# The app and the user's session.
stub "$work_dir/stubs" pgrep <<'EOF'
[[ -e "$TEST_DIR/case/running" ]]
EOF
stub "$work_dir/stubs" osascript <<'EOF'
print -r -- "osascript $*" >> "$TEST_DIR/case/calls"
[[ -e "$TEST_DIR/case/refuses" ]] || rm -f "$TEST_DIR/case/running"
EOF
stub "$work_dir/stubs" pkill <<'EOF'
print -r -- "pkill $*" >> "$TEST_DIR/case/calls"
EOF
stub "$work_dir/stubs" open <<'EOF'
copies=("$HOME"/Applications/**/*.app(DN))
print -r -- "open $* (copies on disk: ${#copies})" >> "$TEST_DIR/case/calls"
EOF
# Xcode: "compiles" the stand-ins.
stub "$work_dir/stubs" xcrun <<'EOF'
cp "$TEST_DIR/new/AI Limits.app/Contents/MacOS/AILimits" "${@[-1]}"
EOF
stub "$work_dir/stubs" xcodebuild <<'EOF'
for argument in "$@"; do
  [[ "$argument" == CONFIGURATION_BUILD_DIR=* ]] && widget_dir="${argument#*=}"
done
ditto "$TEST_DIR/new/AI Limits.app/Contents/PlugIns/AILimitsWidget.appex" "$widget_dir/AILimitsWidget.appex"
EOF
mkdir -p "$work_dir/Xcode/usr/bin"
cp "$work_dir/stubs/xcodebuild" "$work_dir/Xcode/usr/bin/xcodebuild"

# --- scripts/install.sh: a failure leaves the old app alone ---

begin "there is no build"
rm -rf "$built_app"
run "$repo_dir/scripts/install.sh" "$build_dir"
expect_untouched
expect "the running app was asked to quit" not_called osascript
expect "the message does not name build.sh" printed "Run ./build.sh first."
finish

begin "the new build is unsigned"
rm -rf "$built_app/Contents/_CodeSignature"
run "$repo_dir/scripts/install.sh" "$build_dir"
expect_untouched
expect "the running app was asked to quit" not_called osascript
expect "it did not stop at the check of the build" printed "has no valid signature. Run ./build.sh again."
finish

begin "the widget in the new build is damaged"
print "damaged" >> "$built_app/Contents/PlugIns/AILimitsWidget.appex/Contents/MacOS/AILimitsWidget"
run "$repo_dir/scripts/install.sh" "$build_dir"
expect_untouched
expect "the running app was asked to quit" not_called osascript
expect "it did not stop at the check of the build" printed "has no valid signature. Run ./build.sh again."
finish

begin "copying fails halfway"
stub "$case_dir/faults" ditto <<'EOF'
mkdir -p "$2/Contents"
cp "$1/Contents/Info.plist" "$2/Contents/Info.plist"
print -u2 "ditto: $2/Contents/MacOS/AILimits: No space left on device"
exit 1
EOF
run "$repo_dir/scripts/install.sh" "$build_dir"
expect_untouched
expect "the running app was asked to quit" not_called osascript
finish

begin "the copy is damaged"
stub "$case_dir/faults" ditto <<'EOF'
/usr/bin/ditto "$@"
print "damaged" >> "$2/Contents/PlugIns/AILimitsWidget.appex/Contents/MacOS/AILimitsWidget"
EOF
run "$repo_dir/scripts/install.sh" "$build_dir"
expect_untouched
expect "the running app was asked to quit" not_called osascript
finish

# INT is Ctrl+C, HUP is a closed Terminal window. The copying command stops a moment after the
# installer got the signal, so a cleanup that does not wait for it leaves files behind.
for signal in INT TERM HUP; do
  begin "SIG$signal while copying"
  print "$signal" > "$case_dir/signal"
  stub "$case_dir/faults" ditto <<'EOF'
signal="$(<"$TEST_DIR/case/signal")"
kill -$signal $PPID
sleep 0.2
mkdir -p "$2/Contents"
cp "$1/Contents/Info.plist" "$2/Contents/Info.plist"
touch "$TEST_DIR/case/stopped"
kill -$signal $$
EOF
  run "$repo_dir/scripts/install.sh" "$build_dir"
  for _ in {1..40}; do
    [[ -e "$case_dir/stopped" ]] && break
    sleep 0.05
  done
  expect_untouched
  expect "the running app was asked to quit" not_called osascript
  finish
done

begin "the running app refuses to quit"
touch "$case_dir/refuses"
run "$repo_dir/scripts/install.sh" "$build_dir"
expect_untouched
expect "the exit code is not 1" test $exit_code -eq 1
expect "the message does not say that the app is running" printed "AI Limits is still running."
expect "the running app was not asked to quit" grep -q "^osascript " "$case_dir/calls"
expect "pkill was called" not_called pkill
finish

begin "the second rename fails"
stub "$case_dir/faults" mv <<'EOF'
if [[ "${@[-1]}" == "$HOME/Applications/AI Limits.app" && ! -e "$TEST_DIR/case/failed" ]]; then
  touch "$TEST_DIR/case/failed"
  print -u2 "mv: rename $1 to $2: Operation not permitted"
  exit 1
fi
exec /bin/mv "$@"
EOF
run "$repo_dir/scripts/install.sh" "$build_dir"
expect_untouched
finish

# signal_after_first_rename <signal>: later moves work again.
signal_after_first_rename() {
  print "$1" > "$case_dir/signal"
  stub "$case_dir/faults" mv <<'EOF'
/bin/mv "$@"
[[ -e "$TEST_DIR/case/signal" ]] || exit 0
signal="$(<"$TEST_DIR/case/signal")"
rm "$TEST_DIR/case/signal"
kill -$signal $PPID
EOF
}

for signal in INT TERM HUP; do
  begin "SIG$signal between the two renames"
  signal_after_first_rename $signal
  run "$repo_dir/scripts/install.sh" "$build_dir"
  expect_untouched
  finish
done

# As with "install.sh 2>&1 | tee log", where Ctrl+C ends tee too and no message can be written.
begin "SIGINT between the two renames, nobody reads the output"
signal_after_first_rename INT
run /bin/zsh -f -o pipefail -c '"$0" "$1" 2>&1 | true' "$repo_dir/scripts/install.sh" "$build_dir"
expect_untouched
finish

# Here the hidden folder has to stay: it holds the only copy of the old app.
begin "the second rename fails and the old app cannot be moved back"
stub "$case_dir/faults" mv <<'EOF'
if [[ "${@[-1]}" == "$HOME/Applications/AI Limits.app" ]]; then
  print -u2 "mv: rename $1 to $2: Operation not permitted"
  exit 1
fi
exec /bin/mv "$@"
EOF
run "$repo_dir/scripts/install.sh" "$build_dir"
kept_app="none"
for candidate in "$applications"/**/*.app(DN); do
  diff -r "$old_app" "$candidate" > /dev/null 2>&1 && kept_app="$candidate"
done
expect "exit code 0" test $exit_code -ne 0
expect "the old app is lost" is_signed "$kept_app"
expect "the message does not say where the old app is" printed "$kept_app"
expect "open was called" not_called open
finish

begin "the first install fails"
rm -rf "$applications" "$case_dir/running"
stub "$case_dir/faults" ditto <<'EOF'
mkdir -p "$2/Contents"
cp "$1/Contents/Info.plist" "$2/Contents/Info.plist"
exit 1
EOF
run "$repo_dir/scripts/install.sh" "$build_dir"
expect "exit code 0" test $exit_code -ne 0
expect "something is left in ~/Applications" applications_hold ""
expect "open was called" not_called open
finish

# --- scripts/install.sh: success ---

begin "the first install"
rm -rf "$applications" "$case_dir/running"
run "$repo_dir/scripts/install.sh" "$build_dir"
expect_installed
expect "the app was not opened" grep -qF "open $installed_app (copies on disk: 1)" "$case_dir/calls"
finish

begin "an ordinary update"
run "$repo_dir/scripts/install.sh" "$build_dir"
expect_installed
cat > "$case_dir/expected" <<EOF
osascript -e tell application id "local.ai-limits.install-test.AILimits" to quit
pkill -f $installed_app/Contents/PlugIns/AILimitsWidget.appex/Contents/MacOS/AILimitsWidget
open $installed_app (copies on disk: 1)
EOF
expect "not in order: quit, stop the old widget, open the only copy" diff "$case_dir/expected" "$case_dir/calls"
finish

# The second one comes from another clone and starts between the two renames of the first.
begin "a second installation starts during the swap"
mkdir -p "$case_dir/clone/scripts"
cp "$repo_dir/scripts/install.sh" "$case_dir/clone/scripts/install.sh"
stub "$case_dir/faults" mv <<'EOF'
/bin/mv "$@" || exit 1
[[ ! -e "$TEST_DIR/case/second-output" ]] || exit 0
"$TEST_DIR/case/clone/scripts/install.sh" "$TEST_DIR/case/build" > "$TEST_DIR/case/second-output" 2>&1
print $? > "$TEST_DIR/case/second-exit-code"
EOF
run "$repo_dir/scripts/install.sh" "$build_dir"
expect_installed
expect "the exit code of the second one is not 1" test "$(cat "$case_dir/second-exit-code")" = 1
expect "the second one does not say why it stopped" grep -qF "Another installation is running." "$case_dir/second-output"
expect "open was not called once" test "$(grep -c '^open ' "$case_dir/calls")" = 1
finish

# --- build.sh ---

begin "build.sh: signing fails while an older good build exists"
rm -rf "$built_app"
ditto "$old_app" "$built_app"
stub "$case_dir/faults" codesign <<'EOF'
if [[ " $* " == *" --sign "* && "${@[-1]}" == *.app ]]; then
  print -u2 "${@[-1]}: errSecInternalComponent"
  exit 1
fi
exec /usr/bin/codesign "$@"
EOF
run "$repo_dir/build.sh" "$build_dir"
expect_old_build
expect "it stopped before signing" printed "errSecInternalComponent"
finish

begin "build.sh: signing reports success but the bundle is damaged"
rm -rf "$built_app"
ditto "$old_app" "$built_app"
stub "$case_dir/faults" codesign <<'EOF'
/usr/bin/codesign "$@" || exit
if [[ " $* " == *" --sign "* && "${@[-1]}" == *.app ]]; then
  print "damaged" >> "${@[-1]}/Contents/MacOS/AILimits"
  touch "$TEST_DIR/case/damaged"
fi
EOF
run "$repo_dir/build.sh" "$build_dir"
expect_old_build
expect "it stopped before signing" test -e "$case_dir/damaged"
finish

begin "build.sh: an ordinary build replaces the older one"
rm -rf "$built_app"
ditto "$old_app" "$built_app"
run "$repo_dir/build.sh" "$build_dir"
expect "exit code $exit_code" test $exit_code -eq 0
expect "the build has no valid signature" is_signed "$built_app"
expect "the older build is still there" differs "$old_app" "$built_app"
expect "something is left in the build folder" build_dir_is_clean
finish

print "$cases cases, $failures failed"
exit $(( failures > 0 ))
