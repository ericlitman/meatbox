#!/usr/bin/env python3
import contextlib
import json
import runpy
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ui_check = runpy.run_path(str(ROOT / "scripts/ui-check.py"))
fake_t3 = runpy.run_path(str(ROOT / "scripts/fake-t3.py"))
BUNDLE_ID = ui_check["MAC_BUNDLE_ID"]
QUESTION = "Which interval should the availability report use?"


def required(tool):
    return shutil.which(tool) or sys.exit(f"Missing: {tool}")


GUI_SESSION = required("bombadil-run-in-gui-session")
DRIVER = required("bombadil-macos")


class App:
    def __init__(self, bundle, home, results, t3_home=None, include_main_menu=False):
        self.bundle, self.results, self.image, self.state = bundle, results, None, None
        if t3_home is None:
            t3_home = home / "no-t3"
            t3_home.mkdir()
        environment = {"HOME": home, "CFFIXED_USER_HOME": home, "T3CODE_HOME": t3_home}
        command = [GUI_SESSION, DRIVER]
        if include_main_menu:
            command += ["--include-main-menu"]
        command += ["--arg", "-localServiceStopped", "--arg", "YES"]
        for name, value in environment.items():
            command += ["--env", f"{name}={value}"]
        self.driver = subprocess.Popen(
            [*command, "--", bundle / "Contents/MacOS/Meatbox"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
        )
        try:
            while self.state is None:
                self.read()
        except BaseException:
            self.quit()
            raise

    def read(self):
        line = self.driver.stdout.readline()
        if not line:
            sys.exit("The app driver ended")
        message = json.loads(line)
        for blob in message.get("blobs") or []:
            self.image = self.driver.stdout.read(blob["bytes"])
        if message["type"] == "error":
            sys.exit(message["message"])
        self.state = message.get("state")

    def send(self, message):
        self.driver.stdin.write(json.dumps(message).encode() + b"\n")
        self.driver.stdin.flush()

    def act(self, action):
        self.send({"type": "apply_action", "action": action})
        self.read()

    def nodes(self):
        waiting = list(self.state.get("windows") or [])
        while waiting:
            node = waiting.pop(0)
            yield node
            waiting += node.get("children") or []

    def find(self, text, role):
        for node in self.nodes():
            labels = [str(node.get(key)) for key in ("title", "description", "value")]
            if node["role"] == role and any(text in label for label in labels):
                return node
        return None

    def wait_for(self, text, role="AXStaticText"):
        def present():
            self.act({"Wait": {"ms": 500}})
            return self.find(text, role)

        return ui_check["wait_until"](present, 60, f"The app never showed {text}")

    def press(self, text):
        self.act({"Press": {"path": self.wait_for(text, "AXButton")["path"]}})

    def wait_until_closed(self):
        def closed():
            self.act({"Wait": {"ms": 500}})
            return not self.find("Send", "AXButton")

        ui_check["wait_until"](closed, 30, "The answered card stayed open")

    def open(self, *links):
        subprocess.run(["open", "-a", self.bundle, *links], check=True)

    def record_failure(self):
        self.screenshot("failure")
        (self.results / "failure.json").write_text(json.dumps(self.state, indent=2))

    def screenshot(self, name):
        if self.image:
            (self.results / f"{name}.jpg").write_bytes(self.image)

    def command(self, key):
        self.act({"Key": {"key": key, "modifiers": ["command"]}})

    def settings_nodes(self):
        windows = self.state.get("windows") or []
        waiting = [each for each in windows if each.get("title") == "Settings"]
        while waiting:
            node = waiting.pop(0)
            yield node
            waiting = (node.get("children") or []) + waiting

    def quit(self):
        self.driver.communicate(b'{"type": "terminate"}\n')


def pair(app, server, home):
    app.open(server.pairing_uri)
    app.wait_for("Connect your inbox")
    app.press("Continue")
    app.wait_for("Connect to ")
    app.press("Connect")
    app.wait_for("Connected to ")
    if not (home / "Library/Application Support/Meatbox/accounts").exists():
        sys.exit("The app did not use the temporary home")


def forget_preferences():
    subprocess.run(["defaults", "delete", BUNDLE_ID], stderr=subprocess.DEVNULL)


@contextlib.contextmanager
def private_keychain(home):
    environment = ui_check["isolated_environment"](home) | {"CFFIXED_USER_HOME": str(home)}
    for folder in ("Keychains", "Preferences"):
        (home / "Library" / folder).mkdir(parents=True)
    keychain = home / "Library/Keychains/login.keychain-db"

    def security(*arguments):
        command = [GUI_SESSION, "/usr/bin/security", *arguments, keychain]
        ui_check["run"](*command, env=environment, stdin=subprocess.DEVNULL)

    security("create-keychain", "-p", "")
    try:
        security("default-keychain", "-s")
        security("set-keychain-settings")
        yield
    finally:
        security("delete-keychain")


@contextlib.contextmanager
def paired_app(bundle, results, t3_home=None, include_main_menu=False, **server_options):
    forget_preferences()
    try:
        with (
            tempfile.TemporaryDirectory(prefix="meatbox-ui-check-home-") as home,
            private_keychain(Path(home)) if t3_home else contextlib.nullcontext(),
            ui_check["seeded_server"](ROOT / "meatbox", **server_options) as server,
        ):
            app = App(bundle, Path(home), results, t3_home, include_main_menu=include_main_menu)
            try:
                pair(app, server, Path(home))
                yield app, server
            except BaseException:
                app.record_failure()
                raise
            finally:
                app.quit()
    finally:
        forget_preferences()


def answer_card(bundle, results):
    with paired_app(bundle, results) as (app, server):
        app.press(QUESTION)
        app.press("Daily")
        app.screenshot("card")
        app.press("Send")
        app.wait_until_closed()
        app.open()
        app.press(QUESTION)
        app.wait_for("Your answer")
        app.wait_for("Daily")
        app.screenshot("receipt")
        return ui_check["server_agrees"](server, "answer-card")


HOSTS = {
    "studio": "Studio",
    "travel": "Travel Mac",
    "office": "Office Mac",
    "home": "Home Server",
    "build": "Build Mac",
}
RESTRICTED = "Needs Full access in T3 Code"
EXPIRED = "Link expired in T3 Code"
NEEDS_HTTPS = "Needs an HTTPS server address"
INCOMPLETE = "Publisher setup incomplete"
CONFLICT = "Existing “meatbox” entry in T3 Code"


def check(condition, problem):
    if not condition:
        sys.exit(problem)


def label(node):
    named = node.get("title") or node.get("description")
    if node["role"] == "AXButton":
        return named or ""
    return f"{named or ''} {node.get('value') or ''}"


def host_row(app, host):
    nodes = [(node["role"], label(node)) for node in app.settings_nodes()]
    starts = [index for index, (_, text) in enumerate(nodes) if HOSTS[host] in text]
    if not starts:
        return None
    ends = ["Uninstall", "Advanced", *(name for key, name in HOSTS.items() if key != host)]
    row = []
    for role, text in nodes[starts[0] :]:
        if any(end in text for end in ends):
            break
        row.append((role, text))
    texts = " ".join(text for role, text in row if role != "AXButton")
    return texts, [text for role, text in row if role == "AXButton"]


def wait_for_row(app, host, status, buttons=()):
    def shown():
        app.act({"Wait": {"ms": 250}})
        row = host_row(app, host)
        return row and status in row[0] and row[1] == list(buttons)

    ui_check["wait_until"](shown, 60, f"{HOSTS[host]} never showed {status} with {buttons}")
    print(f"{HOSTS[host]}: {status} {list(buttons)}", flush=True)


def wait_until_ready(app, host):
    def cleared():
        app.act({"Wait": {"ms": 250}})
        return app.find("Sync hosts", "AXButton") and not host_row(app, host)

    ui_check["wait_until"](cleared, 90, f"{HOSTS[host]} never finished")
    print(f"{HOSTS[host]}: set up and unlisted", flush=True)


def wait_for_sync(app, t3, after):
    def synced():
        app.act({"Wait": {"ms": 250}})
        return t3.count("t3_environment_links") > after

    ui_check["wait_until"](synced, 60, "No sync started")


def open_settings(app):
    app.command(",")
    app.wait_for("Uninstall", "AXButton")


def leave(app):
    subprocess.run(["open", "-a", "Finder"], check=True)
    app.act({"Wait": {"ms": 500}})


def return_to_app(app):
    app.act({"Activate": {}})


def show_hosts(app, name):
    def visible():
        uninstall = app.find("Uninstall", "AXButton")
        if uninstall and uninstall.get("onScreen"):
            return True
        area = next(node for node in app.settings_nodes() if node["role"] == "AXScrollArea")
        app.act({"Scroll": {"path": area["path"], "deltaY": -200}})
        return False

    ui_check["wait_until"](visible, 30, "The T3 Code section never scrolled into view")
    app.screenshot(name)


def narrow_settings(app):
    frame = next(app.settings_nodes())["frame"]
    edge, middle = frame["x"] + frame["width"] - 1, frame["y"] + frame["height"] / 2
    narrower = edge - frame["width"] + 360
    app.act({"Drag": {"fromX": edge, "fromY": middle, "toX": narrower, "toY": middle}})
    app.act({"Wait": {"ms": 500}})
    width = next(app.settings_nodes())["frame"]["width"]
    check(width == 360, f"Settings is {width} points wide")


def connect_t3(app, t3):
    app.command(",")
    app.press("Connect…")
    app.press("Use a code from T3 Code")
    ui_check["wait_until"](
        lambda: t3.count("POST /oauth/token"), 60, "The browser never approved access"
    )
    return_to_app(app)
    app.wait_for("Edit projects", "AXButton")


@contextlib.contextmanager
def held_sync(app, t3):
    before = t3.count("t3_environment_links")
    t3.links_open.clear()
    try:
        app.press("Sync hosts")
        wait_for_sync(app, t3, before)
        yield before
    finally:
        t3.links_open.set()


def settle(app):
    app.wait_for("Sync hosts", "AXButton")
    app.act({"Wait": {"ms": 3000}})


def loopback_stage(bundle, results, t3):
    t3.link("studio", HOSTS["studio"], access="approval-required")
    t3.link("travel", HOSTS["travel"], status="expired")
    t3.link("office", HOSTS["office"], status="unreachable")
    with paired_app(bundle, results, t3.home) as (app, _):
        connect_t3(app, t3)
        app.wait_for(RESTRICTED)
        app.screenshot("completion")
        open_settings(app)
        wait_for_row(app, "studio", RESTRICTED, ["Open T3 Code"])
        wait_for_row(app, "travel", EXPIRED, ["Open T3 Code"])
        wait_for_row(app, "office", "Offline")
        app.wait_for("Edit projects", "AXButton")
        show_hosts(app, "loopback-hosts")

        app.press("Open T3 Code")
        ui_check["wait_until"](lambda: t3.landed, 30, "The browser never opened T3 Code")
        opened = t3.landed[0]
        wanted = f"{t3.origin}/settings/connections#linked-environments"
        check(opened == wanted, f"The browser opened {opened}")
        print(f"Opened {opened}", flush=True)

        t3.link("studio", HOSTS["studio"])
        return_to_app(app)
        wait_for_row(app, "studio", NEEDS_HTTPS)

        with held_sync(app, t3) as before:
            t3.link("travel", HOSTS["travel"])
            leave(app)
            return_to_app(app)
        wait_for_sync(app, t3, before + 1)
        wait_for_row(app, "travel", NEEDS_HTTPS)
        settle(app)

        before = t3.count("t3_environment_links")
        app.command("w")
        open_settings(app)
        wait_for_sync(app, t3, before)
        print("Reopening Settings started a sync", flush=True)
        settle(app)

        with held_sync(app, t3) as before:
            leave(app)
            return_to_app(app)
            app.press("Cancel")
        settle(app)
        check(t3.count("t3_environment_links") == before + 1, "Cancel left a queued sync")
        print("Cancel dropped the queued sync", flush=True)


def publisher_setup(thread, folder, granted=True):
    command = shlex.split(thread["message"].splitlines()[-1])
    arguments = [each for each in command[1:] if granted or not each.startswith("--grant=")]
    return subprocess.Popen(
        [ROOT / "meatbox", "--state-dir", folder / "state", *arguments],
        env=ui_check["isolated_environment"](folder),
        stdout=subprocess.DEVNULL,
    )


def launched_once(app, t3, host):
    wait_for_row(app, host, "Setting up…")
    launches = t3.launched(host)
    check(len(launches) == 1, f"{HOSTS[host]} has {len(launches)} launched threads")
    check(t3.entries[host]["enabled"], f"{HOSTS[host]} was not registered")
    return launches[0]


def enroll(app, t3, host, folder):
    thread = launched_once(app, t3, host)
    private = folder / host
    private.mkdir()
    status = publisher_setup(thread, private).wait()
    check(status == 0, f"The setup command for {HOSTS[host]} exited {status}")
    thread["finished"].set()
    wait_until_ready(app, host)


def approve(app, t3, host, folder):
    thread = launched_once(app, t3, host)
    thread["finished"].set()
    wait_for_row(app, host, INCOMPLETE, ["Copy setup command"])
    private = folder / host
    private.mkdir()
    setup = publisher_setup(thread, private, granted=False)
    app.wait_for(f"Approve publisher on {HOSTS[host]}?")
    app.screenshot("approval")
    before = t3.count("t3_environment_links")
    app.press("Approve")
    wait_for_sync(app, t3, before)
    check(setup.wait() == 0, f"The setup command for {HOSTS[host]} failed after approval")
    wait_until_ready(app, host)


def burst(app, t3):
    launches = t3.count("t3_thread_launch")
    with held_sync(app, t3) as before:
        slowest = 0
        for _ in range(5):
            leave(app)
            return_to_app(app)
        for _ in range(5):
            app.command("w")
            started = time.monotonic()
            app.command(",")
            app.wait_for("Cancel", "AXButton")
            slowest = max(slowest, time.monotonic() - started)
    settle(app)
    syncs = t3.count("t3_environment_links") - before
    launched = t3.count("t3_thread_launch") - launches
    print(f"Burst: {syncs} syncs, {launched} launches, Settings opened in {slowest:.1f}s")
    check(syncs == 2 and launched == 0, "The burst did not cost the held sync plus one")


@contextlib.contextmanager
def tailnet(port):
    status = json.loads(ui_check["output"]("tailscale", "status", "--json"))
    host = status["Self"]["DNSName"].rstrip(".")
    command = ["tailscale", "serve", f"--https={port}", f"http://127.0.0.1:{port}"]
    process = subprocess.Popen(command, stdout=subprocess.DEVNULL)
    try:
        yield f"https://{host}:{port}"
    finally:
        process.terminate()
        process.wait()


def https_address(port, folder):
    return ui_check["tunnel"](port, folder) if shutil.which("cloudflared") else tailnet(port)


def https_stage(bundle, results, t3):
    t3.link("studio", HOSTS["studio"], access="approval-required")
    port = ui_check["free_port"]()
    with (
        tempfile.TemporaryDirectory(prefix="meatbox-ui-check-hosts-") as name,
        https_address(port, Path(name)) as public_url,
        paired_app(bundle, results, t3.home, port=port, public_url=public_url) as (app, _),
    ):
        folder = Path(name)
        connect_t3(app, t3)
        open_settings(app)
        wait_for_row(app, "studio", RESTRICTED, ["Open T3 Code"])
        leave(app)
        t3.link("studio", HOSTS["studio"])
        return_to_app(app)
        enroll(app, t3, "studio", folder)
        t3.link("travel", HOSTS["travel"])
        app.press("Sync hosts")
        approve(app, t3, "travel", folder)
        for host in ("office", "home", "build"):
            t3.link(host, HOSTS[host])
            app.press("Sync hosts")
            enroll(app, t3, host, folder)
        burst(app, t3)
        t3.entries["build"] = {"url": "https://other.example/mcp", "enabled": True}
        app.press("Sync hosts")
        wait_for_row(app, "build", CONFLICT)
        show_hosts(app, "conflict-520")
        narrow_settings(app)
        show_hosts(app, "conflict-360")


def linked_hosts(bundle, results):
    for stage in (loopback_stage, https_stage):
        name = stage.__name__.replace("_", "-")
        print(f"Stage: {name}", flush=True)
        with tempfile.TemporaryDirectory(prefix="meatbox-ui-check-t3-") as home:
            with fake_t3["FakeT3"](Path(home), results / f"{name}-t3.jsonl") as t3:
                stage(bundle, results, t3)
    return True


def menu_bar_item(app, menu_title):
    for bar in app.state.get("menuBar") or []:
        if bar.get("role") == "AXMenuBarItem" and label(bar).strip() == menu_title:
            return bar
    return None


def menu_item(app, menu_title, item_title):
    bar = menu_bar_item(app, menu_title)
    if bar is None:
        return None
    waiting = list(bar.get("children") or [])
    while waiting:
        node = waiting.pop(0)
        if node.get("role") == "AXMenuItem" and label(node).strip() == item_title:
            return node
        waiting += node.get("children") or []
    return None


def check_menu_enabled(app, menu_title, item_title, expected):
    bar = ui_check["wait_until"](
        lambda: (app.act({"Wait": {"ms": 250}}), menu_bar_item(app, menu_title))[1],
        30,
        f"Menu bar item {menu_title} never appeared",
    )
    app.act({"Press": {"path": bar["path"]}})
    try:
        item = ui_check["wait_until"](
            lambda: (app.act({"Wait": {"ms": 250}}), menu_item(app, menu_title, item_title))[1],
            15,
            f"{menu_title} -> {item_title} never appeared",
        )
        actual = item.get("enabled")
        check(
            actual is expected,
            f"{menu_title} -> {item_title} enabled={actual!r}, expected {expected!r}",
        )
    finally:
        if menu_item(app, menu_title, item_title) is not None:
            app.act({"Key": {"key": "escape"}})
            app.act({"Wait": {"ms": 250}})


def note_field(app):
    for node in app.nodes():
        if node.get("role") not in ("AXTextField", "AXTextArea"):
            continue
        labels = [str(node.get(key) or "") for key in ("title", "description", "placeholder")]
        if any("Note" in text or "Add a note" in text for text in labels):
            return node
    return None


def talk_it_through(bundle, results):
    draft = "draft before shortcut"
    with paired_app(bundle, results, include_main_menu=True) as (app, _):
        app.wait_for(QUESTION, "AXButton")
        check_menu_enabled(app, "File", "Talk It Through", False)
        app.command("t")
        app.act({"Wait": {"ms": 500}})
        check(app.find(QUESTION, "AXButton") is not None, "Cmd-T left Inbox")
        check(
            app.find("Couldn’t open the conversation", "AXStaticText") is None,
            "Cmd-T showed an unavailable conversation alert in Inbox",
        )

        app.press(QUESTION)
        app.wait_for("Send", "AXButton")
        button = app.wait_for("Talk it through", "AXButton")
        check(
            button.get("help") == "Talk it through (⌘T)",
            f"Unexpected Talk it through help: {button.get('help')!r}",
        )
        button_label = button.get("title") or button.get("description")
        check(button_label == "Talk it through", f"Unexpected label: {button_label!r}")
        check_menu_enabled(app, "File", "Talk It Through", True)
        app.screenshot("card")

        more = app.wait_for("More", "AXMenuButton")
        app.act({"Press": {"path": more["path"]}})
        ask_back = app.wait_for("Ask back", "AXMenuItem")
        app.act({"Press": {"path": ask_back["path"]}})
        app.wait_for("Send Question", "AXButton")
        check_menu_enabled(app, "File", "Talk It Through", False)
        app.press("Cancel")
        ui_check["wait_until"](
            lambda: (
                app.act({"Wait": {"ms": 250}}),
                app.find("Send Question", "AXButton") is None,
            )[1],
            15,
            "Ask back sheet never closed",
        )
        check_menu_enabled(app, "File", "Talk It Through", True)

        field = ui_check["wait_until"](
            lambda: (app.act({"Wait": {"ms": 250}}), note_field(app))[1],
            30,
            "The Note field never appeared",
        )
        app.act({"Press": {"path": field["path"]}})
        app.act({"TypeText": {"path": field["path"], "text": draft}})
        ui_check["wait_until"](
            lambda: (app.act({"Wait": {"ms": 250}}), (note_field(app) or {}).get("value") == draft)[
                1
            ],
            15,
            "The Note field never received the draft text",
        )
        app.command("t")
        app.wait_until_closed()
        check(
            app.find("Couldn’t open the conversation", "AXStaticText") is None,
            "Cmd-T showed an unavailable conversation alert",
        )

        app.open()

        def reopened():
            app.act({"Wait": {"ms": 500}})
            if app.find("Send", "AXButton"):
                return True
            row = app.find(QUESTION, "AXButton")
            if row:
                app.act({"Press": {"path": row["path"]}})
            return False

        ui_check["wait_until"](reopened, 30, "The card did not reopen")
        restored = ui_check["wait_until"](
            lambda: (app.act({"Wait": {"ms": 250}}), note_field(app))[1],
            30,
            "The Note field did not reappear",
        )
        check(
            restored.get("value") == draft,
            f"Reopened draft did not match: {restored.get('value')!r}",
        )
        app.screenshot("reopened")
        return True


FLOWS = {
    "answer-card": answer_card,
    "linked-hosts": linked_hosts,
    "talk-it-through": talk_it_through,
}


def main(flow):
    bundle, results = ROOT / "Meatbox.app", ROOT / "results"
    ui_check["require_isolated"](bundle)
    doctor = [ROOT / "scripts/bombadil-mac.sh", "--doctor", "--gui-wrapper", GUI_SESSION]
    subprocess.run(doctor, check=True)
    results.mkdir()
    return 0 if FLOWS[flow](bundle, results) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
