#!/usr/bin/env bash
# Keeps Rob's fork current with anomalyco/switchblade. Lives only on the fork's `rob` branch.
#
#   dev                      mirror of upstream/dev
#   feat/files-preview-pane  the upstream-ready feature, upstream merged in
#   rob                      feature + this tooling: what is built and installed
#
#   fork-sync.sh check     exit 0 when current, 10 when upstream has new commits
#   fork-sync.sh merge     merge upstream into the feature and that into rob; exit 3 leaves conflicts to resolve
#   fork-sync.sh verify    build, then the full suite in shards; exit 1 on any failure not in fork-known-failures.txt
#   fork-sync.sh install   back up the installed app, swap in the build, check it, roll back if unhealthy;
#                          exit 4 waits for a permission click, 5 would change signer and needs --signer-change
#   fork-sync.sh health    finish an install that exited 4
#   fork-sync.sh push      push dev, the feature and rob to the fork (never forced)
#   fork-sync.sh rollback  put the newest backup back
set -euo pipefail
shopt -s nullglob
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
FEATURE=feat/files-preview-pane
MAIN=rob
APP=/Applications/Switchblade.app
BACKUPS="$ROOT/backups"
LOGS="$ROOT/.build/sync-logs"
SIGN_ID="${SWITCHBLADE_CODESIGN_ID:-Apple Development: Robert Haisfield (6AZ2E6ULAR)}"
mkdir -p "$BACKUPS" "$LOGS"
say() { printf 'fork-sync: %s\n' "$*"; }
die() { say "$*" >&2; exit 1; }

need_clean() {
  [ -z "$(git status --porcelain --untracked-files=no)" ] || die "uncommitted changes in $ROOT; commit or stash them first"
}

check() {
  git fetch --quiet --tags upstream
  git fetch --quiet origin
  local n; n="$(git rev-list --count "$MAIN..upstream/dev")"
  if [ "$n" = 0 ]; then say "current with upstream/dev ($(git rev-parse --short upstream/dev))"; return 0; fi
  say "$n new upstream commits:"; git log --oneline -n 40 "$MAIN..upstream/dev"
  return 10
}

merge() {
  need_clean
  git switch --quiet "$FEATURE"
  git merge --no-edit upstream/dev || { say "conflicts on $FEATURE:"; git diff --name-only --diff-filter=U; return 3; }
  git switch --quiet "$MAIN"
  git merge --no-edit "$FEATURE" || { say "conflicts on $MAIN:"; git diff --name-only --diff-filter=U; return 3; }
  git branch --force dev upstream/dev
  say "merged upstream/dev $(git rev-parse --short upstream/dev)"
}

toolchain() {
  # Upstream moves its compiler pin; install-toolchain.sh checks the pinned SHA-256.
  . scripts/toolchain.sh
  [ -x ".toolchain/$BLOOD_TAG/blood" ] || scripts/install-toolchain.sh macos-arm64
}

# The version is the newest upstream release in history, so What's New never nags about a fork build.
release_version() { git describe --tags --abbrev=0 --match 'v*' upstream/production 2>/dev/null | sed 's/^v//'; }

build() {
  toolchain
  local v rc=0; v="$(release_version)"
  SWITCHBLADE_CODESIGN_ID="$SIGN_ID" SWITCHBLADE_BUNDLE_ID=anomaly.switchblade SWITCHBLADE_VERSION="${v:-0.1.0}" \
    ./scripts/build.sh >"$LOGS/build.log" 2>&1 || rc=$?
  # build.sh stamps these tracked files.
  git checkout --quiet -- src/build_info.blood src/updater/changelog_data.blood
  [ "$rc" = 0 ] || { tail -30 "$LOGS/build.log"; die "build failed"; }
  say "built $("$ROOT/.build/switchblade" --version)"
}

suite() {
  # Three shards, each on its own copy-on-write clone of the compiler store.
  . scripts/toolchain.sh
  local bin="$ROOT/.toolchain/$BLOOD_TAG/blood" d="$ROOT/.build/shards" files=() s i
  shopt -s nullglob
  while IFS= read -r i; do files+=("$i"); done < <(find src -name '*_tests.blood' -type f | sort)
  files+=(libs/ui{,_*}/*_tests.blood libs/plugin{,-*}/*_tests.blood)
  rm -rf "$d"; mkdir -p "$d"
  for s in 0 1 2; do cp -Rc .blood/store "$d/$s" & done; wait
  for s in 0 1 2; do
    local shard=(); for i in "${!files[@]}"; do [ $((i % 3)) = "$s" ] && shard+=("${files[$i]}"); done
    BLOOD_JOBS=4 nice "$bin" --db "$d/$s" --format=tty test "${shard[@]}" >"$LOGS/shard$s.log" 2>&1 &
  done
  wait
  rm -rf "$d"
  report
}

# Judges the shard logs: every shard finished, a plausible count ran, and nothing new fails.
report() {
  local s total=0 line new=""
  for s in 0 1 2; do
    line="$(grep -E 'picked=[0-9]+ .*passed=' "$LOGS/shard$s.log" | tail -1)" || true
    [ -n "$line" ] || { tail -20 "$LOGS/shard$s.log"; die "shard $s never finished"; }
    say "shard $s: $line"
    total=$((total + $(sed -E 's/.*picked=([0-9]+).*/\1/' <<<"$line")))
  done
  [ "$total" -gt 2000 ] || die "only $total tests ran"
  new="$(cat "$LOGS"/shard?.log | awk '/ \(depth [0-9]+, /{name=$0; sub(/ \(depth .*/,"",name)} /^  fail |^refused /{print name}' | sort -u | grep -vxFf scripts/fork-known-failures.txt || true)"
  [ -z "$new" ] || { say "failing tests:"; printf '%s\n' "$new"; return 1; }
  say "$total tests, no new failures"
}

native() {
  local t
  for t in file_preview_mac_test space_mac_test; do
    xcrun clang -std=c23 -fobjc-arc -Wall -Wextra -Werror -fsanitize=address,undefined -Ilibs/switchblade_host/mac -Ilibs/ui/mac \
      "tests/$t.m" -framework Cocoa -framework ImageIO -framework AVFoundation -framework CoreMedia \
      -framework QuickLookThumbnailing -framework UniformTypeIdentifiers -lsqlite3 -o "$ROOT/.build/$t"
    "$ROOT/.build/$t"
  done
}

verify() {
  # build.sh stamps version files the tests read, so it goes first; the rest is independent.
  build
  local rc=0
  # suite waits for every background job, so the native result comes back through its log.
  { native && echo native-ok; } >"$LOGS/native.log" 2>&1 &
  suite || rc=1
  wait
  tail -4 "$LOGS/native.log"
  grep -qx native-ok "$LOGS/native.log" || rc=1
  [ "$rc" = 0 ] || die "verification failed; logs in $LOGS"
  say "verified $(git rev-parse --short HEAD)"
}

# Everything that talks to the app is time-limited: a macOS permission prompt freezes it until someone clicks.
limit() {
  local secs="$1" pid dog rc=0; shift
  "$@" & pid=$!
  { sleep "$secs"; kill "$pid"; } >/dev/null 2>&1 & dog=$!
  wait "$pid" || rc=$?
  kill "$dog" 2>/dev/null || true; wait "$dog" 2>/dev/null || true
  return "$rc"
}
running() { limit 3 "$APP/Contents/MacOS/switchblade" ctl status 2>/dev/null || true; }
field() { sed -E "s/.*\"$1\":\"?([^,\"}]*).*/\1/"; }
gone() { local i; for i in $(seq "$1"); do pgrep -qx switchblade || return 0; sleep 0.1; done; return 1; }
stop_app() {
  pgrep -qx switchblade || return 0
  limit 5 "$APP/Contents/MacOS/switchblade" ctl quit >/dev/null 2>&1 || true
  gone 50 && return 0
  # Frozen before it loaded anything, so there is nothing to lose. An app that answers is never killed.
  [ -z "$(running)" ] || die "Switchblade answered but did not quit; not replacing it"
  pkill -x switchblade || true; gone 20 && return 0
  pkill -9 -x switchblade || true; gone 20 || die "Switchblade is still running; not replacing it"
}
# 0 healthy, 1 not running, 2 running but frozen (a permission prompt is waiting on this Mac's screen).
start_app() {
  open -g -a "$APP" --args --background
  local end=$((SECONDS + 40))
  while [ "$SECONDS" -lt "$end" ]; do [[ "$(running)" == *'"running":true'* ]] && return 0; sleep 0.5; done
  if pgrep -qx switchblade; then return 2; else return 1; fi
}
restore() {
  stop_app; rm -rf "$APP"; ditto "$1" "$APP"
  local rc=0; start_app || rc=$?
  [ "$rc" != 1 ] || die "restored $1 but it did not start"
  say "restored $(basename "$1")"
  [ "$rc" = 0 ] || say "it is waiting for someone to click Allow on this Mac's screen"
}

# Compares the running app with what install recorded. 0 healthy, 4 waiting for a permission click, 1 rolled back.
health() {
  [ -f "$BACKUPS/pending" ] || die "no install is waiting to be checked"
  local dest clips hotkey now now_clips
  { IFS= read -r dest; IFS= read -r clips; IFS= read -r hotkey; } <"$BACKUPS/pending"
  now="$(running)"
  if [ -z "$now" ]; then
    if pgrep -qx switchblade; then say "still waiting for someone to click Allow on this Mac's screen"; return 4; fi
    restore "$dest"; die "the new build is not running"
  fi
  now_clips="$(field clipboard_count <<<"$now")"
  if [ "${now_clips:-0}" -lt "$clips" ]; then restore "$dest"; die "clipboard history went from $clips to ${now_clips:-0}"; fi
  if [ "$(field summon_hotkey_bound <<<"$now")" != true ] || [ "$(field summon_hotkey <<<"$now")" != "$hotkey" ]; then
    restore "$dest"; die "the $hotkey shortcut did not bind"
  fi
  rm -f "$BACKUPS/pending"
  say "installed $(field version <<<"$now") ($(field channel <<<"$now")): $now_clips clips, $hotkey bound"
  # Keep every official build and the three newest fork builds.
  # Names carry the date, so they sort oldest first. Having none to prune is normal, not a failure.
  local forks=("$BACKUPS"/Switchblade.fork-*.app) i
  for ((i = 0; i < ${#forks[@]} - 3; i++)); do rm -rf "${forks[$i]}"; done
  return 0
}

install() {
  local new="$ROOT/.build/Switchblade.app" share="$HOME/.local/share/switchblade" before clips hotkey ver dest sig rc=0
  codesign --verify --deep --strict "$new" || die "build is not validly signed"
  sig="$(codesign -dv "$APP" 2>&1)" || die "cannot read the installed app's signature"
  # macOS ties folder access to the signer. Changing signer drops it, even after a rollback, and the
  # launcher stays frozen until someone clicks Allow. That needs a person at the Mac.
  if [[ "$sig" == *TeamIdentifier=5NZ4Q7NXJ4* && "${1:-}" != --signer-change ]]; then
    say "the official app is installed; switching to the fork needs someone at this Mac to click Allow (install --signer-change)"; return 5
  fi
  before="$(running)"
  [[ "$before" != *'"visible":true'* ]] || die "the launcher is open on screen; try again later"
  # clipboard.tsv is a header line and one line per clip.
  clips=$(($(wc -l <"$share/clipboard.tsv") - 1))
  hotkey=cmd+space; [ -z "$before" ] || hotkey="$(field summon_hotkey <<<"$before")"
  ver="$(defaults read "$APP/Contents/Info.plist" CFBundleShortVersionString)"
  # Never write over a backup: the official app may be the only copy of that version.
  if [[ "$sig" == *TeamIdentifier=5NZ4Q7NXJ4* ]]; then dest="$BACKUPS/Switchblade.official-$ver.app"
  else dest="$BACKUPS/Switchblade.fork-$(date +%Y%m%d-%H%M%S).app"; fi
  [ -e "$dest" ] || ditto "$APP" "$dest"
  codesign --verify --deep --strict "$dest" || die "backup is damaged"
  say "backed up to $dest"
  stop_app
  rm -rf "$BACKUPS/data-previous"; mkdir -p "$BACKUPS/data-previous"; chmod 700 "$BACKUPS/data-previous"
  ditto "$HOME/.config/switchblade" "$BACKUPS/data-previous/config"
  (cd "$share" && find . -type f -print0 | cpio -0pdm --quiet "$BACKUPS/data-previous/share")
  printf '%s\n%s\n%s\n' "$dest" "$clips" "$hotkey" >"$BACKUPS/pending"
  rm -rf "$APP"; ditto "$new" "$APP"
  start_app || rc=$?
  if [ "$rc" = 1 ]; then restore "$dest"; die "the new build did not start"; fi
  health
}

rollback() {
  # The newest fork build if there is one, else the newest official app.
  local all=("$BACKUPS"/Switchblade.official-*.app "$BACKUPS"/Switchblade.fork-*.app) last=""
  [ "${#all[@]}" = 0 ] || last="${all[${#all[@]} - 1]}"
  [ -e "$last" ] || die "no backup to restore"
  restore "$last"
}

push() { git push origin dev "$FEATURE" "$MAIN"; }

case "${1:-}" in
  check|merge|build|suite|report|native|verify|install|health|rollback|push) "$@" ;;
  *) sed -n '2,20p' "$0"; exit 2 ;;
esac
