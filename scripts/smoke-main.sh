#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: scripts/smoke-main.sh <test-host> <duration> [--if-new]

Build the newest origin/main here and run the macOS smoke test on <test-host>.

  --if-new  Exit 0 without a run when origin/main is already tested or another
            run is active. Without it, wait for the active run and then test.
EOF
}

if [ $# -lt 2 ] || [ $# -gt 3 ] || [ "${3:---if-new}" != --if-new ]; then
  usage >&2
  exit 64
fi
TEST_HOST="$1"
DURATION="$2"
IF_NEW="${3:-}"

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
STATE_DIR="$(git rev-parse --path-format=absolute --git-common-dir)/meatbox-smoke"
mkdir -p "$STATE_DIR"

exec 9>>"$STATE_DIR/runner.lock"
if [ -n "$IF_NEW" ]; then
  rc=0
  /usr/bin/lockf -s -t 0 9 || rc=$?
  if [ "$rc" -eq 75 ]; then exit 0; fi
  if [ "$rc" -ne 0 ]; then exit "$rc"; fi
else
  /usr/bin/lockf -s 9
fi

git fetch --quiet origin main 9>&-
SHA="$(git rev-parse origin/main)"
if [ -n "$IF_NEW" ] && [ -f "$STATE_DIR/tested" ] && [ "$(cat "$STATE_DIR/tested")" = "$SHA" ]; then
  exit 0
fi

record_failure() {
  local clean
  printf '%s\n' "$SHA" >"$STATE_DIR/tested"
  if [ ! -f "$STATE_DIR/clean" ]; then
    printf 'no clean run recorded\n'
    return
  fi
  clean="$(cat "$STATE_DIR/clean")"
  if [ "$clean" = "$SHA" ]; then
    printf 'same commit as last clean run (%s)\n' "$clean"
  else
    printf 'commits since last clean run (%s):\n' "$clean"
    git --no-pager log --first-parent --oneline "$clean..$SHA"
  fi
}

cleanup() {
  git worktree remove --force "$WORK/wt" 2>/dev/null || true
  python3 -c 'import shutil, sys; shutil.rmtree(sys.argv[1], ignore_errors=True)' "$WORK"
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/meatbox-smoke-main.XXXXXX")"
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

git worktree add --quiet --detach "$WORK/wt" "$SHA"

build=(/bin/bash -c '
  set -e
  cd "$1"
  cargo build --release -p meatbox-cli
  xcodebuild -quiet \
    -project Apps/Meatbox.xcodeproj \
    -scheme MeatboxMac \
    -destination "platform=macOS" \
    -derivedDataPath "$2" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    DEVELOPMENT_TEAM="" \
    PROVISIONING_PROFILE_SPECIFIER="" \
    MEATBOX_BUNDLE_PREFIX=com.meatbox \
    build
' _ "$WORK/wt" "$WORK/DerivedData")
if command -v heavy-run-turn >/dev/null; then
  build=(heavy-run-turn "meatbox-smoke-${SHA:0:7}" -- "${build[@]}")
fi
rc=0
"${build[@]}" 9>&- || rc=$?
if [ "$rc" -eq 75 ]; then
  printf 'stage=low-disk sha=%s exit=75\n' "$SHA"
  exit 75
fi
if [ "$rc" -ne 0 ]; then
  printf 'stage=build sha=%s exit=%s\n' "$SHA" "$rc"
  record_failure
  exit "$rc"
fi

REMOTE_DIR="/tmp/meatbox-main-${SHA:0:7}-$(date -u '+%Y%m%dT%H%M%SZ')"
rsync -a \
  -e 'ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=10 -o ServerAliveCountMax=3' \
  "$WORK/DerivedData/Build/Products/Debug/Meatbox.app" "$WORK/wt/scripts" "$WORK/wt/fixtures" \
  "$TEST_HOST:$REMOTE_DIR/" 9>&- || rc=$?
if [ "$rc" -ne 0 ]; then
  printf 'stage=connection sha=%s exit=%s\n' "$SHA" "$rc"
  exit "$rc"
fi

test-mac-run "$TEST_HOST" "meatbox-main-${SHA:0:7}" -- /bin/bash -c '
  set -u
  export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  unset BOMBADIL BOMBADIL_MACOS_DRIVER
  cd "$1" || exit 1
  caffeinate -u -i -d -s ./scripts/bombadil-mac.sh --disposable-account \
    --app "$1/Meatbox.app" --duration "$2" --run-limit 60s \
    --gui-wrapper "$HOME/.local/bin/bombadil-run-in-gui-session" --out "$1/out"
  camp_rc=$?
  ./scripts/bombadil-mac.sh --doctor \
    --gui-wrapper "$HOME/.local/bin/bombadil-run-in-gui-session"
  doc_rc=$?
  if [ "$camp_rc" -eq 0 ] && [ "$doc_rc" -eq 0 ]; then
    python3 -c "import shutil, sys; shutil.rmtree(sys.argv[1], ignore_errors=True)" "$1"
    exit 0
  fi
  if [ "$camp_rc" -ne 0 ]; then exit "$camp_rc"; fi
  exit "$doc_rc"
' _ "$REMOTE_DIR" "$DURATION" 9>&- || rc=$?
case "$rc" in
  0)
    printf '%s\n' "$SHA" >"$STATE_DIR/tested"
    printf '%s\n' "$SHA" >"$STATE_DIR/clean"
    printf 'stage=pass sha=%s duration=%s\n' "$SHA" "$DURATION"
    ;;
  69 | 255)
    printf 'stage=connection sha=%s exit=%s\n' "$SHA" "$rc"
    exit "$rc"
    ;;
  *)
    printf 'stage=smoke sha=%s exit=%s artifacts=%s\n' "$SHA" "$rc" "$REMOTE_DIR/out"
    record_failure
    exit "$rc"
    ;;
esac
