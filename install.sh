#!/bin/bash
# CapsBlink installer: copies the files to ~/.claude/capsblink, builds the LED
# engine and wires the Claude Code hooks. Other hooks in settings.json are kept.
#
# Usage:  ./install.sh          install or update
#         ./install.sh --app    the same, plus the menu bar app in ~/Applications
#         ./install.sh remove   take the hooks out and hand the LED back

set -uo pipefail

ROOT="$HOME/.claude/capsblink"
SETTINGS="$HOME/.claude/settings.json"
SRC="$(cd "$(dirname "$0")" && pwd)"

say()  { printf '  %s\n' "$*"; }
step() { printf '\n== %s ==\n' "$*"; }
die()  { printf '\nError: %s\n' "$*" >&2; exit 1; }

[ "$(uname)" = "Darwin" ] || die "CapsBlink is macOS only"
command -v jq >/dev/null 2>&1 || die "jq is required: brew install jq"

# One hook command, written with a literal $HOME so settings.json stays portable.
cmd() {
  printf '"$HOME/.claude/capsblink/capsblink" %s 2>>"$HOME/.claude/capsblink/error.log" || true' "$1"
}

# ---------------------------------------------------------------- remove
if [ "${1:-}" = "remove" ]; then
  step "Removing"
  if [ -f "$ROOT/daemon.pid" ]; then
    kill "$(cat "$ROOT/daemon.pid")" 2>/dev/null && say "animator stopped"
    rm -f "$ROOT/daemon.pid"
  fi
  rm -f "$ROOT/sessions/"* 2>/dev/null
  [ -x "$ROOT/capsled" ] && "$ROOT/capsled" restore 2>/dev/null
  if [ -f "$SETTINGS" ]; then
    cp "$SETTINGS" "$SETTINGS.bak"
    jq 'if .hooks then .hooks |= with_entries(
          .value |= map(select((.hooks | map(.command // "") | join(" ") | contains("capsblink/capsblink")) | not))
        ) | .hooks |= with_entries(select(.value | length > 0)) else . end' \
       "$SETTINGS" > "$SETTINGS.new" && mv "$SETTINGS.new" "$SETTINGS" \
       && say "hooks removed (old file saved as settings.json.bak)"
  fi
  say "done. $ROOT is left in place, delete it by hand if you want"
  exit 0
fi

# ---------------------------------------------------------------- files
step "Installing files"
for f in capsblink capsled.c config app/CapsBlinkApp.swift app/build.sh; do
  [ -f "$SRC/$f" ] || die "missing $f next to the installer"
done
mkdir -p "$ROOT/sessions" "$ROOT/app"
install -m 755 "$SRC/capsblink" "$ROOT/capsblink"
cp "$SRC/capsled.c" "$ROOT/capsled.c"
cp "$SRC/app/CapsBlinkApp.swift" "$ROOT/app/"
install -m 755 "$SRC/app/build.sh" "$ROOT/app/build.sh"
if [ -f "$ROOT/config" ]; then
  say "keeping your existing config"
else
  cp "$SRC/config" "$ROOT/config"
  say "default config written"
fi
say "$ROOT"

# ---------------------------------------------------------------- engine
step "Building the LED engine"
clang -O2 -o "$ROOT/capsled" "$ROOT/capsled.c" -framework IOKit -framework CoreFoundation \
  || die "clang failed. Install the Command Line Tools: xcode-select --install"
say "$ROOT/capsled"

# ---------------------------------------------------------------- hooks
step "Claude Code hooks"
mkdir -p "$(dirname "$SETTINGS")"
[ -f "$SETTINGS" ] || echo '{}' > "$SETTINGS"
jq -e . "$SETTINGS" >/dev/null 2>&1 || die "$SETTINGS is not valid JSON, fix it first"
cp "$SETTINGS" "$SETTINGS.bak"
jq --arg idle "$(cmd 'start idle')" --arg work "$(cmd 'start work')" \
   --arg ask "$(cmd 'start ask')" --arg stop "$(cmd stop)" '
  def strip: map(select((.hooks | map(.command // "") | join(" ") | contains("capsblink/capsblink")) | not));
  def grp($c): {hooks: [{type: "command", command: $c, timeout: 10}]};
  def mgrp($m; $c): {matcher: $m, hooks: [{type: "command", command: $c, timeout: 10}]};
  .hooks //= {}
  | .hooks.SessionStart      = ((.hooks.SessionStart      // []) | strip) + [grp($idle)]
  | .hooks.Stop              = ((.hooks.Stop              // []) | strip) + [grp($idle)]
  | .hooks.SessionEnd        = ((.hooks.SessionEnd        // []) | strip) + [grp($stop)]
  | .hooks.UserPromptSubmit  = ((.hooks.UserPromptSubmit  // []) | strip) + [grp($work)]
  | .hooks.PostToolUse       = ((.hooks.PostToolUse       // []) | strip) + [grp($work)]
  | .hooks.PreToolUse        = ((.hooks.PreToolUse        // []) | strip) + [mgrp("AskUserQuestion"; $ask)]
  | .hooks.Notification      = ((.hooks.Notification      // []) | strip) + [grp($ask)]
  | .hooks.PermissionRequest = ((.hooks.PermissionRequest // []) | strip) + [grp($ask)]
' "$SETTINGS" > "$SETTINGS.new" || die "could not build the new settings.json"
jq -e . "$SETTINGS.new" >/dev/null || die "the result is not valid JSON, nothing was changed"
mv "$SETTINGS.new" "$SETTINGS"
N=$(jq -r '[.hooks | to_entries[] | .value[] | .hooks[] | select((.command // "") | contains("capsblink/capsblink"))] | length' "$SETTINGS")
say "wired to $N events (old file saved as settings.json.bak)"

# ---------------------------------------------------------------- app
if [ "${1:-}" = "--app" ]; then
  step "Menu bar app"
  "$ROOT/app/build.sh" || die "the app did not build"
fi

# ---------------------------------------------------------------- done
step "Check"
"$ROOT/capsblink" status
printf '\nDone. Restart Claude Code so the hooks load.\n'
printf 'See the working pulse now: %s demo\n' "$ROOT/capsblink"
printf 'Remove everything: ./install.sh remove\n\n'
