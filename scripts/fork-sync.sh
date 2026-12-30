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
#   fork-sync.sh install   back up the installed app, swap in the build, check it, roll back if unhealthy
#   fork-sync.sh push      push dev, the feature and rob to the fork (never forced)
#   fork-sync.sh rollback  put the newest backup back
set -euo pipefail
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
  xcrun clang -std=c23 -fobjc-arc -Wall -Wextra -Werror -fsanitize=address,undefined -Ilibs/switchblade_host/mac -Ilibs/ui/mac \
    tests/file_preview_mac_test.m -framework Cocoa -framework ImageIO -framework AVFoundation -framework CoreMedia \
    -framework QuickLookThumbnailing -framework UniformTypeIdentifiers -o "$ROOT/.build/file_preview_test"
  "$ROOT/.build/file_preview_test"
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

running() { "$APP/Contents/MacOS/switchblade" ctl status 2>/dev/null || true; }
field() { sed -E "s/.*\"$1\":\"?([^,\"}]*).*/\1/"; }
stop_app() {
  "$APP/Contents/MacOS/switchblade" ctl quit >/dev/null 2>&1 || true
  for _ in $(seq 50); do pgrep -qx switchblade || return 0; sleep 0.1; done
  die "Switchblade is still running; not replacing it"
}
start_app() {
  open -g -a "$APP" --args --background
  for _ in $(seq 150); do [[ "$(running)" == *'"running":true'* ]] && return 0; sleep 0.2; done
  return 1
}
restore() {
  stop_app; rm -rf "$APP"; ditto "$1" "$APP"; start_app || die "restored $1 but it did not start"
  say "restored $(basename "$1")"
}

install() {
  local new="$ROOT/.build/Switchblade.app" before after clips now_clips hotkey ver dest sig
  codesign --verify --deep --strict "$new" || die "build is not validly signed"
  before="$(running)"
  [[ "$before" != *'"visible":true'* ]] || die "the launcher is open on screen; try again later"
  clips="$(field clipboard_count <<<"$before")"; hotkey="$(field summon_hotkey <<<"$before")"
  ver="$(defaults read "$APP/Contents/Info.plist" CFBundleShortVersionString)"
  # Never write over a backup: the official app may be the only copy of that version.
  sig="$(codesign -dv "$APP" 2>&1)" || die "cannot read the installed app's signature"
  if [[ "$sig" == *TeamIdentifier=5NZ4Q7NXJ4* ]]; then dest="$BACKUPS/Switchblade.official-$ver.app"
  else dest="$BACKUPS/Switchblade.fork-$(date +%Y%m%d-%H%M%S).app"; fi
  if [ ! -e "$dest" ]; then ditto "$APP" "$dest"; codesign --verify --deep --strict "$dest" || die "backup is damaged"; fi
  say "backed up to $dest"
  stop_app
  rm -rf "$BACKUPS/data-previous"; ditto "$HOME/.config/switchblade" "$BACKUPS/data-previous/config"
  mkdir -p "$BACKUPS/data-previous/share"; chmod -R go-rwx "$BACKUPS/data-previous"
  (cd "$HOME/.local/share/switchblade" && find . -type f -print0 | cpio -0pdm --quiet "$BACKUPS/data-previous/share")
  rm -rf "$APP"; ditto "$new" "$APP"
  if ! start_app; then restore "$dest"; die "the new build did not start"; fi
  after="$(running)"; now_clips="$(field clipboard_count <<<"$after")"
  if [ -n "$clips" ] && [ "${now_clips:-0}" -lt "$clips" ]; then restore "$dest"; die "clipboard history went from $clips to ${now_clips:-0}"; fi
  if [[ "$(field summon_hotkey_bound <<<"$after")" != true ]] || { [ -n "$hotkey" ] && [ "$(field summon_hotkey <<<"$after")" != "$hotkey" ]; }; then
    restore "$dest"; die "the $hotkey shortcut did not bind"
  fi
  say "installed $(field version <<<"$after") ($(field channel <<<"$after")): $now_clips clips, $(field summon_hotkey <<<"$after") bound"
  # Keep every official build and the three newest fork builds.
  ls -1dt "$BACKUPS"/Switchblade.fork-*.app 2>/dev/null | tail -n +4 | while IFS= read -r old; do rm -rf "$old"; done
}

rollback() {
  local last; last="$(ls -1dt "$BACKUPS"/Switchblade.*.app 2>/dev/null | head -1)"
  [ -n "$last" ] || die "no backup to restore"
  restore "$last"
}

push() { git push origin dev "$FEATURE" "$MAIN"; }

case "${1:-}" in
  check|merge|build|suite|report|native|verify|install|rollback|push) "$1" ;;
  *) sed -n '2,17p' "$0"; exit 2 ;;
esac
