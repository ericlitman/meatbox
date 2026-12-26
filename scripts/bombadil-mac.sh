#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"
SPEC_PATH="$REPO_ROOT/scripts/bombadil/meatbox-mac.spec.ts"
RECOVERY_SPEC="$REPO_ROOT/scripts/bombadil/meatbox-mac-recovery.spec.ts"
FIXTURE_SPEC="$SCRIPT_DIR/bombadil/meatbox-mac-fixtures.spec.ts"
FIXTURE_TOOL="$SCRIPT_DIR/bombadil/mac-fixtures.py"
WALKTHROUGH_MANIFEST="$REPO_ROOT/fixtures/synthetic/walkthrough/manifest.json"
EXPECTED_BOMBADIL_VERSION="bombadil 0.9.0"
LOCAL_ENDPOINT="http://127.0.0.1:7420"
ACCOUNT_HOME="$(python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')"
TURN_SLOT="$ACCOUNT_HOME/.cache/test-mac-run/slot"

DISPOSABLE_ACCOUNT=0
DOCTOR_ONLY=0
KEYCHAIN_SYNC_ONLY=0
SPEC=""
EXPLICIT_SPEC=0
MODE=fuzz
TRACE=""
PROPERTY=""
TIME_LIMIT=""
SCREENSHOTS=0
CGEVENT=0
SWARM=1
WEB=1
MENU=1
FIXTURES_INBOX=""
APP_ARG=""
BOMBADIL_BIN="${BOMBADIL:-}"
DRIVER_BIN="${BOMBADIL_MACOS_DRIVER:-}"
GUI_WRAPPER="${BOMBADIL_GUI_WRAPPER:-}"
DURATION="2m"
RUN_LIMIT="60s"
RECOVERY_LIMIT="20s"
OUT_DIR=""

WORK_TMP=""
BOOTSTRAP_PID=""
SEED_HELPER_PID=""
SEED_FIFO_OPEN=0
BOMBADIL_PID=""
STUB_PID=""

usage() {
  cat <<'EOF'
Usage: scripts/bombadil-mac.sh [options]

Fuzz MeatboxMac or replay a trace in a fresh output directory.

Options:
  --fixtures            Run the isolated demo inbox without a service or account
  --reproduce <trace>   Replay one trace
  --shrink <trace>      Minimize a violating trace
  --spec <name>         healthy, recovery or fixtures for replay or shrink
  --property <name>     Property to shrink
  --time-limit <dur>    Optional shrink time limit
  --screenshots         Require Screen Recording (automatic if granted for replay/shrink)
  --cgevent-clicks      Use CGEvent clicks where possible for Press
  --no-swarm            Disable --swarm for fuzz campaigns
  --disposable-account  Required for healthy and recovery runs (writes the app's
                        per-user defaults, ~/.meatbox, and Application Support)
  --doctor              Run preflight checks only and exit
  --check-keychain-sync Check only that iCloud Keychain is off and exit.
                        Run it before opening any signed build
  --app <path>          Path to Meatbox.app or Meatbox.app/Contents/MacOS/Meatbox
                        (omitting builds meatbox-cli and unsigned MeatboxMac)
  --bombadil <path>     Path to bombadil CLI (default: $BOMBADIL or PATH)
  --driver <path>       Path to bombadil-macos driver (default: $BOMBADIL_MACOS_DRIVER or PATH)
  --gui-wrapper <path>  Optional GUI session wrapper (e.g. run-in-gui-session.sh)
  --duration <dur>      Campaign duration (default: 2m)
  --run-limit <dur>     Per-run duration limit (default: 60s)
  --out <dir>           Empty directory for traces and summary
                        (default: unique temp dir)
  -h, --help            Show this help message

Exit status:
  64  Over SSH without a test-mac-run turn. Nothing ran.
  75  Another run holds this Mac. Nothing ran.
EOF
}

die() {
  printf 'bombadil-mac.sh: %s\n' "$*" >&2
  exit 1
}

in_turn() {
  local pid=$$ pids=""
  while [ -n "$pid" ] && [ "$pid" -gt 1 ]; do
    pids="$pids,$pid"
    pid="$(ps -o ppid= -p "$pid" | tr -d ' ')"
  done
  [ -n "$(/usr/sbin/lsof -w -t -a -p "${pids#,}" -- "$TURN_SLOT" 2>/dev/null || true)" ]
}

take_turn() {
  if in_turn; then return 0; fi
  if [ -n "${SSH_CONNECTION:-}${SSH_CLIENT:-}${SSH_TTY:-}" ]; then
    printf 'bombadil-mac.sh: take a turn first: test-mac-run <host> <label> -- <command>\n' >&2
    exit 64
  fi
  mkdir -p "$(dirname "$TURN_SLOT")"
  exec 9>>"$TURN_SLOT"
  local rc=0 holder
  /usr/bin/lockf -s -t 0 9 || rc=$?
  if [ "$rc" -eq 75 ]; then
    holder="$(cat "$TURN_SLOT")"
    printf 'bombadil-mac.sh: busy (%s)\n' "${holder:-another run}" >&2
  fi
  if [ "$rc" -ne 0 ]; then exit "$rc"; fi
  printf 'bombadil-mac.sh since %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" >"$TURN_SLOT"
}

check_keychain_sync() {
  python3 - <<'PY'
import json
import re
import subprocess
import sys

try:
    proc = subprocess.run(
        ["/usr/sbin/otctl", "status", "--json"], capture_output=True, text=True
    )
    status = json.loads(proc.stdout)
    if proc.returncode == 0:
        sync = status["contextDump"]["self"]["stableInfo"]["user_controllable_view_status"]
    elif re.search(r"com\.apple\.security\.octagon Code=(25|56) ", status["error"]):
        sync = "DISABLED"
    else:
        sys.exit(f"cannot read iCloud Keychain status: otctl exited {proc.returncode}")
except (OSError, ValueError, KeyError, TypeError) as exc:
    sys.exit(f"cannot read iCloud Keychain status: {type(exc).__name__}")
if sync != "DISABLED":
    sys.exit("iCloud Keychain is on, so a signed build would use a real sign-in.")
PY
}

reads_shared_sign_in() {
  local entitlements
  entitlements="$(/usr/bin/codesign -d --entitlements - --xml "$1" 2>/dev/null || true)"
  [[ "$entitlements" == *".com.meatbox.enrollment<"* ]]
}

while [ $# -gt 0 ]; do
  case "$1" in
    --fixtures)
      [ -z "$SPEC" ] || die "choose one of --spec and --fixtures"
      SPEC=fixtures
      shift
      ;;
    --shrink|--reproduce)
      [ $# -ge 2 ] && [ "$MODE" = fuzz ] || die "choose one replay or shrink trace"
      MODE="${1#--}"
      TRACE="$2"
      shift 2
      ;;
    --spec|--property|--time-limit)
      [ $# -ge 2 ] && [ -n "$2" ] || die "$1 requires a value"
      case "$1" in
        --spec)
          [ -z "$SPEC" ] || die "choose one of --spec and --fixtures"
          SPEC="$2"
          EXPLICIT_SPEC=1
          ;;
        --property) PROPERTY="$2" ;;
        --time-limit) TIME_LIMIT="$2" ;;
      esac
      shift 2
      ;;
    --screenshots) SCREENSHOTS=1; shift ;;
    --cgevent-clicks) CGEVENT=1; shift ;;
    --no-swarm) SWARM=0; shift ;;
    --disposable-account)
      DISPOSABLE_ACCOUNT=1
      shift
      ;;
    --doctor)
      DOCTOR_ONLY=1
      shift
      ;;
    --check-keychain-sync)
      KEYCHAIN_SYNC_ONLY=1
      shift
      ;;
    --app)
      [ $# -ge 2 ] || { usage >&2; exit 2; }
      APP_ARG="$2"
      shift 2
      ;;
    --bombadil)
      [ $# -ge 2 ] || { usage >&2; exit 2; }
      BOMBADIL_BIN="$2"
      shift 2
      ;;
    --driver)
      [ $# -ge 2 ] || { usage >&2; exit 2; }
      DRIVER_BIN="$2"
      shift 2
      ;;
    --gui-wrapper)
      [ $# -ge 2 ] || { usage >&2; exit 2; }
      GUI_WRAPPER="$2"
      shift 2
      ;;
    --duration)
      [ $# -ge 2 ] || { usage >&2; exit 2; }
      DURATION="$2"
      shift 2
      ;;
    --run-limit)
      [ $# -ge 2 ] || { usage >&2; exit 2; }
      RUN_LIMIT="$2"
      shift 2
      ;;
    --out)
      [ $# -ge 2 ] || { usage >&2; exit 2; }
      OUT_DIR="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'bombadil-mac.sh: unknown option: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ "$MODE" != shrink ] && [ -n "$PROPERTY$TIME_LIMIT" ]; then
  die "--property and --time-limit require --shrink"
fi
if [ "$MODE" = fuzz ] && [ "$EXPLICIT_SPEC" = 1 ]; then
  die "--spec requires --reproduce or --shrink"
fi

if [ "$KEYCHAIN_SYNC_ONLY" -eq 1 ]; then
  check_keychain_sync
  printf 'iCloud Keychain is off\n'
  exit 0
fi

take_turn || exit $?

unset MEATBOX_STATE_DIR MEATBOX_URL MEATBOX_TOKEN

resolve_binaries() {
  if [ -z "$BOMBADIL_BIN" ]; then
    BOMBADIL_BIN="$(command -v bombadil 2>/dev/null || true)"
  fi
  if [ -z "$DRIVER_BIN" ]; then
    DRIVER_BIN="$(command -v bombadil-macos 2>/dev/null || true)"
  fi
}

list_meatbox_processes() {
  python3 - <<'PY'
import os
import subprocess

GLOBAL_VALUE_FLAGS = {
    "--state-dir",
    "--account",
    "--t3-environment-id",
    "--t3-thread-id",
    "--t3-project-id",
}

def by_pid(fields):
    out = subprocess.check_output(["ps", "-axo", f"pid=,{fields}="], text=True)
    rows = {}
    for line in out.splitlines():
        parts = line.strip().split(None, 1)
        if parts:
            rows[int(parts[0])] = parts[1] if len(parts) > 1 else ""
    return rows

def subcommand(comm, args):
    rest = args[len(comm):] if args.startswith(comm) else args.partition(" ")[2]
    tokens = rest.split()
    index = 0
    while index < len(tokens):
        token = tokens[index]
        if token in GLOBAL_VALUE_FLAGS:
            index += 2
        elif token.startswith("-"):
            index += 1
        else:
            return token
    return None

commands = by_pid("comm")
arguments = by_pid("args")
parents = {pid: int(ppid) for pid, ppid in by_pid("ppid").items()}
for pid, comm in commands.items():
    base = os.path.basename(comm)
    args = arguments.get(pid, comm)
    if base == "Meatbox":
        kind = "app"
    elif base == "meatbox" and subcommand(comm, args) == "serve":
        kind = "serve"
    else:
        continue
    print(f"{pid} {parents.get(pid, 0)} {kind} {args}")
PY
}

list_port_7420_listeners() {
  python3 - <<'PY'
import subprocess
import sys

try:
    proc = subprocess.run(
        ["/usr/sbin/lsof", "-w", "-nP", "-iTCP:7420", "-sTCP:LISTEN"],
        capture_output=True,
        text=True,
    )
except OSError as exc:
    print(f"lsof failed: {exc}", file=sys.stderr)
    sys.exit(2)
if proc.returncode == 0:
    print(proc.stdout, end="")
elif proc.returncode != 1 or proc.stdout.strip() or proc.stderr.strip():
    print(f"lsof exited {proc.returncode}: {proc.stderr.strip()}", file=sys.stderr)
    sys.exit(2)
PY
}

check_clean_host() {
  local procs listeners
  if [ "$SPEC" = fixtures ]; then
    local status=0
    pgrep -x Meatbox >/dev/null || status=$?
    [ "$status" -eq 1 ]
    return
  fi
  procs="$(list_meatbox_processes)" || {
    printf 'process probe failed\n' >&2
    return 1
  }
  listeners="$(list_port_7420_listeners)" || {
    printf 'port 7420 probe failed\n' >&2
    return 1
  }
  if [ -n "$procs" ]; then
    printf 'Meatbox or meatbox serve process running (pid ppid kind args):\n%s\n' "$procs" >&2
  fi
  if [ -n "$listeners" ]; then
    printf 'port 7420 listener:\n%s\n' "$listeners" >&2
  fi
  [ -z "$procs" ] && [ -z "$listeners" ]
}

check_unlocked_session() {
  python3 - <<'PY'
import os
import plistlib
import subprocess
import sys

try:
    raw = subprocess.check_output(["/usr/sbin/ioreg", "-n", "Root", "-d1", "-a"])
    data = plistlib.loads(raw)
except Exception as exc:
    print(f"failed to inspect Aqua console session: {exc}", file=sys.stderr)
    sys.exit(1)

users = data.get("IOConsoleUsers", [])
uid = os.getuid()
for user in users:
    if not isinstance(user, dict):
        continue
    on_console = user.get("kCGSSessionOnConsoleKey") is True
    login_done = user.get("kCGSessionLoginDoneKey") is True
    locked = bool(user.get("CGSSessionScreenIsLocked"))
    session_uid = user.get("kCGSSessionUserIDKey")
    uid_matches = session_uid is None or int(session_uid) == uid
    if on_console and login_done and not locked and uid_matches:
        sys.exit(0)

print(
    "unlocked Aqua console session required for current user (CGSSessionScreenIsLocked != 1)",
    file=sys.stderr,
)
sys.exit(1)
PY
}

list_system_dialogs() {
  osascript -l JavaScript - <<'JS'
ObjC.import("CoreGraphics");
const owners = new Set([
  "UserNotificationCenter",
  "CoreServicesUIAgent",
  "SecurityAgent",
  "universalAccessAuthWarn",
]);
const info = $.CGWindowListCopyWindowInfo(
  $.kCGWindowListOptionOnScreenOnly,
  $.kCGNullWindowID
);
if (!info) throw new Error("window list unavailable");
const windows = ObjC.deepUnwrap(ObjC.castRefToObject(info));
if (!windows?.length) throw new Error("window list unavailable");
windows
  .filter((w) => owners.has(w.kCGWindowOwnerName))
  .map((w) =>
    `${w.kCGWindowOwnerName} pid ${w.kCGWindowOwnerPID} ${JSON.stringify(w.kCGWindowBounds)}`
  )
  .join("\n");
JS
}

run_doctor() {
  local ok=1

  if [ "$(uname -s)" != "Darwin" ]; then
    printf 'doctor: FAIL macOS is required\n' >&2
    return 1
  fi

  if [ "$SPEC" = fixtures ]; then
    if [ ! -f "$FIXTURE_SPEC" ] || [ ! -f "$FIXTURE_TOOL" ] ||
      [ ! -f "$SCRIPT_DIR/bombadil/meatbox-mac.ts" ]; then
      printf 'doctor: FAIL missing fixture specification or assembler\n' >&2
      ok=0
    fi
  elif [ ! -f "$SPEC_PATH" ] || [ ! -f "$RECOVERY_SPEC" ] ||
    [ ! -f "$SCRIPT_DIR/bombadil/meatbox-mac.ts" ]; then
    printf 'doctor: FAIL missing healthy or recovery specification\n' >&2
    ok=0
  fi

  if [ "$SPEC" != fixtures ] && [ ! -f "$WALKTHROUGH_MANIFEST" ]; then
    printf 'doctor: FAIL missing walkthrough fixture: %s\n' "$WALKTHROUGH_MANIFEST" >&2
    ok=0
  fi

  if check_unlocked_session; then
    printf 'doctor: OK unlocked Aqua GUI session\n'
  else
    printf 'doctor: FAIL Aqua session is locked or unavailable\n' >&2
    ok=0
  fi

  if [ "$SPEC" != fixtures ] && [ -n "$APP_ARG" ] && reads_shared_sign_in "$APP_ARG"; then
    if check_keychain_sync; then
      printf 'doctor: OK iCloud Keychain is off for a signed build\n'
    else
      printf 'doctor: FAIL signed build can reach a real sign-in\n' >&2
      ok=0
    fi
  fi

  local dialogs
  if ! dialogs="$(list_system_dialogs)"; then
    printf 'doctor: FAIL cannot list on-screen windows\n' >&2
    ok=0
  elif [ -n "$dialogs" ]; then
    printf 'doctor: FAIL macOS dialog on screen:\n%s\n' "$dialogs" >&2
    ok=0
  else
    printf 'doctor: OK no macOS dialog on screen\n'
  fi

  resolve_binaries

  if [ -n "$BOMBADIL_BIN" ] && [ -x "$BOMBADIL_BIN" ]; then
    local version
    version="$("$BOMBADIL_BIN" --version 2>&1 || true)"
    if [ "$version" = "$EXPECTED_BOMBADIL_VERSION" ]; then
      printf 'doctor: OK %s (%s)\n' "$version" "$BOMBADIL_BIN"
    else
      printf 'doctor: FAIL bombadil --version printed "%s", expected "%s" (%s)\n' \
        "$version" "$EXPECTED_BOMBADIL_VERSION" "$BOMBADIL_BIN" >&2
      ok=0
    fi
  else
    printf 'doctor: FAIL bombadil CLI not found (pass --bombadil <path> or set BOMBADIL)\n' >&2
    ok=0
  fi

  if [ -n "$GUI_WRAPPER" ] && [ ! -x "$GUI_WRAPPER" ]; then
    printf 'doctor: FAIL gui wrapper is not executable (%s)\n' "$GUI_WRAPPER" >&2
    ok=0
  elif [ -n "$DRIVER_BIN" ] && [ -x "$DRIVER_BIN" ]; then
    local check_cmd=()
    if [ -n "$GUI_WRAPPER" ]; then
      check_cmd+=("$GUI_WRAPPER")
    fi
    check_cmd+=("$DRIVER_BIN" --check-access)
    local access
    if access="$(exec 9>&-; "${check_cmd[@]}")"; then
      if [[ "$access" == *"Screen Recording access granted"* ]]; then
        if [ "$MODE" != fuzz ]; then SCREENSHOTS=1; fi
      elif [ "$SCREENSHOTS" -eq 1 ]; then
        printf 'doctor: FAIL --screenshots requires Screen Recording access\n' >&2
        ok=0
      elif [ "$MODE" != fuzz ]; then
        printf 'Screen Recording unavailable, continuing without screenshots\n' >&2
      fi
      printf 'doctor: OK bombadil-macos accessibility (%s)\n' "$DRIVER_BIN"
    else
      printf 'doctor: FAIL bombadil-macos --check-access failed (grant Accessibility permission)\n' >&2
      ok=0
    fi
  else
    printf 'doctor: FAIL bombadil-macos driver not found (pass --driver <path> or set BOMBADIL_MACOS_DRIVER)\n' >&2
    ok=0
  fi

  if [ "$SPEC" = fixtures ]; then
    if check_clean_host; then
      printf 'doctor: OK no Meatbox GUI process\n'
    else
      printf 'doctor: FAIL Meatbox GUI process running or probe failed\n' >&2
      ok=0
    fi
  elif check_clean_host; then
    printf 'doctor: OK no Meatbox or meatbox serve process and port 7420 is free\n'
  else
    printf 'doctor: FAIL Meatbox process, port 7420 listener, or probe failure\n' >&2
    ok=0
  fi

  [ "$ok" -eq 1 ]
}

stop_pid() {
  local pid="$1"
  [ -n "$pid" ] || return 0
  kill -TERM "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

cleanup() {
  if [ -n "$BOMBADIL_PID" ]; then
    stop_pid "$BOMBADIL_PID"
    BOMBADIL_PID=""
  fi
  stop_pid "$STUB_PID"
  if [ "$SEED_FIFO_OPEN" -eq 1 ]; then
    exec 3>&- 2>/dev/null || true
    SEED_FIFO_OPEN=0
  fi
  if [ -n "$SEED_HELPER_PID" ]; then
    stop_pid "$SEED_HELPER_PID"
    SEED_HELPER_PID=""
  fi
  if [ -n "$BOOTSTRAP_PID" ]; then
    stop_pid "$BOOTSTRAP_PID"
    BOOTSTRAP_PID=""
  fi
  if [ -n "$WORK_TMP" ] && [ -d "$WORK_TMP" ]; then
    python3 -c 'import shutil, sys; shutil.rmtree(sys.argv[1], ignore_errors=True)' "$WORK_TMP"
  fi
}

wait_until_ready() {
  local pid="$1" log="$2" timeout="$3"
  shift 3
  local start=$SECONDS deadline=$((SECONDS + timeout))
  until "$@"; do
    if ! kill -0 "$pid" 2>/dev/null; then
      printf 'bombadil-mac.sh: process %s exited before it was ready (see %s)\n' "$pid" "$log" >&2
      return 1
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      local elapsed=$((SECONDS - start))
      printf 'bombadil-mac.sh: timed out after %ss waiting for pid %s (%s; see %s)\n' \
        "$elapsed" "$pid" "$*" "$log" >&2
      return 1
    fi
    sleep 0.25
  done
}

local_server_healthy() {
  curl -fsS --connect-timeout 2 --max-time 5 "$LOCAL_ENDPOINT/health" >/dev/null 2>&1
}

local_account_ready() {
  local_server_healthy && [ -f "$HOME/.meatbox/active" ] &&
    defaults read "$APP_BUNDLE_ID" accounts >/dev/null 2>&1
}

require_local_active_account() {
  python3 - "$HOME/.meatbox" "$LOCAL_ENDPOINT" "$APP_BUNDLE_ID" <<'PY'
import json
import plistlib
import subprocess
import sys
from pathlib import Path

state, expected, bundle = sys.argv[1:]
root = Path(state)
active = (root / "active").read_text().strip()
profile = json.loads((root / "accounts" / active / "profile.json").read_bytes())
defaults = plistlib.loads(subprocess.check_output(["defaults", "export", bundle, "-"]))
accounts = json.loads(defaults["accounts"])
if (not accounts or profile["publicUrl"] != expected or accounts[0]["endpoint"] != expected
        or accounts[0]["id"] != profile["accountId"]
        or defaults.get("managedAccount") != profile["accountId"]):
    sys.exit("CLI and managed Mac account must match on " + expected)
PY
}

check_survivors() {
  if [ "$SPEC" = fixtures ]; then
    check_clean_host
    return
  fi
  local procs deadline=$((SECONDS + 6))
  while [ "$SECONDS" -lt "$deadline" ] &&
    procs="$(list_meatbox_processes)" && [ -n "$procs" ] &&
    printf '%s\n' "$procs" | awk '$2 != 1 || $3 != "serve" { exit 1 }'; do
    sleep 0.25
  done
  check_clean_host
}

resolve_or_build_app() {
  if [ -n "$APP_ARG" ]; then
    if [ -d "$APP_ARG" ] && [ "${APP_ARG%.app}" != "$APP_ARG" ]; then
      APP_BUNDLE="$(cd -- "$APP_ARG" && pwd -P)"
      APP_EXEC="$APP_BUNDLE/Contents/MacOS/Meatbox"
    elif [ -x "$APP_ARG" ]; then
      APP_EXEC="$(cd -- "$(dirname -- "$APP_ARG")" && pwd -P)/$(basename -- "$APP_ARG")"
      APP_BUNDLE="$(cd -- "$(dirname -- "$APP_EXEC")/../.." && pwd -P)"
    else
      die "--app path is not a Meatbox.app bundle or executable: $APP_ARG"
    fi
  else
    local derived="$WORK_TMP/DerivedData"
    if [ "$SPEC" != fixtures ]; then
      printf 'Building meatbox-cli...\n'
      (cd -- "$REPO_ROOT" && cargo build --release -p meatbox-cli) 9>&-
    fi
    printf 'Building unsigned MeatboxMac...\n'
    (
      cd -- "$REPO_ROOT" && xcodebuild \
        -project Apps/Meatbox.xcodeproj \
        -scheme MeatboxMac \
        -destination 'platform=macOS' \
        -derivedDataPath "$derived" \
        CODE_SIGNING_ALLOWED=NO \
        CODE_SIGNING_REQUIRED=NO \
        CODE_SIGN_IDENTITY="" \
        DEVELOPMENT_TEAM="" \
        PROVISIONING_PROFILE_SPECIFIER="" \
        MEATBOX_BUNDLE_PREFIX=com.meatbox \
        build
    ) 9>&- >"$OUT_DIR/build.log" 2>&1 || {
      tail -n 60 "$OUT_DIR/build.log" >&2
      die "unsigned MeatboxMac build failed (see $OUT_DIR/build.log)"
    }
    APP_BUNDLE="$derived/Build/Products/Debug/Meatbox.app"
    APP_EXEC="$APP_BUNDLE/Contents/MacOS/Meatbox"
  fi

  HELPER_BIN="$APP_BUNDLE/Contents/Helpers/meatbox"
  SERVICE_BIN="$APP_BUNDLE/Contents/Helpers/MeatboxHelper.app/Contents/MacOS/meatbox"

  [ -x "$APP_EXEC" ] || die "missing Meatbox executable: $APP_EXEC"
  if [ "$SPEC" = fixtures ]; then return; fi
  [ -x "$HELPER_BIN" ] || die "missing embedded helper binary: $HELPER_BIN"
  [ -x "$SERVICE_BIN" ] || die "missing embedded service binary: $SERVICE_BIN"
  APP_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' \
    "$APP_BUNDLE/Contents/Info.plist")" || die "cannot read CFBundleIdentifier from $APP_BUNDLE"
}

seed_requests() {
  require_local_active_account || die "refusing to seed outside the local server"
  python3 - "$HELPER_BIN" "$WALKTHROUGH_MANIFEST" "$WORK_TMP" "$OUT_DIR" <<'PY'
import json
import re
import secrets
import subprocess
import sys
from pathlib import Path

helper = sys.argv[1]
chart, work, out = map(Path, sys.argv[2:])

def cli(*args):
    return json.loads(subprocess.check_output([helper, *args]))

def manifest(name, question, choices, summary=None, attachments=None):
    presentation = {"question": question, "threadUrl": f"https://inbox.example.invalid/t/{name}"}
    if summary:
        presentation["summary"] = summary
    data = {
        "project": "local", "presentation": presentation,
        "interaction": {"kind": "choice", "allowCustomResponse": False, "optionalScopes": [],
                        "choices": [{"id": key, "label": label, "effect": effect,
                                     "attachmentIds": ids} for key, label, effect, ids in choices]},
    }
    if attachments:
        data["evidence"] = {"attachments": attachments}
    path = work / (name + ".json")
    path.write_text(json.dumps(data))
    return path

brief = work / "ui-brief-a12b34.html"
brief.write_text("""<!doctype html><meta charset="utf-8"><title>Synthetic Layout Proof</title>
<style>body {font: 18px system-ui} h1 {margin-bottom: 180vh}</style>
<h1>Synthetic Layout Proof Top</h1><h2>Synthetic Layout Proof Bottom</h2>""")
review = manifest("review", "Review the synthetic release checklist before publishing?", [
    ("ready", "Looks ready", "Mark the synthetic release checklist ready.", []),
    ("hold", "Hold for edits", "Keep the synthetic checklist open for revisions.", []),
])
evidence = manifest("evidence", "Inspect the synthetic layout proof?", [
    ("approve", "Approve synthetic layout", "Approve synthetic layout", ["brief"]),
    ("flag", "Flag layout issue", "Flag layout issue", []),
], "Review the layout. Verify synthetic layout token BMB-BG-42.", [
    {"id": "brief", "path": brief.name},
    {"id": "bars", "path": str(chart.with_name("bars.png")), "widthPx": 240, "heightPx": 120,
     "accessibleDescription": "Bombadil evidence image with three blue bars"},
])
opened = cli("list", "--state", "open", "-p", "local")["requests"]
tagged = re.compile(r"Record the disposable Bombadil answer\? \[bmb-[0-9a-f]{8}\]")
disposable = manifest("disposable", next(
    (row["question"] for row in opened if tagged.fullmatch(row["question"])),
    f"Record the disposable Bombadil answer? [bmb-{secrets.token_hex(4)}]"), [
    ("cobalt", "Record cobalt", "Record cobalt", []),
    ("amber", "Record amber", "Record amber", []),
])
ids = {}
for name, path in dict(walkthrough=chart, review=review, evidence=evidence,
                       disposable=disposable).items():
    spec = json.loads(path.read_bytes())
    cli("check", "--file", path, "-p", "local")
    for row in opened:
        if row["question"] != spec["presentation"]["question"]:
            continue
        receipt = cli("get", row["requestId"])
        request = receipt["request"]
        if request["revision"]["state"] != "open":
            continue
        if (request["presentation"]["question"] != row["question"]
                or request["interaction"] != spec["interaction"]):
            sys.exit("Unexpected open fixture: " + name)
        break
    else:
        receipt = cli("ask", "--file", path, "-p", "local", "--harness", "standalone", "--poll")
    ids[name] = receipt["request"]["identity"]["requestId"]
    (out / f"seed-{name}.json").write_text(json.dumps(receipt))
(out / "seed-ids.json").write_text(json.dumps(ids))
PY
}

readback() {
  if ! require_local_active_account; then
    printf 'bombadil-mac.sh: refusing to read outside the local server\n' >&2
    return 1
  fi
  python3 - "$HELPER_BIN" "$OUT_DIR" <<'PY'
import json
import subprocess
import sys
from pathlib import Path

out = Path(sys.argv[2])
ids = json.loads((out / "seed-ids.json").read_bytes())
results = {name: json.loads(subprocess.check_output([sys.argv[1], "get", request_id]))
           for name, request_id in ids.items()}
(out / "post-run-readback.json").write_text(json.dumps(results))
PY
}

with_seed_helper() {
  local fifo="$WORK_TMP/$1.fifo" log="$OUT_DIR/$1-server.log" rc=0
  mkfifo "$fifo" || return 1
  exec 3<>"$fifo"
  SEED_FIFO_OPEN=1
  "$SERVICE_BIN" serve --managed --exit-on-stdin-eof <"$fifo" 3>&- 9>&- >/dev/null 2>"$log" &
  SEED_HELPER_PID=$!
  wait_until_ready "$SEED_HELPER_PID" "$log" 20 local_server_healthy || rc=1
  if [ "$rc" -eq 0 ]; then
    "$1" || rc=1
  fi
  exec 3>&-
  SEED_FIFO_OPEN=0
  stop_pid "$SEED_HELPER_PID"
  SEED_HELPER_PID=""
  if ! check_survivors; then
    printf 'bombadil-mac.sh: Meatbox process or port 7420 listener remained after %s\n' "$1" >&2
    rc=1
  fi
  return "$rc"
}

bootstrap_and_seed() {
  defaults write "$APP_BUNDLE_ID" localServiceStopped -bool false

  local has_account=0
  if [ -f "$HOME/.meatbox/active" ] && [ -d "$HOME/.meatbox/server" ] &&
    defaults read "$APP_BUNDLE_ID" accounts >/dev/null 2>&1; then
    has_account=1
  fi

  if [ "$has_account" -eq 0 ]; then
    printf 'Bootstrapping disposable local Meatbox account...\n'
    if [ -n "$GUI_WRAPPER" ]; then
      "$GUI_WRAPPER" /usr/bin/env "T3CODE_HOME=$WORK_TMP/no-t3" "$APP_EXEC" \
        9>&- </dev/null >/dev/null 2>"$OUT_DIR/bootstrap.log" &
    else
      /usr/bin/env "T3CODE_HOME=$WORK_TMP/no-t3" "$APP_EXEC" \
        9>&- </dev/null >/dev/null 2>"$OUT_DIR/bootstrap.log" &
    fi
    BOOTSTRAP_PID=$!

    wait_until_ready "$BOOTSTRAP_PID" "$OUT_DIR/bootstrap.log" 60 local_account_ready
    if [ "$SPEC" = healthy ]; then seed_requests; fi

    stop_pid "$BOOTSTRAP_PID"
    BOOTSTRAP_PID=""
    check_survivors || die "Meatbox process or port 7420 listener remained after bootstrap"
  elif [ "$SPEC" = healthy ]; then
    printf 'Seeding synthetic requests into disposable local server...\n'
    with_seed_helper seed_requests || die "seeding synthetic requests failed"
  fi
}

start_recovery_stub() {
  python3 - "$OUT_DIR/recovery-stub.jsonl" 9>&- <<'PY' &
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import urlsplit

class Stub(BaseHTTPRequestHandler):
    def respond(self):
        path = urlsplit(self.path).path
        healthy = self.command == "GET" and path == "/health"
        status = 200 if healthy else 404
        print(json.dumps(dict(ts_ms=time.time_ns() // 1000000, method=self.command, path=path,
                              has_auth="Authorization" in self.headers, status=status)),
              file=log, flush=True)
        body = b'{"app":"Meatbox","schemaVersion":1,"endpoint":"http://127.0.0.1:7420"}'
        self.send_response_only(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body) if healthy else 0))
        self.end_headers()
        if healthy:
            self.wfile.write(body)

    do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = do_HEAD = do_OPTIONS = respond

with open(sys.argv[1], "w") as log, HTTPServer(("127.0.0.1", 7420), Stub) as server:
    server.serve_forever()
PY
  STUB_PID=$!
  wait_until_ready "$STUB_PID" "$OUT_DIR/recovery-stub.jsonl" 20 local_server_healthy
}

summarize_traces() {
  python3 - "$BOMBADIL_BIN" "$OUT_DIR" 9>&- <<'PY'
import collections
import json
import re
import subprocess
import sys
from pathlib import Path

bombadil_bin, out_dir = sys.argv[1:]
out = Path(out_dir)
seeded = json.loads((out / "seed-disposable.json").read_bytes())
seeded = re.fullmatch(r"Record the disposable Bombadil answer\? \[(bmb-[0-9a-f]{8})\]",
                      seeded["request"]["presentation"]["question"])
if not seeded:
    sys.exit("Unexpected seeded disposable question")
seed_tag = seeded[1]
recovery = out / "meatbox-mac-recovery.bin"
healthy = sorted(set(out.glob("meatbox-mac*.bin")) - {recovery})
paths = healthy + ([recovery] if recovery.exists() else [])
runs = len(paths)
total_states = total_steps = max_visible_windows = 0
action_counts = collections.Counter()
violation_counts = collections.Counter()
chaos = set()
sections = dict(to_answer="To answer", answered="Answered", reference="Reference", all="All")
coverage = dict.fromkeys((
    "inbox", "settings", "search", "filters", "decision_card", "html_brief", "attachment",
    "card_submission", "answered_history", "setup", "error_recovery", "retry_banner",
    "type_text", "search_reset", "cobalt_enables_send", "send_receipt", "brief_expand",
    "brief_done", "menu_inbox", "menu_settings", "window_raise", "window_close",
    *("filter_" + key for key in sections), "chaos_press",
), False)

def readback_matches():
    ids = json.loads((out / "seed-ids.json").read_bytes())
    cards = json.loads((out / "post-run-readback.json").read_bytes())
    if set(ids) != {"walkthrough", "review", "evidence", "disposable"}:
        return False
    for key, request_id in ids.items():
        request = cards[key]["request"]
        if request["identity"]["requestId"] != request_id:
            return False
        if request["revision"]["state"] != ("answered" if key == "disposable" else "open"):
            return False
    outcome = cards["disposable"].get("outcome") or {}
    answer = outcome.get("submission", {}).get("answer", {})
    return outcome.get("kind") == "answered" and answer.get("selectedChoiceId") == "cobalt"

def identity_times():
    times = []
    for line in (out / "recovery-stub.jsonl").read_text().splitlines():
        row = json.loads(line)
        path = row["path"].partition("?")[0]
        if path in ("/v1/sync", "/v1/sync/snapshot"):
            return []
        if row["method"] == "POST" and path == "/v1/identity":
            if row["has_auth"] is not False or row["status"] != 404:
                return []
            times.append(row["ts_ms"])
    return times

def correlated(start, end, times):
    return any(times[0] <= start < retry <= end and retry - times[0] < 15000
               for retry in times[1:])

setup_steps = [
    ("settings", "setup", "chooser"), ("chooser", "other", "other"),
    ("other", "back", "chooser"), ("chooser", "inbox", "inbox"),
]

for path in paths:
    is_recovery = path == recovery
    before = pending = None
    baseline = []
    menu = menu_origin = ""
    stepped = None
    background = inline_web = scrolled = expanded = False
    selected = sent = raised = False
    queue_known = False
    name = "banner" if is_recovery else "surface"
    setup_step = 0
    clean = True
    if is_recovery:
        retry = False
        times = identity_times()
    with subprocess.Popen([bombadil_bin, "trace", "--json", path],
                          stdout=subprocess.PIPE, text=True) as trace:
        for line in trace.stdout:
            rec = json.loads(line)
            meta = rec.get("metadata")
            if meta is None:
                err = rec.get("error")
                if isinstance(err, dict) and err.get("kind") == "time_limit":
                    continue
                sys.exit(f"Unexpected Bombadil trace record in {path}: {err}")
            state = meta.get("state")
            if not isinstance(state, dict):
                sys.exit(f"Missing Bombadil state in {path}")
            after = next((s.get("value") for s in meta.get("snapshots") or []
                          if s.get("name") == name), None)
            if not isinstance(after, dict):
                sys.exit(f"Missing {name} snapshot in {path}")
            controls = "retryControls" if is_recovery else "controls"
            raw = next((s.get("value") for s in meta["snapshots"] if s.get("name") == controls), None)
            if not isinstance(raw, dict):
                sys.exit(f"Missing {controls} snapshot in {path}")
            after = {**raw, **after}
            queue_known = queue_known or after.get("queueKnown") is True
            after["queueKnown"] = queue_known
            total_states += 1
            windows = sum(not w.get("minimized") for w in state["windows"])
            max_visible_windows = max(max_visible_windows, windows)
            for violation in meta.get("violations") or []:
                clean = False
                violation_counts[violation["name"]] += 1
            action = meta.get("action")
            tag = next(iter(action)) if isinstance(action, dict) else action
            if action is not None:
                total_steps += 1
                action_counts[tag] += 1
            applied = (before is not None and action is not None
                       and meta.get("not_applied") is None and not state.get("actionError"))
            args = action[tag] if applied and isinstance(action, dict) else {}
            target = args.get("path")
            timestamp = meta["timestamp"] // 1000
            if not applied:
                pending = None
                menu = ""
                raised = False
            elif tag != "Wait":
                pending = None
                if is_recovery:
                    if (tag == "Press" and before["attempt"] and before["ready"]
                            and target and target == before["path"]):
                        pending = previous_time
                else:
                    if tag == "Press" and target and before.get("exploring") is True:
                        for item in before["chaosControls"]:
                            if item["path"] == target:
                                chaos.add(f'{item["role"]} {item["label"]}'.strip())
                                coverage["chaos_press"] = True
                    control = next((key for key, p in before["paths"].items() if p == target), None)
                    if tag != "CloseWindow":
                        raised = False
                    if control:
                        pending = before, tag, control, args
                    if tag != "Press" or control not in ("menu_inbox", "menu_settings"):
                        menu = ""
            if is_recovery:
                if (pending is not None and after["ready"] and after["canRetry"]
                        and after["responsive"]
                        and state.get("responsive") is True and state.get("running") is True
                        and correlated(pending, timestamp, times)):
                    retry = True
                    pending = None
            else:
                screen = after["screen"]
                coverage["inbox"] |= screen == "inbox"
                coverage["settings"] |= screen == "settings"
                coverage["attachment"] |= screen == "evidence" and after["image"]
                inline_web |= screen == "evidence" and after["inlineWeb"]
                background |= screen == "evidence" and after["token"]
                if pending:
                    origin, kind, control, params = pending
                    source = origin["screen"]
                    trigger = origin["trigger"]
                    pressed = control if kind == "Press" else None
                    if source == screen == "inbox" and control == "field":
                        value = params.get("text") if kind == "TypeText" else params.get("value")
                        if trigger == "search" and kind == "TypeText":
                            baseline = origin["rows"]
                        if (value and after["query"] == value and origin["query"] != value
                                and kind in ("TypeText", "SetValue")):
                            coverage["type_text"] |= kind == "TypeText"
                            coverage["search"] |= (trigger == "search" and kind == "TypeText"
                                                   and value == "zzmeatboxnomatch"
                                                   and after["noMatches"] and not after["rows"])
                    if (trigger == "reset" and pressed == "clear" and source == screen == "inbox"
                            and origin["query"] and not after["query"] and not after["noMatches"]
                            and baseline and len(after["rows"]) >= len(baseline)
                            and set(baseline).issubset(after["rows"])):
                        coverage["search_reset"] = True
                    if source == "inbox":
                        coverage["filters"] |= pressed == "filters" and screen == "filters"
                        if pressed in ("evidence", "walkthrough", "review", "disposable"):
                            coverage["decision_card"] |= screen == pressed
                        if (sent and pressed == "history" and screen == "receipt"
                                and after["cobalt"] and after["tag"] == seed_tag):
                            coverage["answered_history"] = coverage["send_receipt"] = True
                    if (source == "filters" and screen == "inbox" and pressed == trigger
                            and pressed in sections and after["scope"] == sections[pressed]):
                        title = sections[pressed]
                        headings = set(after["headings"])
                        rows = len(after["rows"])
                        if pressed == "all":
                            restored = after["rows"]
                            result = (origin["scope"] not in ("", "All") and after["consistent"]
                                      and len(origin["baseline"]) > 0
                                      and set(origin["baselineHeadings"]) <= headings
                                      and all(row in restored or (row == "disposable" and sent
                                                                  and "history" in restored)
                                              for row in origin["baseline"]))
                        else:
                            result = after["consistent"] and (
                                (rows > 0 and headings == {title}) or
                                (pressed == "reference" and not rows and after["noMatches"]))
                        coverage["filter_" + pressed] |= result
                    if pressed in ("file", "app") and screen == "menu":
                        menu, menu_origin = pressed, source
                    if source == "menu" and trigger == pressed:
                        if (pressed == "menu_inbox" and menu == "file" and menu_origin != "inbox"
                                and screen == "inbox"):
                            coverage[pressed] = True
                        if pressed == "menu_settings" and menu == "app" and screen == "settings":
                            coverage[pressed] = True
                    if source == "settings" and control == "window":
                        if kind == "RaiseWindow" and trigger == "window_raise":
                            raised = screen == "settings" and after["raised"]
                            coverage[trigger] |= raised
                        if (kind == "CloseWindow" and trigger == "window_close" and raised
                                and all(w.get("title") != "Settings"
                                        for w in state.get("windows") or [])):
                            coverage[trigger] = True
                    if (kind == "Scroll" and control == "web" and source == screen == "sheet"
                            and origin["position"] and after["position"]
                            and origin["position"] != after["position"]):
                        scrolled = True
                    if (source == "evidence" and pressed == trigger == "expand"
                            and screen == "sheet"):
                        expanded = coverage["brief_expand"] = True
                    if (source == "sheet" and pressed == trigger == "done"
                            and screen == "evidence"):
                        coverage["brief_done"] = True
                        coverage["html_brief"] |= background and inline_web and expanded and scrolled
                    if (source == screen == "disposable" and pressed == trigger == "cobalt"
                            and not origin["cobalt"] and not origin["amber"] and after["cobalt"]
                            and not after["amber"] and after["send"]
                            and after["tag"] == seed_tag):
                        selected = coverage["cobalt_enables_send"] = True
                    if (source == "disposable" and pressed == trigger == "send" and selected
                            and origin["cobalt"] and not origin["amber"]
                            and origin["tag"] == seed_tag):
                        receipt = (screen == "receipt" and after["cobalt"]
                                   and after["tag"] == seed_tag)
                        expected = origin["expected"]
                        if (receipt or (screen == expected if expected else (
                                queue_known is True and after.get("closed") is True
                                and state.get("running") is True
                                and state.get("responsive") is True))):
                            sent = coverage["card_submission"] = True
                            coverage["send_receipt"] |= receipt
                    if (kind == "Press" and screen != source and screen != "unknown"
                            and stepped is not pending):
                        stepped = pending
                        step = (source, pressed, screen)
                        setup_step = setup_step + 1 if step == setup_steps[setup_step] else 0
                        if setup_step == len(setup_steps):
                            coverage["setup"] = True
                            setup_step = 0
            before, previous_time = after, timestamp
        if trace.wait() or before is None:
            sys.exit(f"Missing or unreadable Bombadil states in {path}")
    if is_recovery:
        coverage["retry_banner"] = retry
        coverage["error_recovery"] = clean and retry

try:
    coverage["card_submission"] &= readback_matches()
except (OSError, KeyError, TypeError, ValueError) as error:
    print(f"Invalid server readback: {error}", file=sys.stderr)
    coverage["card_submission"] = False

lines = [
    f"Trace output directory: {out_dir}",
    f"Runs: {runs}",
    f"States: {total_states}",
    f"Steps: {total_steps}",
    f"Max visible windows: {max_visible_windows}",
    f"Violations: {sum(violation_counts.values())}" + (
        f" ({dict(violation_counts)})" if violation_counts else ""
    ),
    f"Actions: {dict(action_counts.most_common())}",
    "Chaos presses: " + (", ".join(sorted(chaos)) or "none"),
    "Coverage: " + ", ".join(f"{k}={'yes' if v else 'no'}" for k, v in coverage.items()),
]
summary = "\n".join(lines) + "\n"
print(summary, end="")
(out / "summary.txt").write_text(summary, encoding="utf-8")
if violation_counts or not all(coverage.values()):
    sys.exit(1)
PY
}

build_driver_cmd() {
  DRIVER_CMD=()
  if [ -n "$GUI_WRAPPER" ]; then DRIVER_CMD+=("$GUI_WRAPPER"); fi
  DRIVER_CMD+=("$DRIVER_BIN")
  if [ "$SCREENSHOTS" -eq 0 ]; then DRIVER_CMD+=(--no-screenshots); fi
  if [ "$MENU" -eq 1 ]; then DRIVER_CMD+=(--include-main-menu); fi
  if [ "$WEB" -eq 1 ]; then DRIVER_CMD+=(--enable-web-accessibility); fi
  if [ "$CGEVENT" -eq 1 ]; then DRIVER_CMD+=(--cgevent-clicks); fi
  if [ "$SPEC" != fixtures ]; then DRIVER_CMD+=(--env "T3CODE_HOME=$WORK_TMP/no-t3"); fi
  DRIVER_CMD+=(-- "$APP_EXEC")
  if [ "$SPEC" = fixtures ]; then DRIVER_CMD+=(--demo-fixtures "$FIXTURES_INBOX"); fi
}

run_bombadil() {
  if [ "$1" = fuzz ] && [ "$SWARM" -eq 1 ]; then set -- "$@" --swarm; fi
  "$BOMBADIL_BIN" external "$@" -- "${DRIVER_CMD[@]}" 9>&- &
  BOMBADIL_PID=$!
  BOMBADIL_RC=0
  wait "$BOMBADIL_PID" || BOMBADIL_RC=$?
  BOMBADIL_PID=""
}

if [ "$MODE" != fuzz ]; then
  [ -f "$TRACE" ] || die "missing input trace: $TRACE"
  resolve_binaries
  [ -x "$BOMBADIL_BIN" ] || die "bombadil CLI not found (pass --bombadil <path> or set BOMBADIL)"
  [ -x "$DRIVER_BIN" ] || die "bombadil-macos driver not found (pass --driver <path> or set BOMBADIL_MACOS_DRIVER)"
  {
    read -r SPEC WEB MENU CGEVENT &&
      IFS= read -r FIXTURES_INBOX
  } < <(python3 - "$TRACE" "$BOMBADIL_BIN" "$SPEC" "$CGEVENT" "$GUI_WRAPPER" "$APP_ARG" <<'PY'
import json
import os
import subprocess
import sys
from pathlib import Path

path, bombadil, requested, clicks, wrapper, app = sys.argv[1:]
trace = Path(path)
metadata = trace.with_name("run-meta.json")
first = subprocess.check_output([bombadil, "trace", "--json", "--state", "0", trace])
snapshots = json.loads(first)["metadata"].get("snapshots") or []
specs = {"surface": "healthy", "banner": "recovery", "fixture": "fixtures"}
inferred = next((specs[s["name"]] for s in snapshots if s.get("name") in specs), None)
if metadata.exists():
    meta = json.loads(metadata.read_bytes())
    spec = inferred or meta["spec"]
    if spec != meta["spec"] and (meta["spec"], spec) != ("healthy", "recovery"):
        sys.exit("Trace specification conflicts with run-meta.json")
    web, menu, events = (meta[k] for k in (
        "enable_web_accessibility", "include_main_menu", "cgevent_clicks"))
    if spec == "recovery" and meta["spec"] == "healthy":
        menu = meta.get("recovery_include_main_menu", menu)
    if not all(isinstance(flag, bool) for flag in (web, menu, events)):
        sys.exit("Invalid driver flags in run-meta.json")
    if int(clicks) and not events:
        sys.exit("--cgevent-clicks conflicts with run-meta.json")
    inbox = meta.get("fixture_inbox") or ""
    if not isinstance(inbox, str) or any(c in inbox for c in "\0\n\r"):
        sys.exit("Invalid fixture inbox in run-meta.json")
    recorded = meta["gui_wrapper"]
    if recorded is not None and not isinstance(recorded, str):
        sys.exit("Invalid --gui-wrapper in run-meta.json")
    if recorded is None and wrapper:
        sys.exit("--gui-wrapper conflicts with run-meta.json, which recorded none")
    if recorded is not None and (not wrapper or Path(wrapper).resolve() != Path(recorded)):
        sys.exit(f"Pass --gui-wrapper {recorded} as recorded in run-meta.json")
    if recorded is not None and not (Path(recorded).is_file()
                                     and os.access(recorded, os.X_OK)):
        sys.exit(f"Recorded --gui-wrapper is not executable: {recorded}")
    recorded = meta["app"]
    if recorded is not None and not isinstance(recorded, str):
        sys.exit("Invalid --app in run-meta.json")
    if recorded is None and app:
        sys.exit("--app conflicts with run-meta.json, which recorded none")
    if recorded is not None and (not app or Path(app).resolve() != Path(recorded)):
        sys.exit(f"Pass --app {recorded} as recorded in run-meta.json")
    if recorded is not None and not Path(recorded).exists():
        sys.exit(f"Recorded --app does not exist: {recorded}")
else:
    spec = inferred or requested
    web, menu, events = True, spec == "healthy", bool(int(clicks))
    inbox = ""
if spec not in ("fixtures", "healthy", "recovery"):
    sys.exit("Cannot infer specification, pass --spec healthy|recovery|fixtures")
if requested and requested != spec:
    sys.exit("Requested specification conflicts with trace")
if spec == "fixtures" and metadata.exists() and not inbox:
    sys.exit("Missing fixture inbox in run-meta.json")
if spec == "fixtures" and menu:
    sys.exit("Fixture traces must omit the main menu")
print(spec, int(web), int(menu), int(events))
print(inbox)
PY
) || die "cannot resolve trace settings"
else
  SPEC="${SPEC:-healthy}"
  if [ "$SPEC" = fixtures ]; then MENU=0; fi
fi

if [ "$DOCTOR_ONLY" -eq 1 ]; then
  run_doctor
  exit $?
fi

if [ "$SPEC" != fixtures ] && [ "$DISPOSABLE_ACCOUNT" -ne 1 ]; then
  die "refusing to run without --disposable-account (MeatboxMac writes per-user defaults, ~/.meatbox, and Application Support)"
fi

if [ -n "$OUT_DIR" ]; then
  mkdir -p "$OUT_DIR"
  OUT_DIR="$(cd -- "$OUT_DIR" && pwd -P)"
  python3 - "$OUT_DIR" "$TRACE" "$MODE" <<'PY'
import sys
from pathlib import Path

out, trace, mode = sys.argv[1:]
directory = Path(out)
target = directory / f"meatbox-mac-{mode}.bin"
if trace and (target.resolve() == Path(trace).resolve() or
              (target.exists() and target.samefile(trace))):
    sys.exit("Output trace aliases input trace")
if any(directory.iterdir()):
    sys.exit("--out must be empty: " + out)
PY
fi

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

run_doctor || die "preflight doctor checks failed"

if [ -z "$OUT_DIR" ]; then
  OUT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/meatbox-bombadil.XXXXXX")"
fi

WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/meatbox-bombadil-work.XXXXXX")"

printf 'Trace output directory: %s\n' "$OUT_DIR"
resolve_or_build_app
FUZZ_TRACE="$OUT_DIR/meatbox-mac.bin"
if [ "$SPEC" = fixtures ]; then
  SPEC_PATH="$FIXTURE_SPEC"
  FUZZ_TRACE="$OUT_DIR/meatbox-mac-fixtures.bin"
  if [ -z "$FIXTURES_INBOX" ]; then
    python3 "$FIXTURE_TOOL" assemble --repo "$REPO_ROOT" --out "$OUT_DIR/fixtures"
    FIXTURES_INBOX="$OUT_DIR/fixtures/inbox.json"
  fi
  [ -f "$FIXTURES_INBOX" ] || die "missing recorded fixture inbox: $FIXTURES_INBOX"
elif [ "$SPEC" = recovery ]; then
  SPEC_PATH="$RECOVERY_SPEC"
fi

python3 - "$SPEC" "$WEB" "$MENU" "$CGEVENT" "$FIXTURES_INBOX" "$GUI_WRAPPER" "$APP_ARG" \
  >"$OUT_DIR/run-meta.json" <<'PY'
import json
import sys
from pathlib import Path

spec, web, menu, events, inbox, wrapper, app = sys.argv[1:]
meta = dict(spec=spec, enable_web_accessibility=web == "1", include_main_menu=menu == "1",
            cgevent_clicks=events == "1",
            gui_wrapper=str(Path(wrapper).resolve()) if wrapper else None,
            app=str(Path(app).resolve()) if app else None)
if spec == "fixtures":
    meta["fixture_inbox"] = inbox
elif spec == "healthy":
    meta["recovery_include_main_menu"] = False
print(json.dumps(meta))
PY

build_driver_cmd
check_clean_host || die "host no longer clean after build"
case "$SPEC" in
  healthy) bootstrap_and_seed ;;
  recovery) bootstrap_and_seed; start_recovery_stub ;;
esac

if [ "$MODE" != fuzz ]; then
  NEW_TRACE="$OUT_DIR/meatbox-mac-$MODE.bin"
  if [ "$MODE" = reproduce ]; then
    run_bombadil test --specification "$SPEC_PATH" --reproduce "$TRACE" --output-path "$NEW_TRACE"
  else
    shrink=(shrink --specification "$SPEC_PATH" --trace "$TRACE" --output-path "$NEW_TRACE")
    if [ -n "$PROPERTY" ]; then shrink+=(--property "$PROPERTY"); fi
    if [ -n "$TIME_LIMIT" ]; then shrink+=(--time-limit "$TIME_LIMIT"); fi
    run_bombadil "${shrink[@]}"
  fi
  stop_pid "$STUB_PID"
  STUB_PID=""
  if [ -f "$NEW_TRACE" ]; then
    "$BOMBADIL_BIN" trace --screenshots "$OUT_DIR/screenshots" "$NEW_TRACE" 9>&- ||
      printf 'Screenshot extraction failed for %s\n' "$NEW_TRACE" >&2
  fi
  if ! check_survivors && [ "$BOMBADIL_RC" -eq 0 ]; then die "host not clean after $MODE"; fi
  exit "$BOMBADIL_RC"
fi

printf 'Starting Bombadil macOS campaign (%s %s, %s per run)...\n' "$DURATION" "$SPEC" "$RUN_LIMIT"
run_bombadil fuzz --specification "$SPEC_PATH" --parallelism 1 \
  --time-limit-fuzz "$DURATION" --time-limit-run "$RUN_LIMIT" --output-path "$FUZZ_TRACE"

FUZZ_RC=$BOMBADIL_RC
SURVIVOR_RC=0
check_survivors || SURVIVOR_RC=1
if [ "$SPEC" = fixtures ]; then
  SUMMARY_RC=0
  python3 "$FIXTURE_TOOL" summarize --bombadil "$BOMBADIL_BIN" --out "$OUT_DIR" 9>&- ||
    SUMMARY_RC=$?
  if [ "$BOMBADIL_RC" -ne 0 ]; then exit "$BOMBADIL_RC"; fi
  if [ "$SURVIVOR_RC" -ne 0 ]; then die "Meatbox still running or probe failed"; fi
  exit "$SUMMARY_RC"
fi

READBACK_RC=0
RECOVERY_RC=0
if [ "$SURVIVOR_RC" -eq 0 ]; then
  with_seed_helper readback || READBACK_RC=$?
fi
if [ "$SURVIVOR_RC" -eq 0 ] && [ "$READBACK_RC" -eq 0 ]; then
  if start_recovery_stub; then
    MENU=0
    build_driver_cmd
    run_bombadil test --specification "$RECOVERY_SPEC" --time-limit "$RECOVERY_LIMIT" \
      --output-path "$OUT_DIR/meatbox-mac-recovery.bin"
    RECOVERY_RC=$BOMBADIL_RC
  else
    RECOVERY_RC=1
  fi
  stop_pid "$STUB_PID"
  STUB_PID=""
  check_survivors || SURVIVOR_RC=1
fi

SUMMARY_RC=0
summarize_traces || SUMMARY_RC=1

if [ "$FUZZ_RC" -ne 0 ]; then
  exit "$FUZZ_RC"
fi
if [ "$RECOVERY_RC" -ne 0 ]; then
  exit "$RECOVERY_RC"
fi
if [ "$SURVIVOR_RC" -ne 0 ] || [ "$READBACK_RC" -ne 0 ] || [ "$SUMMARY_RC" -ne 0 ]; then
  exit 1
fi
