#!/usr/bin/env python3
import argparse
import contextlib
import hashlib
import json
import os
import plistlib
import re
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request
import zipfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
CACHE = Path.home() / ".cache/meatbox-ui-check"
CARD = REPO / "skills/meatbox/references/examples/create/advisory_choice.json"
CARDS = {"long-note-pictures": CARD.with_name("before_after.json")}
FLOWS = {
    "answer-card": "testAnswerCard",
    "background-draft": "testBackgroundDraft",
    "send-left": "testSendLeft",
    "send-middle": "testSendMiddle",
    "send-right": "testSendRight",
    "long-note": "testLongNote",
    "long-note-middle": "testLongNoteMiddle",
    "long-note-pictures": "testLongNotePictures",
}
SHORT_NOTE = {"selectedChoiceId": "daily", "note": "synthetic note"}
LONG_NOTE = """line one
line two
line three
line four
line five
line six
line seven
line eight"""
EXPECTED_ANSWERS = {
    "answer-card": {"selectedChoiceId": "daily"},
    "send-left": SHORT_NOTE,
    "send-middle": SHORT_NOTE,
    "send-right": SHORT_NOTE,
    "long-note": {"selectedChoiceId": "daily", "note": LONG_NOTE},
    "long-note-middle": {
        "selectedChoiceId": "daily",
        "note": LONG_NOTE.replace("line three", "line three\nline added"),
    },
    "long-note-pictures": {"selectedChoiceId": "accept", "note": LONG_NOTE},
}
EXPECTED_DRAFTS = {
    "background-draft": {
        "selectedChoiceId": "daily",
        "note": "background draft note\nforeground edit",
    },
}
MAC_FLOWS = ["answer-card", "linked-hosts", "talk-it-through"]
MAC_BUNDLE_ID = "com.meatbox.uicheck.mac"
UNSIGNED = [
    "CODE_SIGNING_ALLOWED=NO",
    "CODE_SIGNING_REQUIRED=NO",
    "CODE_SIGN_IDENTITY=",
    "DEVELOPMENT_TEAM=",
    "PROVISIONING_PROFILE_SPECIFIER=",
]
QUEUE_SECONDS = 300
POLL_SECONDS = 15
NOTHING_TESTED = 75


def run(*command, **options):
    return subprocess.run([str(part) for part in command], check=True, **options)


def output(*command, **options):
    return run(*command, stdout=subprocess.PIPE, text=True, **options).stdout.strip()


def wait_until(ready, seconds, problem):
    deadline = time.monotonic() + seconds
    while not (value := ready()):
        if time.monotonic() > deadline:
            sys.exit(problem)
        time.sleep(1)
    return value


def results_folder(flow):
    return Path(tempfile.mkdtemp(prefix=f"meatbox-ui-check-{flow}-"))


def build(surface, ref):
    sha = output("git", "rev-parse", "--verify", f"{ref}^{{commit}}", cwd=REPO)
    if ref == "HEAD" and output("git", "status", "--porcelain", cwd=REPO):
        sys.exit("Commit or remove your changes first. A build is stored under its commit.")
    built = CACHE / sha / surface
    if not built.exists():
        built.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=CACHE, prefix="build-") as folder:
            tree, staged = Path(folder, "tree"), Path(folder, "built")
            staged.mkdir()
            run("git", "worktree", "add", "--quiet", "--detach", tree, sha, cwd=REPO)
            try:
                build_tree(surface, sha, tree, staged)
            finally:
                run("git", "worktree", "remove", "--force", tree, cwd=REPO)
            staged.rename(built)
    print(built)


def build_tree(surface, sha, tree, staged):
    products = tree / "DerivedData/Build/Products"
    if surface == "mac":
        settings = [*UNSIGNED, f"MEATBOX_BUNDLE_PREFIX={MAC_BUNDLE_ID.removesuffix('.mac')}"]
        target = ["-scheme", "MeatboxMac", "-destination", "platform=macOS", *settings, "build"]
    else:
        platform = {"simulator": "iOS Simulator", "device": "iOS"}[surface]
        target = ["-scheme", "MeatboxiOSUITests", "-destination", f"generic/platform={platform}"]
        target += ["build-for-testing"]
    steps = 'cargo build -p meatbox-cli && exec xcodebuild -quiet "$@"'
    command = ["/bin/bash", "-c", steps, "_", "-project", "Apps/Meatbox.xcodeproj"]
    command += ["-derivedDataPath", "DerivedData", *target]
    if shutil.which("heavy-run-turn"):
        command = ["heavy-run-turn", f"ui-check-{surface}-{sha[:7]}", "--", *command]
    run(*command, cwd=tree, stdout=sys.stderr)
    shutil.copy2(tree / "target/debug/meatbox", staged)
    if surface == "mac":
        app = products / "Debug/Meatbox.app"
        require_isolated(app)
        app.rename(staged / app.name)
    else:
        products.rename(staged / "Products")


def require_isolated(app):
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    entitlements = subprocess.run(
        ["codesign", "-d", "--entitlements", "-", "--xml", app], capture_output=True
    ).stdout
    problems = {
        f"its bundle ID is not {MAC_BUNDLE_ID}": info["CFBundleIdentifier"] != MAC_BUNDLE_ID,
        "it has a provisioning profile": (app / "Contents/embedded.provisionprofile").exists(),
        "it has entitlements": bool(entitlements),
        "it names an iCloud container": bool(info["ICloudContainer"]),
        "it names a team keychain group": info["EnrollmentAccessGroup"].endswith(
            ".com.meatbox.enrollment"
        ),
    }
    if found := [problem for problem, present in problems.items() if present]:
        sys.exit(f"{app} could reach a real account: {', '.join(found)}")


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def healthy(url):
    try:
        with urllib.request.urlopen(f"{url}/health", timeout=10) as response:
            return response.status == 200
    except OSError:
        return False


class SeededServer:
    def __init__(self, binary, folder, url, owner_token, card):
        self.binary, self.folder, self.card = binary, folder, card
        self.environment = isolated_environment(folder)
        self.owner = {"MEATBOX_URL": url, "MEATBOX_TOKEN": owner_token}

    def cli(self, *arguments, **environment):
        command = [self.binary, "--state-dir", self.folder / "publisher", *arguments]
        return json.loads(output(*command, env=self.environment | environment))

    def seed(self):
        self.cli("project", "create", "demo", **self.owner)
        publisher = self.cli("pair", "create", "--kind", "publisher", **self.owner)
        self.cli("join", publisher["pairingUri"])
        asked = self.cli("ask", "-p", "demo", "--poll", "--file", self.card)
        self.request_id = asked["requestId"]
        device = ["--kind", "owner_device", "--all-projects", "--operation", "*"]
        offer = self.cli("pair", "create", *device, "--ttl-seconds", "10800", **self.owner)
        self.pairing_uri = offer["pairingUri"]

    def answer(self):
        found = self.cli("get", self.request_id)
        state = found["request"]["revision"]["state"]
        return state, ((found["outcome"] or {}).get("submission") or {}).get("answer") or {}

    def answered(self, expected):
        state, answer = self.answer()
        found = {field: answer.get(field) for field in expected}
        print(f"Server readback: state={state} answer={json.dumps(found)}")
        return state == "answered" and found == expected

    def draft(self):
        request = urllib.request.Request(
            f"{self.owner['MEATBOX_URL']}/v1/sync/snapshot",
            headers={
                "Authorization": f"Bearer {self.owner['MEATBOX_TOKEN']}",
                "X-Meatbox-Schema-Version": "1",
            },
        )
        with urllib.request.urlopen(request, timeout=10) as response:
            snapshot = json.loads(response.read())
        for entry in snapshot.get("drafts") or []:
            draft = entry.get("draft") or {}
            if draft.get("requestId") == self.request_id:
                return entry.get("draftVersion", 0), draft
        return 0, {}

    def drafted(self, expected):
        version, draft = self.draft()
        reply = next(
            (item.get("note") for item in draft.get("items") or [] if item.get("itemId") == "reply:text"),
            None,
        )
        found = {"selectedChoiceId": draft.get("selectedChoiceId"), "note": reply}
        print(f"Server draft readback: version={version} draft={json.dumps(found)}")
        return version >= 2 and found == expected


def server_agrees(server, flow):
    if flow in EXPECTED_ANSWERS:
        return server.answered(EXPECTED_ANSWERS[flow])
    if flow in EXPECTED_DRAFTS:
        return server.drafted(EXPECTED_DRAFTS[flow])
    return True


def isolated_environment(folder):
    return {"HOME": str(folder), "PATH": os.environ["PATH"]}


def stop_bonjour_advertisement(server):
    subprocess.run(["pkill", "-P", str(server.pid), "-x", "dns-sd"])


@contextlib.contextmanager
def seeded_server(binary, port=None, public_url=None, card=CARD):
    port = port or free_port()
    local_url = f"http://127.0.0.1:{port}"
    with tempfile.TemporaryDirectory(prefix="meatbox-ui-check-server-") as name:
        folder = Path(name)
        command = [binary, "--state-dir", folder / "server", "serve"]
        command += ["--data-dir", folder / "data", "--bind", f"127.0.0.1:{port}"]
        command += ["--bootstrap-owner", "--json-startup"]
        command += ["--public-url", public_url] if public_url else []
        with open(folder / "serve.log", "w") as log:
            process = subprocess.Popen(
                command, stdout=subprocess.PIPE, stderr=log, env=isolated_environment(folder)
            )
        try:
            line = process.stdout.readline()
            if not line:
                sys.exit(f"The server did not start: {(folder / 'serve.log').read_text()}")
            url = public_url or local_url
            wait_until(lambda: healthy(url), 180, "The server did not become reachable")
            stop_bonjour_advertisement(process)
            owner_token = json.loads(line)["ownerToken"]
            server = SeededServer(binary, folder, local_url, owner_token, card=card)
            server.seed()
            yield server
        finally:
            process.terminate()
            process.wait()


def server_binary(arguments):
    return (arguments.server or arguments.app / "meatbox").resolve()


def only(folder, pattern):
    (found,) = folder.glob(pattern)
    return found


def simulator(arguments):
    results = results_folder(arguments.flow)
    test = ["-xctestrun", only(arguments.app / "Products", "*.xctestrun")]
    test += ["-destination", f"id={arguments.udid}", "-parallel-testing-enabled", "NO"]
    test += [f"-only-testing:MeatboxiOSUITests/Flows/{FLOWS[arguments.flow]}"]
    test += ["-resultBundlePath", results / "Flows.xcresult"]
    card = CARDS.get(arguments.flow, CARD)
    with seeded_server(server_binary(arguments), card=card) as server:
        environment = os.environ | {"TEST_RUNNER_MEATBOX_PAIR_URI": server.pairing_uri}
        command = ["xcodebuild", "-quiet", "test-without-building", *map(str, test)]
        passed = subprocess.run(command, env=environment).returncode == 0
        answered = server_agrees(server, arguments.flow)
    print(f"Results: {results}")
    return 0 if passed and answered else 1


def mac(arguments):
    app = arguments.app / "Meatbox.app"
    require_isolated(app)
    host, results = arguments.host, results_folder(arguments.flow)
    remote = f"/tmp/meatbox-ui-check-{secrets.token_hex(6)}"
    parts = ["scripts", "fixtures/synthetic/walkthrough", CARD.relative_to(REPO)]
    ssh = ["-e", "ssh -o BatchMode=yes -o ConnectTimeout=10"]
    run("rsync", "-azR", *ssh, *parts, f"{host}:{remote}/", cwd=REPO)
    run("rsync", "-az", *ssh, app, f"{host}:{remote}/")
    run("rsync", "-az", *ssh, server_binary(arguments), f"{host}:{remote}/meatbox")
    remote_path = 'PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"'
    script = f'{remote_path} exec caffeinate -u -i -d -s python3 "$1/scripts/ui-check-mac.py" "$2"'
    turn = ["test-mac-run", host, f"ui-check-{arguments.flow}", "--", "/bin/bash", "-c", script]
    status = subprocess.run([*turn, "_", remote, arguments.flow]).returncode
    subprocess.run(["rsync", "-az", *ssh, f"{host}:{remote}/results/", results])
    forget = "import shutil, sys; shutil.rmtree(sys.argv[1])"
    subprocess.run(["ssh", "-o", "BatchMode=yes", host, f"python3 -c '{forget}' {remote}"])
    print(f"Results: {results}")
    return status


def farm(operation, *arguments):
    command = ["aws", "devicefarm", operation, "--region", "us-west-2", "--output", "json"]
    return json.loads(output(*command, *arguments))


def device_farm(arguments):
    for key in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY"):
        if value := os.environ.get(f"DEVICEFARM_{key}"):
            os.environ[key] = value
    wanted = os.environ.get("MEATBOX_DEVICE_FARM_PROJECT")
    missing = [] if wanted else ["MEATBOX_DEVICE_FARM_PROJECT"]
    missing += [tool for tool in ("aws", "cloudflared") if not shutil.which(tool)]
    if missing:
        sys.exit(f"Missing: {', '.join(missing)}")
    projects = {each["name"]: each["arn"] for each in farm("list-projects")["projects"]}
    if wanted not in projects:
        sys.exit("MEATBOX_DEVICE_FARM_PROJECT names no Device Farm project")
    project = projects[wanted]
    name = f"meatbox-{arguments.app.resolve().parent.name}-{arguments.flow}"
    if arguments.server:
        name += f"-server-{hashlib.sha256(arguments.server.read_bytes()).hexdigest()}"
    if not arguments.rerun and (saved := saved_run(project, name)):
        status = report(saved, arguments.flow)
        print("This is the saved phone result. It does not include a server readback.")
        return status
    return new_run(project, name, arguments)


def saved_run(project, name):
    while True:
        useful = [
            each
            for each in farm("list-runs", "--arn", project)["runs"]
            if each["name"] == name
            and (each["status"] != "COMPLETED" or each["result"] in ("PASSED", "FAILED"))
        ]
        if not useful:
            return None
        newest = max(useful, key=lambda each: each["created"])
        if newest["status"] == "COMPLETED":
            return newest
        print("Joining a run that another caller started", flush=True)
        if finished(newest)["result"] == "STOPPED":
            time.sleep(2 * POLL_SECONDS)


def finished(started, queue_seconds=float("inf")):
    current, shown = started, None
    while current["status"] != "COMPLETED":
        checked_at = time.monotonic()
        jobs = farm("list-jobs", "--arn", current["arn"])["jobs"]
        phone_busy = any(job["status"] == "PENDING_DEVICE" for job in jobs)
        if current["status"] != shown:
            shown = current["status"]
            print(f"{time.strftime('%T')} {shown}", flush=True)
        if phone_busy and queue_seconds <= 0:
            print("The phone is still busy. Stopping this run.", flush=True)
            farm("stop-run", "--arn", current["arn"])
            queue_seconds = float("inf")
        time.sleep(POLL_SECONDS)
        current = farm("get-run", "--arn", current["arn"])["run"]
        if phone_busy:
            queue_seconds -= time.monotonic() - checked_at
    return current


def new_run(project, name, arguments):
    port, card = free_port(), CARDS.get(arguments.flow, CARD)
    with tempfile.TemporaryDirectory(prefix="meatbox-ui-check-proof-") as folder:
        packages = proof_packages(arguments.app / "Products", Path(folder))
        with (
            tunnel(port, Path(folder)) as public_url,
            seeded_server(server_binary(arguments), port, public_url, card=card) as server,
        ):
            spec = Path(folder, "spec.yml")
            spec.touch(mode=0o600)
            spec.write_text(test_spec(server.pairing_uri, FLOWS[arguments.flow]))
            app = upload(project, packages["MeatboxiOS"], "IOS_APP")
            runner = packages["MeatboxiOSUITests-Runner"]
            test = {
                "type": "XCTEST_UI",
                "testPackageArn": upload(project, runner, "XCTEST_UI_TEST_PACKAGE"),
                "testSpecArn": upload(project, spec, "XCTEST_UI_TEST_SPEC"),
            }
            completed = first_available_phone(project, name, app, test)
            if not completed:
                print("No suitable iPhone became free. Nothing was tested.")
                return NOTHING_TESTED
            status = report(completed, arguments.flow)
            answered = server_agrees(server, arguments.flow)
    if status == 0 and not answered:
        print("The phone passed but the server has no answer. Run again with --rerun.")
        return 1
    return status


def first_available_phone(project, name, app, test):
    for phone in phones(project):
        print(f"Phone: {phone['name']} (iOS {phone['os']})", flush=True)
        chosen = [{"attribute": "ARN", "operator": "IN", "values": [phone["arn"]]}]
        selection = json.dumps({"filters": chosen, "maxDevices": 1})
        request = ["--project-arn", project, "--name", name, "--app-arn", app]
        request += ["--device-selection-configuration", selection, "--test", json.dumps(test)]
        scheduled = farm("schedule-run", *request)["run"]
        try:
            completed = finished(scheduled, QUEUE_SECONDS)
        except BaseException:
            farm("stop-run", "--arn", scheduled["arn"])
            raise
        if completed["result"] != "STOPPED":
            return completed
    return None


def phones(project):
    suitable = [
        each
        for each in farm("list-devices", "--arn", project)["devices"]
        if (each["platform"], each["formFactor"], each["type"]) == ("IOS", "PHONE", "PHYSICAL")
        and int(each["os"].split(".")[0]) >= 18
        and each["availability"] in ("HIGHLY_AVAILABLE", "AVAILABLE")
    ]
    return sorted(suitable, key=lambda each: each["availability"] != "HIGHLY_AVAILABLE")


@contextlib.contextmanager
def tunnel(port, folder):
    log = folder / "tunnel.log"
    command = ["cloudflared", "tunnel", "--config", "/dev/null", "--no-autoupdate"]
    with open(log, "w") as stream:
        process = subprocess.Popen([*command, "--url", f"http://127.0.0.1:{port}"], stderr=stream)

    def connected_url():
        text = log.read_text()
        found = re.search(r"https://[a-z0-9-]+\.trycloudflare\.com", text)
        return found[0] if found and "Registered tunnel connection" in text else None

    try:
        yield wait_until(connected_url, 60, "The tunnel did not start")
    finally:
        process.terminate()
        process.wait()


def proof_packages(products, folder):
    built = only(products, "*-iphoneos")
    packages = {}
    for name in ("MeatboxiOS", "MeatboxiOSUITests-Runner"):
        payload = folder / name / "Payload"
        payload.mkdir(parents=True)
        source, copy = built / f"{name}.app", payload / f"{name}.app"
        run("cp", "-R", source, copy)
        if name == "MeatboxiOS":
            blank_keychain_group(source, copy)
        packages[name] = folder / f"{name}.ipa"
        run("zip", "-qry", packages[name], "Payload", cwd=payload.parent)
    return packages


def keychain_groups(app):
    plists = {path: plistlib.loads(path.read_bytes()) for path in app.rglob("Info.plist")}
    return {
        path.relative_to(app): info["EnrollmentAccessGroup"]
        for path, info in plists.items()
        if "EnrollmentAccessGroup" in info
    }


def blank_keychain_group(source, copy):
    before = keychain_groups(source)
    for path in before:
        run("plutil", "-replace", "EnrollmentAccessGroup", "-string", "", copy / path)
    if any(keychain_groups(copy).values()) or keychain_groups(source) != before:
        sys.exit("The keychain group must be blank in the proof copy only")


def test_spec(pairing_uri, method):
    return f"""version: 0.1
ios_test_host: macos_tahoe
phases:
  install:
    commands:
      - devicefarm-cli use xcode 27
  test:
    commands:
      - |-
        export TEST_RUNNER_MEATBOX_PAIR_URI='{pairing_uri}'
        cd "$DEVICEFARM_XCTEST_BUILD_DIRECTORY"
        xcodebuild test-without-building -destination id=$DEVICEFARM_DEVICE_UDID \\
          -xctestrun $DEVICEFARM_XCUITESTRUN_FILE \\
          -derivedDataPath $DEVICEFARM_DERIVED_DATA_PATH \\
          -resultBundlePath $DEVICEFARM_LOG_DIR/Flows.xcresult \\
          -only-testing:MeatboxiOSUITests/Flows/{method}
artifacts:
  - $DEVICEFARM_LOG_DIR
"""


def upload(project, path, kind):
    request = ["--project-arn", project, "--name", path.name, "--type", kind]
    created = farm("create-upload", *request)["upload"]
    run("curl", "-fsS", "-T", path, created["url"])
    while (current := farm("get-upload", "--arn", created["arn"])["upload"])["status"] in (
        "INITIALIZED",
        "PROCESSING",
    ):
        time.sleep(3)
    if current["status"] != "SUCCEEDED":
        sys.exit(f"Device Farm refused {path.name}: {current.get('metadata')}")
    return current["arn"]


def report(completed, flow):
    results = results_folder(flow)
    for job in farm("list-jobs", "--arn", completed["arn"])["jobs"]:
        print(f"{job['device']['name']} (iOS {job['device']['os']}): {job['result']}")
        artifacts = farm("list-artifacts", "--arn", job["arn"], "--type", "FILE")["artifacts"]
        artifacts += farm("list-artifacts", "--arn", job["arn"], "--type", "LOG")["artifacts"]
        for artifact in artifacts:
            if artifact["type"] in ("CUSTOMER_ARTIFACT", "VIDEO", "DEVICE_LOG"):
                file = results / f"{artifact['type'].lower()}.{artifact['extension']}"
                run("curl", "-fsS", "-o", file, artifact["url"])
    archive = results / "customer_artifact.zip"
    if archive.exists():
        with zipfile.ZipFile(archive) as opened:
            opened.extractall(results)
    for bundle in results.rglob("Flows.xcresult"):
        read = ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", bundle]
        for failure in json.loads(output(*read))["testFailures"]:
            print(f"Failure: {failure['failureText']}")
    print(f"Result: {completed['result']}")
    print(f"Results: {results}")
    return 0 if completed["result"] == "PASSED" else 1


def stop(number, _):
    sys.exit(128 + number)


def main():
    parser = argparse.ArgumentParser(description="Build Meatbox and drive one flow through its UI.")
    commands = parser.add_subparsers(dest="command", required=True)
    command = commands.add_parser("build", help="build a commit once and print its folder")
    command.add_argument("surface", choices=["mac", "simulator", "device"])
    command.add_argument("--ref", default="HEAD")
    for name in ("simulator", "mac", "device-farm"):
        command = commands.add_parser(name, help=f"run a flow ({name})")
        command.add_argument("flow", choices=MAC_FLOWS if name == "mac" else FLOWS)
        command.add_argument("--app", type=Path, required=True, help="folder that build printed")
        command.add_argument("--server", type=Path, help="meatbox binary from another version")
        if name == "simulator":
            command.add_argument("--udid", required=True)
        elif name == "mac":
            command.add_argument("--host", required=True)
        else:
            command.add_argument("--rerun", action="store_true", help="ignore a saved result")
    arguments = parser.parse_args()
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    if arguments.command == "build":
        return build(arguments.surface, arguments.ref)
    return {"simulator": simulator, "mac": mac, "device-farm": device_farm}[arguments.command](
        arguments
    )


if __name__ == "__main__":
    sys.exit(main())
