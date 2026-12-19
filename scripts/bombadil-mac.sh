#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"
SPEC_PATH="$REPO_ROOT/scripts/bombadil/meatbox-mac.spec.ts"
WALKTHROUGH_MANIFEST="$REPO_ROOT/fixtures/synthetic/walkthrough/manifest.json"
EXPECTED_BOMBADIL_VERSION="bombadil 0.9.0"
LOCAL_ENDPOINT="http://127.0.0.1:7420"
LOCK_PATH="${TMPDIR:-/tmp}/meatbox-bombadil-$(id -u).lock"

DISPOSABLE_ACCOUNT=0
DOCTOR_ONLY=0
APP_ARG=""
BOMBADIL_BIN="${BOMBADIL:-}"
DRIVER_BIN="${BOMBADIL_MACOS_DRIVER:-}"
GUI_WRAPPER="${BOMBADIL_GUI_WRAPPER:-}"
DURATION="2m"
RUN_LIMIT="20s"
OUT_DIR=""

WORK_TMP=""
LOCK_HELD=0
BOOTSTRAP_PID=""
SEED_HELPER_PID=""
SEED_FIFO_OPEN=0
BOMBADIL_PID=""

usage() {
  cat <<'EOF'
Usage: scripts/bombadil-mac.sh [options]

Run the Bombadil macOS fuzzing harness against MeatboxMac on a disposable macOS
account using synthetic fixtures.

Options:
  --disposable-account  Required acknowledgement to run fuzzing (writes the app's
                        per-user defaults, ~/.meatbox, and Application Support)
  --doctor              Run preflight checks only and exit
  --app <path>          Path to Meatbox.app or Meatbox.app/Contents/MacOS/Meatbox
                        (omitting builds meatbox-cli and unsigned MeatboxMac)
  --bombadil <path>     Path to bombadil CLI (default: $BOMBADIL or PATH)
  --driver <path>       Path to bombadil-macos driver (default: $BOMBADIL_MACOS_DRIVER or PATH)
  --gui-wrapper <path>  Optional GUI session wrapper (e.g. run-in-gui-session.sh)
  --duration <dur>      Total fuzz campaign duration (default: 2m)
  --run-limit <dur>     Per-run duration limit (default: 20s)
  --out <dir>           Directory for traces and summary; must hold no earlier traces
                        (default: unique temp dir)
  -h, --help            Show this help message
EOF
}

die() {
  printf 'bombadil-mac.sh: %s\n' "$*" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --disposable-account)
      DISPOSABLE_ACCOUNT=1
      shift
      ;;
    --doctor)
      DOCTOR_ONLY=1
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
        ["lsof", "-w", "-nP", "-iTCP:7420", "-sTCP:LISTEN"], capture_output=True, text=True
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
    raw = subprocess.check_output(["ioreg", "-n", "Root", "-d1", "-a"])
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

run_doctor() {
  local ok=1

  if [ "$(uname -s)" != "Darwin" ]; then
    printf 'doctor: FAIL macOS is required\n' >&2
    return 1
  fi

  if [ ! -f "$SPEC_PATH" ]; then
    printf 'doctor: FAIL missing specification: %s\n' "$SPEC_PATH" >&2
    ok=0
  fi

  if [ ! -f "$WALKTHROUGH_MANIFEST" ]; then
    printf 'doctor: FAIL missing walkthrough fixture: %s\n' "$WALKTHROUGH_MANIFEST" >&2
    ok=0
  fi

  if check_unlocked_session; then
    printf 'doctor: OK unlocked Aqua GUI session\n'
  else
    printf 'doctor: FAIL Aqua session is locked or unavailable\n' >&2
    ok=0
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
    if "${check_cmd[@]}" >/dev/null 2>&1; then
      printf 'doctor: OK bombadil-macos accessibility (%s)\n' "$DRIVER_BIN"
    else
      printf 'doctor: FAIL bombadil-macos --check-access failed (grant Accessibility permission)\n' >&2
      ok=0
    fi
  else
    printf 'doctor: FAIL bombadil-macos driver not found (pass --driver <path> or set BOMBADIL_MACOS_DRIVER)\n' >&2
    ok=0
  fi

  if check_clean_host; then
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
  if [ "$LOCK_HELD" -eq 1 ]; then
    rmdir "$LOCK_PATH"
    LOCK_HELD=0
  fi
}

wait_until_ready() {
  local pid="$1" log="$2"
  shift 2
  until "$@"; do
    kill -0 "$pid" 2>/dev/null || die "process $pid exited before it was ready (see $log)"
    sleep 0.25
  done
}

local_server_healthy() {
  curl -fsS "$LOCAL_ENDPOINT/health" >/dev/null 2>&1
}

local_account_ready() {
  local_server_healthy && [ -f "$HOME/.meatbox/active" ] &&
    defaults read "$APP_BUNDLE_ID" accounts >/dev/null 2>&1
}

require_local_active_account() {
  python3 - "$HOME/.meatbox" "$LOCAL_ENDPOINT" <<'PY'
import json
import os
import sys

state, expected = sys.argv[1], sys.argv[2]
try:
    with open(os.path.join(state, "active"), encoding="utf-8") as handle:
        account = handle.read().strip()
    with open(os.path.join(state, "accounts", account, "profile.json"), encoding="utf-8") as handle:
        url = json.load(handle).get("publicUrl")
except (OSError, ValueError) as exc:
    print(f"cannot read the active meatbox account: {exc}", file=sys.stderr)
    sys.exit(1)
if not isinstance(url, str) or url.rstrip("/") != expected:
    print(f"active meatbox account targets {url!r}, not {expected}", file=sys.stderr)
    sys.exit(1)
PY
}

check_survivors() {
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
    printf 'Building meatbox-cli...\n'
    (cd -- "$REPO_ROOT" && cargo build --release -p meatbox-cli)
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
    ) >"$OUT_DIR/build.log" 2>&1 || {
      tail -n 60 "$OUT_DIR/build.log" >&2
      die "unsigned MeatboxMac build failed (see $OUT_DIR/build.log)"
    }
    APP_BUNDLE="$derived/Build/Products/Debug/Meatbox.app"
    APP_EXEC="$APP_BUNDLE/Contents/MacOS/Meatbox"
  fi

  HELPER_BIN="$APP_BUNDLE/Contents/Helpers/meatbox"
  SERVICE_BIN="$APP_BUNDLE/Contents/Helpers/MeatboxHelper.app/Contents/MacOS/meatbox"

  [ -x "$APP_EXEC" ] || die "missing Meatbox executable: $APP_EXEC"
  [ -x "$HELPER_BIN" ] || die "missing embedded helper binary: $HELPER_BIN"
  [ -x "$SERVICE_BIN" ] || die "missing embedded service binary: $SERVICE_BIN"
  APP_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' \
    "$APP_BUNDLE/Contents/Info.plist")" || die "cannot read CFBundleIdentifier from $APP_BUNDLE"
}

seed_requests() {
  local second_manifest="$WORK_TMP/seed-review.json"
  cat >"$second_manifest" <<'EOF'
{
  "project": "local",
  "presentation": {
    "question": "Review the synthetic release checklist before publishing?"
  },
  "interaction": {
    "kind": "choice",
    "choices": [
      {
        "id": "ready",
        "label": "Looks ready",
        "effect": "Mark the synthetic release checklist ready.",
        "attachmentIds": []
      },
      {
        "id": "hold",
        "label": "Hold for edits",
        "effect": "Keep the synthetic checklist open for revisions.",
        "attachmentIds": []
      }
    ],
    "allowCustomResponse": false,
    "optionalScopes": []
  }
}
EOF

  require_local_active_account || die "refusing to seed outside the local server"
  "$HELPER_BIN" check --file "$WALKTHROUGH_MANIFEST" -p local >/dev/null
  "$HELPER_BIN" ask --file "$WALKTHROUGH_MANIFEST" -p local --harness standalone --poll \
    >"$OUT_DIR/seed-walkthrough.json"
  "$HELPER_BIN" check --file "$second_manifest" -p local >/dev/null
  "$HELPER_BIN" ask --file "$second_manifest" -p local --harness standalone --poll \
    >"$OUT_DIR/seed-review.json"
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
      "$GUI_WRAPPER" "$APP_EXEC" </dev/null >/dev/null 2>"$OUT_DIR/bootstrap.log" &
    else
      "$APP_EXEC" </dev/null >/dev/null 2>"$OUT_DIR/bootstrap.log" &
    fi
    BOOTSTRAP_PID=$!

    wait_until_ready "$BOOTSTRAP_PID" "$OUT_DIR/bootstrap.log" local_account_ready
    seed_requests

    stop_pid "$BOOTSTRAP_PID"
    BOOTSTRAP_PID=""
    check_survivors || die "Meatbox process or port 7420 listener remained after bootstrap"
  else
    printf 'Seeding synthetic requests into disposable local server...\n'
    local seed_fifo="$WORK_TMP/seed-server.fifo"
    mkfifo "$seed_fifo"
    exec 3<>"$seed_fifo"
    SEED_FIFO_OPEN=1
    "$SERVICE_BIN" serve --managed --exit-on-stdin-eof <"$seed_fifo" 3>&- \
      >/dev/null 2>"$OUT_DIR/seed-server.log" &
    SEED_HELPER_PID=$!

    wait_until_ready "$SEED_HELPER_PID" "$OUT_DIR/seed-server.log" local_server_healthy
    seed_requests

    exec 3>&-
    SEED_FIFO_OPEN=0
    stop_pid "$SEED_HELPER_PID"
    SEED_HELPER_PID=""
    check_survivors || die "Meatbox process or port 7420 listener remained after seeding"
  fi
}

summarize_traces() {
  python3 - "$BOMBADIL_BIN" "$OUT_DIR" <<'PY'
import collections
import glob
import json
import os
import subprocess
import sys

bombadil_bin = sys.argv[1]
out_dir = sys.argv[2]

paths = sorted(glob.glob(os.path.join(out_dir, "meatbox-mac*.bin")))
if not paths:
    print(f"no Bombadil traces in {out_dir}", file=sys.stderr)
    sys.exit(1)

runs = 0
total_states = 0
total_steps = 0
max_visible_windows = 0
action_counts = collections.Counter()
violation_counts = collections.Counter()
coverage = {
    "inbox": False,
    "settings": False,
    "search": False,
    "filters": False,
    "decision_card": False,
}

SEEDED_CHOICE_LABELS = ("add labels", "keep the chart", "looks ready", "hold for edits")

def is_seeded_choice_button(node):
    if node.get("role") != "AXButton":
        return False
    for key in ("title", "description"):
        raw = node.get(key)
        if not isinstance(raw, str):
            continue
        text = raw.strip().lower()
        if any(text == label or text.startswith(f"{label}, ") for label in SEEDED_CHOICE_LABELS):
            return True
    return False

def walk_texts(node):
    if not isinstance(node, dict):
        return
    for key in ("title", "description", "help", "placeholder", "identifier"):
        val = node.get(key)
        if isinstance(val, str) and val:
            yield val.lower()
    val = node.get("value")
    if isinstance(val, str) and val:
        yield val.lower()
    for child in node.get("children") or []:
        yield from walk_texts(child)

def walk_nodes(node):
    if not isinstance(node, dict):
        return
    yield node
    for child in node.get("children") or []:
        yield from walk_nodes(child)

for path in paths:
    runs += 1
    proc = subprocess.run(
        [bombadil_bin, "trace", "--json", path],
        text=True,
        capture_output=True,
    )
    if proc.returncode != 0:
        print(f"bombadil trace failed for {path}: {proc.stderr.strip()}", file=sys.stderr)
        sys.exit(1)
    for line in proc.stdout.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            record = json.loads(line)
        except json.JSONDecodeError as exc:
            print(f"undecodable trace record in {path}: {exc}", file=sys.stderr)
            sys.exit(1)
        meta = record.get("metadata")
        if not isinstance(meta, dict):
            continue
        total_states += 1

        action = meta.get("action")
        if action is not None:
            total_steps += 1
            if isinstance(action, str):
                action_counts[action] += 1
            elif isinstance(action, dict) and action:
                tag = next(iter(action.keys()))
                action_counts[tag] += 1
                value = action[tag].get("value") if isinstance(action[tag], dict) else None
                if tag == "SetValue" and isinstance(value, str) and value:
                    coverage["search"] = True

        for violation in meta.get("violations") or []:
            name = violation.get("name") if isinstance(violation, dict) else str(violation)
            violation_counts[name or "unknown"] += 1

        state = meta.get("state")
        if not isinstance(state, dict):
            continue
        windows = [
            w for w in (state.get("windows") or [])
            if isinstance(w, dict) and w.get("minimized") is not True
        ]
        if len(windows) > max_visible_windows:
            max_visible_windows = len(windows)

        for win in windows:
            title = (win.get("title") or "").strip().lower()
            if title == "settings":
                coverage["settings"] = True
            for node in walk_nodes(win):
                role = node.get("role") or ""
                hints = " ".join(
                    str(node.get(k) or "").lower()
                    for k in ("title", "placeholder", "description", "identifier")
                )
                is_search = role == "AXSearchField" or (role == "AXTextField" and "search" in hints)
                value = node.get("value")
                if is_search and isinstance(value, str) and value.strip():
                    coverage["search"] = True
                if role == "AXMenuItem":
                    label = (node.get("title") or "").strip().lower()
                    if label in ("all sections", "to answer", "waiting", "reference", "all projects", "local"):
                        coverage["filters"] = True
                if is_seeded_choice_button(node):
                    coverage["decision_card"] = True
            for text in walk_texts(win):
                if text in ("inbox", "to answer") or "label the bars" in text or "release checklist" in text:
                    coverage["inbox"] = True
                if text in ("clear filters", "all sections"):
                    coverage["filters"] = True
                if text in ("clear search", "no matches"):
                    coverage["search"] = True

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
    "Coverage: " + ", ".join(f"{k}={'yes' if v else 'no'}" for k, v in coverage.items()),
]
summary = "\n".join(lines) + "\n"
print(summary, end="")
with open(os.path.join(out_dir, "summary.txt"), "w", encoding="utf-8") as handle:
    handle.write(summary)
if total_states == 0:
    print("Bombadil traces hold no states", file=sys.stderr)
    sys.exit(1)
PY
}

if [ "$DOCTOR_ONLY" -eq 1 ]; then
  run_doctor
  exit $?
fi

if [ "$DISPOSABLE_ACCOUNT" -ne 1 ]; then
  die "refusing to run without --disposable-account (MeatboxMac writes per-user defaults, ~/.meatbox, and Application Support)"
fi

if [ -n "$OUT_DIR" ]; then
  mkdir -p "$OUT_DIR"
  OUT_DIR="$(cd -- "$OUT_DIR" && pwd -P)"
  if compgen -G "$OUT_DIR/meatbox-mac*.bin" >/dev/null; then
    die "--out already holds Bombadil traces; pass an empty directory: $OUT_DIR"
  fi
fi

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir "$LOCK_PATH" 2>/dev/null || die "another run holds $LOCK_PATH"
LOCK_HELD=1

run_doctor || die "preflight doctor checks failed"

if [ -z "$OUT_DIR" ]; then
  OUT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/meatbox-bombadil.XXXXXX")"
fi

WORK_TMP="$(mktemp -d "${TMPDIR:-/tmp}/meatbox-bombadil-work.XXXXXX")"

resolve_or_build_app
check_clean_host || die "Meatbox process or port 7420 listener appeared before bootstrap"
bootstrap_and_seed

DRIVER_CMD=()
if [ -n "$GUI_WRAPPER" ]; then
  DRIVER_CMD+=("$GUI_WRAPPER")
fi
DRIVER_CMD+=("$DRIVER_BIN" --no-screenshots --include-main-menu -- "$APP_EXEC")

printf 'Starting Bombadil macOS fuzz campaign (%s total, %s per run)...\n' "$DURATION" "$RUN_LIMIT"
"$BOMBADIL_BIN" external fuzz \
  --specification "$SPEC_PATH" \
  --parallelism 1 \
  --time-limit-fuzz "$DURATION" \
  --time-limit-run "$RUN_LIMIT" \
  --output-path "$OUT_DIR/meatbox-mac.bin" \
  -- "${DRIVER_CMD[@]}" &
BOMBADIL_PID=$!
BOMBADIL_RC=0
wait "$BOMBADIL_PID" || BOMBADIL_RC=$?
BOMBADIL_PID=""

SURVIVOR_RC=0
check_survivors || SURVIVOR_RC=1

SUMMARY_RC=0
summarize_traces || SUMMARY_RC=1

if [ "$BOMBADIL_RC" -ne 0 ]; then
  exit "$BOMBADIL_RC"
fi
if [ "$SURVIVOR_RC" -ne 0 ] || [ "$SUMMARY_RC" -ne 0 ]; then
  exit 1
fi
