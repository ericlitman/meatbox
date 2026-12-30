#!/bin/bash
set -eu

# Bombadil uses the driver's stdin for its protocol.
exec python3 /dev/fd/3 "$0" "$@" 3<<'PY'
import argparse
from collections import Counter
from contextlib import ExitStack
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess as sp
import sys
import tempfile
import time
import urllib.error
import urllib.request
import uuid
from urllib.parse import quote

script = Path(sys.argv[1]).resolve()
root = script.parents[1]
endpoint = "http://127.0.0.1:7420"
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def require(condition, message):
    if not condition:
        raise ValueError(message)


def output(*args):
    return sp.check_output(args, text=True).strip()


def http_json(url, method="GET", body=None, timeout=10):
    data = None if body is None else json.dumps(body).encode()
    headers = {"Content-Type": "application/json"} if body is not None else {}
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with opener.open(req, timeout=timeout) as response:
            raw = response.read().decode()
            return response.status, json.loads(raw) if raw else {}
    except urllib.error.HTTPError as error:
        raw = error.read().decode(errors="replace")
        try:
            payload = json.loads(raw) if raw else {}
        except ValueError:
            payload = {"raw": raw}
        return error.code, payload


def get(url):
    code, payload = http_json(url)
    require(200 <= code < 300, f"HTTP {code} from {url}: {payload}")
    return payload


def delete_session(base, session_id):
    code, payload = http_json(f"{base}/session/{quote(session_id, safe='')}", method="DELETE")
    require(200 <= code < 300 or code == 404, f"Failed to close WDA session: {payload}")


def idle(url, campaign=None):
    base = url.rstrip("/")
    status = get(base + "/status")
    if campaign and status.get("sessionId"):
        session = base + "/session/" + quote(status["sessionId"], safe="")
        app = get(session + "/wda/activeAppInfo").get("value") or {}
        env = (app.get("processArguments") or {}).get("env") or {}
        if env.get("MEATBOX_BOMBADIL") == campaign:
            delete_session(base, status["sessionId"])
            status = get(base + "/status")
    require("sessionId" in status and status["sessionId"] is None
            and status["value"]["ready"] is True, f"WDA is busy or not ready at {url}")


def driver(wda, campaign, stage, fixture, *command):
    args = [*command, "--env", f"MEATBOX_BOMBADIL={campaign}"]
    if stage:
        folder = Path(stage)
        run = int(os.getenv("BOMBADIL_RUN_ID", "0"))
        source = folder / f"{folder.name}-{run}-{os.getpid()}.json"
        shutil.copyfile(fixture, source)
        args.extend(["--arg", "--demo-fixtures", "--arg", str(source)])
    idle(wda, campaign)
    os.execv(args[0], args)


def options():
    parser = argparse.ArgumentParser(prog=script.name, description="Fuzz Meatbox on iOS Simulator")
    parser.add_argument("--doctor", action="store_true", help="check prerequisites without changes")
    parser.add_argument("--udid", help="UUID of a booted iOS Simulator")
    parser.add_argument("--wda-url", default="http://127.0.0.1:8100")
    parser.add_argument("--mjpeg-url")
    parser.add_argument("--bundle-id", help="default: --app bundle ID or com.meatbox.ios")
    install = parser.add_mutually_exclusive_group()
    install.add_argument("--app", type=Path, help="install a prebuilt Simulator .app")
    install.add_argument("--build", action="store_true", help="build and install MeatboxiOS")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--fixtures", type=Path,
                      default=root / "fixtures/synthetic/decision-cards/inbox.json")
    mode.add_argument("--live", action="store_true", help="use a paired local account")
    parser.add_argument("--duration", default="2m")
    parser.add_argument("--run-limit", default="60s")
    parser.add_argument("--out", type=Path, help="trace directory (default: unique temp directory)")
    parser.add_argument("--bombadil", default="bombadil")
    parser.add_argument("--driver", default="bombadil-ios")
    parser.add_argument("--profile", action="store_true")
    return parser.parse_args(sys.argv[2:])


def app_id(app):
    with (app / "Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    require("iPhoneSimulator" in info["CFBundleSupportedPlatforms"], f"Not a Simulator app: {app}")
    return info["CFBundleIdentifier"]


def preflight(a):
    version = output(a.bombadil, "--version")
    require(version == "bombadil 0.9.0", f"Expected bombadil 0.9.0, found {version}")
    executable = shutil.which(a.driver)
    require(executable, f"Cannot execute {a.driver}")
    a.driver = str(Path(executable).absolute())
    devices = json.loads(output("xcrun", "simctl", "list", "devices", "available", "--json"))
    booted = [d["udid"] for runtime, devices in devices["devices"].items()
              if ".iOS-" in runtime for d in devices if d["state"] == "Booted"]
    if not a.udid:
        require(len(booted) == 1, f"Pass --udid for one booted iOS Simulator. Found {booted}")
        a.udid = booted[0]
    require(a.udid in booted, f"Not a booted iOS Simulator: {a.udid}")
    a.bundle_id = a.bundle_id or (app_id(a.app) if a.app else "com.meatbox.ios")
    if a.app:
        require(app_id(a.app) == a.bundle_id, "--bundle-id does not match --app")
    idle(a.wda_url)
    if a.live:
        health = get(endpoint + "/health")
        require(health["app"] == "Meatbox" and type(health["schemaVersion"]) is int
                and health["schemaVersion"] == 1 and health["endpoint"] == endpoint,
                f"Expected Meatbox schema 1 at {endpoint}")
        data = Path(output("xcrun", "simctl", "get_app_container", a.udid, a.bundle_id, "data"))
        app = Path(output("xcrun", "simctl", "get_app_container", a.udid, a.bundle_id, "app"))
        group = plistlib.loads((app / "Info.plist").read_bytes()).get("AppGroupIdentifier", "")
        root = data / "Library/Application Support"
        if group.startswith("group.") and "$" not in group:
            container = output("xcrun", "simctl", "get_app_container", a.udid, a.bundle_id, group)
            root = Path(container) / "Meatbox/store-v1"
        accounts = json.loads((root / "accounts.json").read_bytes())
        require(accounts and accounts[0]["endpoint"] == endpoint,
                f"First simulator account must be paired to {endpoint}")
    else:
        a.fixtures = a.fixtures.resolve()
        require(a.fixtures.is_file() and a.fixtures.with_name("blobs").is_dir(),
                f"Expected fixture JSON and adjacent blobs/ at {a.fixtures}")
        require(isinstance(json.loads(a.fixtures.read_bytes()), list), "Expected a fixture array")
    if a.out:
        require(not any(a.out.glob("meatbox-ios*.bin")), f"Earlier traces in {a.out}")
    print(f"doctor: OK {version}, {a.driver}, {a.udid}, idle WDA at {a.wda_url}, "
          f"{endpoint if a.live else a.fixtures}", flush=True)


def installed(sim, a):
    apps = sp.check_output([*sim, "listapps", a.udid])
    xml = sp.check_output(["plutil", "-convert", "xml1", "-o", "-", "-"], input=apps)
    return a.bundle_id in plistlib.loads(xml)


def preference(defaults, domain, key):
    result = sp.run([*defaults, "read", domain, key], text=True, capture_output=True)
    if result.returncode:
        require("Could not find key" in result.stderr or "does not exist" in result.stderr,
                result.stderr)
        return None
    value = result.stdout.strip()
    require(value in ("0", "1"), f"Unexpected value for {domain} {key}: {value}")
    return value


def restore(defaults, domain, key, value):
    if preference(defaults, domain, key) == value:
        return
    if value is None:
        sp.run([*defaults, "delete", domain, key], check=True)
    else:
        original = "true" if value == "1" else "false"
        sp.run([*defaults, "write", domain, key, "-bool", original], check=True)


def app_name(sim, a):
    app = Path(output(*sim, "get_app_container", a.udid, a.bundle_id, "app"))
    info = plistlib.loads((app / "Info.plist").read_bytes())
    name = info.get("CFBundleDisplayName") or info.get("CFBundleName")
    require(isinstance(name, str) and name, f"Missing display name in {app / 'Info.plist'}")
    return name


def alert_text(base, session_id):
    code, body = http_json(f"{base}/session/{quote(session_id, safe='')}/alert/text")
    if code == 200 and isinstance(body.get("value"), str):
        return body["value"]
    value = body.get("value") if isinstance(body, dict) else None
    if code == 404 and isinstance(value, dict) and value.get("error") == "no such alert":
        return None
    raise ValueError(f"WDA alert probe failed ({code}): {body}")


def alert_buttons(base, session_id):
    code, body = http_json(f"{base}/session/{quote(session_id, safe='')}/wda/alert/buttons")
    require(code == 200 and isinstance(body.get("value"), list),
            f"WDA alert buttons failed ({code}): {body}")
    return body["value"]


def is_notification_prompt(text, name):
    first = text.splitlines()[0].strip() if text else ""
    return first in (
        f"“{name}” Would Like to Send You Notifications",
        f'"{name}" Would Like to Send You Notifications',
    )


def create_setup_session(base, caps):
    stopped = []

    def defer(signum, frame):
        stopped.append(signum)

    prev_int = signal.signal(signal.SIGINT, defer)
    prev_term = signal.signal(signal.SIGTERM, defer)
    try:
        code, created = http_json(
            base + "/session", method="POST",
            body={"capabilities": {"alwaysMatch": caps}}, timeout=30,
        )
    finally:
        signal.signal(signal.SIGINT, prev_int)
        signal.signal(signal.SIGTERM, prev_term)
    sid = created.get("sessionId") if isinstance(created, dict) else None
    return code, created, sid, stopped


def close_setup_session(base, session_ref):
    prev_int = signal.signal(signal.SIGINT, signal.SIG_IGN)
    prev_term = signal.signal(signal.SIGTERM, signal.SIG_IGN)
    try:
        session_id = session_ref[0]
        if session_id:
            session_ref[0] = None
            delete_session(base, session_id)
    finally:
        signal.signal(signal.SIGINT, prev_int)
        signal.signal(signal.SIGTERM, prev_term)


def settle_notifications(sim, a, campaign):
    base = a.wda_url.rstrip("/")
    name = app_name(sim, a)
    session_ref = [None]
    caps = {
        "bundleId": a.bundle_id,
        "environment": {"MEATBOX_BOMBADIL": campaign},
        "forceAppLaunch": True,
        "shouldTerminateApp": True,
        "waitForIdleTimeout": 0,
    }
    try:
        code, created, sid, stopped = create_setup_session(base, caps)
        if isinstance(sid, str) and sid:
            session_ref[0] = sid
        if stopped:
            raise SystemExit(128 + stopped[0])
        require(200 <= code < 300 and session_ref[0],
                f"WDA session failed during live setup ({code}): {created}")
        # iOS requests notification permission asynchronously after activation.
        deadline = time.monotonic() + 4.0
        text = None
        while True:
            text = alert_text(base, sid)
            if text is not None or time.monotonic() >= deadline:
                break
            time.sleep(0.2)
        if text is None:
            return
        require(is_notification_prompt(text, name),
                f"Unexpected system alert during live setup: {text}")
        buttons = alert_buttons(base, sid)
        require("Allow" in buttons,
                f"Notification prompt missing Allow button ({buttons}): {text}")
        code, reply = http_json(
            f"{base}/session/{quote(sid, safe='')}/alert/accept",
            method="POST", body={"name": "Allow"}, timeout=10,
        )
        require(200 <= code < 300, f"Failed to accept notification prompt ({text}): {reply}")
        clear_deadline = time.monotonic() + 4.0
        while True:
            remaining = alert_text(base, sid)
            if remaining is None:
                return
            require(is_notification_prompt(remaining, name),
                    f"Unexpected system alert after allowing notifications: {remaining}")
            if time.monotonic() >= clear_deadline:
                raise ValueError(f"Notification prompt did not clear: {remaining}")
            time.sleep(0.2)
    finally:
        close_setup_session(base, session_ref)


def remove_fixtures(stage, preview):
    for source in stage.glob(f"{stage.name}-*.json"):
        cache = preview / source.name
        if cache.exists():
            shutil.rmtree(cache)
    shutil.rmtree(stage)


def run(a, cleanup):
    sim = ["xcrun", "simctl"]
    name = f"meatbox-bombadil-ios-{os.getuid()}-{a.udid}.lock"
    lock = Path(os.getenv("TMPDIR") or "/tmp") / name
    lock.mkdir()
    cleanup.callback(lock.rmdir)
    work = Path(cleanup.enter_context(tempfile.TemporaryDirectory(prefix="meatbox-ios-")))
    a.out = a.out or Path(tempfile.mkdtemp(prefix="meatbox-ios-traces-"))
    a.out.mkdir(parents=True, exist_ok=True)
    print(f"Output: {a.out}", flush=True)
    replace = a.app is not None or a.build
    if not a.app and (a.build or not installed(sim, a)):
        sp.run(["xcodebuild", "-project", "Apps/Meatbox.xcodeproj", "-scheme", "MeatboxiOS",
                "-destination", f"platform=iOS Simulator,id={a.udid}", "-derivedDataPath", work,
                "build"], cwd=root, check=True)
        a.app = work / "Build/Products/Debug-iphonesimulator/MeatboxiOS.app"
        require(app_id(a.app) == a.bundle_id, "Built app does not match --bundle-id")
    if a.app:
        existed = installed(sim, a)
        require(not existed or replace, "App appeared during build, refusing overwrite")
        sp.run([*sim, "install", a.udid, a.app], check=True)
        if not existed:
            cleanup.callback(sp.run, [*sim, "uninstall", a.udid, a.bundle_id], check=True)

    spec = script.parent / "bombadil/meatbox-ios.spec.ts"
    campaign = str(uuid.uuid4())
    stage = ""
    if not a.live:
        data = Path(output(*sim, "get_app_container", a.udid, a.bundle_id, "data"))
        stage = data / "tmp" / f"meatbox-bombadil-{campaign}"
        stage.mkdir()
        cleanup.callback(remove_fixtures, stage, data / "Library/Caches/preview")
        shutil.copytree(a.fixtures.with_name("blobs"), stage / "blobs")
        source = spec.read_text().replace("const fixture = false;", "const fixture = true;")
        spec = work / spec.name
        spec.write_text(source)

    defaults = [*sim, "spawn", a.udid, "defaults"]
    for domain, key in [("com.apple.Accessibility", "ReduceMotionEnabled"),
                        ("com.apple.Preferences", "KeyboardAutocorrection"),
                        ("com.apple.Preferences", "KeyboardPrediction")]:
        cleanup.callback(restore, defaults, domain, key, preference(defaults, domain, key))
    cleanup.callback(idle, a.wda_url, campaign)
    if a.live:
        settle_notifications(sim, a, campaign)
    command = [a.bombadil, "external", "fuzz", "--specification", spec, "--parallelism", "1",
               "--time-limit-fuzz", a.duration, "--time-limit-run", a.run_limit,
               "--output-path", a.out / "meatbox-ios.bin", "--", script, "--_driver-wrap",
               a.wda_url, campaign, stage, a.fixtures, a.driver, "--bundle-id", a.bundle_id,
               "--wda-url", a.wda_url, "--simulator-udid", a.udid, "--source-format", "xml",
               "--exclude-attributes",
               "accessible,hittable,nativeAccessibilityElement,nativeFrame,minValue,maxValue",
               "--no-simulator-hid"]
    if a.mjpeg_url:
        command.extend(["--mjpeg-url", a.mjpeg_url])
    if a.profile:
        command.append("--profile")
    with sp.Popen(command) as process:
        try:
            return process.wait()
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait()


def result(phase, before, after, live, baseline):
    inbox = after["screen"] == "inbox"
    listed = inbox and not after["query"] and after["rows"] > 0
    restored = listed and after["rows"] >= baseline
    card = after["screen"] == "card" and bool(after["active"])
    proof = after["active"] == "Keep this proof identifier?"
    return {
        "focus": after["searching"],
        "search": before["searching"] and inbox
                  and after["query"] == ("zzmeatboxnomatch" if live else "identifier")
                  and (after["noMatches"] if live else after["proofOnly"]),
        "reset": before["query"] and restored,
        "filters": after["screen"] == "filters",
        "select": inbox and after["scope"] == "To answer" and not after["otherSections"]
                  and after["rows"] > 0,
        "clear": before["scope"] == "To answer" and restored and not after["scope"],
        "settings": after["settings"],
        "done": before["settings"] and listed,
        "open": card and (live or proof),
        "actions": after["screen"] == "actions",
        "ask": after["asking"],
        "cancel": before["asking"] and card and (live or proof),
        "choose": not live and proof and card and after["selected"] and after["sendEnabled"],
        "send": not live and before["selected"] and before["sendEnabled"] and card and proof
                and after["receipt"] and after["shorter"],
    }.get(phase, False)


def applied(action, before, targets, live):
    if not before or not before["trigger"]:
        return None
    phase = before["phase"]
    if phase == "search":
        expected = {"TypeText": {"text": "zzmeatboxnomatch" if live else "identifier"}}
    else:
        key = "search" if phase == "focus" else phase
        expected = {"Tap": targets[key]}
    return (phase, before) if action == expected else None


def summarize(a):
    paths = sorted(a.out.glob("meatbox-ios*.bin"))
    actions, violations = Counter(), Counter()
    states = rejected = fatal = nonfatal = unreadable = 0
    required = {"inbox": {"inbox"}, "search": {"focus", "search", "reset"},
                "filters": {"filters", "select", "clear"}, "decision_card": {"open"},
                "ask_back": {"actions", "ask", "cancel"}, "settings": {"settings", "done"}}
    if not a.live:
        required["card_submission"] = {"choose", "send"}
    covered = set()
    for path in paths:
        before = pending = targets = None
        baseline = 0
        seen = set()
        try:
            command = [a.bombadil, "trace", "--json", path]
            with sp.Popen(command, stdout=sp.PIPE, text=True) as trace:
                for line in trace.stdout:
                    record = json.loads(line)
                    if record.get("error", {}).get("kind") == "time_limit":
                        continue
                    require("metadata" in record, record.get("error", "Missing metadata"))
                    meta = record["metadata"]
                    snapshots = {s["name"]: s["value"] for s in meta["snapshots"]}
                    after = snapshots["surface"]
                    controls = snapshots["controls"]
                    states += 1
                    fatal += controls["fatalLogs"]
                    nonfatal += controls["nonfatalLogs"]
                    violations.update(v["name"] for v in meta.get("violations") or [])
                    if after["screen"] == "inbox" and after["rows"]:
                        seen.add("inbox")
                    if not baseline and after["screen"] == "inbox" and not after["query"] \
                            and not after["scope"]:
                        baseline = after["rows"]
                    action = meta.get("action")
                    if action:
                        tag, = action
                        actions[tag] += 1
                        if meta.get("not_applied") is not None or meta["state"].get("actionError"):
                            rejected += 1
                            pending = None
                        elif tag != "Wait":
                            pending = applied(action, before, targets, a.live)
                        if pending and result(*pending, after, a.live, baseline):
                            seen.add(pending[0])
                            pending = None
                    before, targets = after, controls["targets"]
                require(trace.wait() == 0 and before is not None, "Missing or unreadable states")
            covered.update(key for key, steps in required.items() if steps <= seen)
        except (KeyError, ValueError, TypeError, AttributeError, OSError) as error:
            print(f"{path}: {error}", file=sys.stderr)
            unreadable += 1

    lines = [f"Runs: {len(paths)}", f"States: {states}", f"Steps: {sum(actions.values())}",
             f"Actions: {dict(actions)}", f"Violations: {sum(violations.values())}",
             f"By property: {dict(violations)}", f"Rejected actions: {rejected}",
             f"Fatal logs: {fatal}", f"Nonfatal logs: {nonfatal}", f"Unreadable: {unreadable}"]
    lines.extend(f"{key}={'yes' if key in covered else 'no'}" for key in required)
    summary = "\n".join(lines) + "\n"
    (a.out / "summary.txt").write_text(summary)
    print(summary, end="")
    return int(not states or bool(violations or rejected or fatal or unreadable)
               or covered != required.keys())


def interrupt(signum, frame):
    raise SystemExit(128 + signum)


def main():
    if sys.argv[2:3] == ["--_driver-wrap"]:
        driver(*sys.argv[3:])
    a = options()
    preflight(a)
    if a.doctor:
        return 0
    signal.signal(signal.SIGINT, interrupt)
    signal.signal(signal.SIGTERM, interrupt)
    code = 0
    try:
        with ExitStack() as cleanup:
            code = run(a, cleanup)
    except SystemExit as stop:
        code = stop.code
    except Exception as error:
        print(f"Campaign failed: {error}", file=sys.stderr)
        code = code or 1
    if a.out and a.out.is_dir() and (not code or any(a.out.glob("meatbox-ios*.bin"))):
        summary = summarize(a)
        code = code or summary
    return code if code >= 0 else 128 - code


try:
    sys.exit(main())
except (OSError, ValueError, KeyError, TypeError, sp.CalledProcessError) as error:
    sys.exit(f"bombadil-ios: {error}")
PY
