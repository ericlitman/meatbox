#!/usr/bin/env python3
import json
import runpy
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ui_check = runpy.run_path(str(ROOT / "scripts/ui-check.py"))
BUNDLE_ID = ui_check["MAC_BUNDLE_ID"]
QUESTION = "Which interval should the availability report use?"


def required(tool):
    return shutil.which(tool) or sys.exit(f"Missing: {tool}")


GUI_SESSION = required("bombadil-run-in-gui-session")
DRIVER = required("bombadil-macos")


class App:
    def __init__(self, bundle, home, results):
        self.bundle, self.results, self.image, self.state = bundle, results, None, None
        no_t3 = home / "no-t3"
        no_t3.mkdir()
        environment = {"HOME": home, "CFFIXED_USER_HOME": home, "T3CODE_HOME": no_t3}
        command = [GUI_SESSION, DRIVER, "--arg", "-localServiceStopped"]
        command += ["--arg", "YES"]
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


def answer_card(app):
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


FLOWS = {"answer-card": answer_card}


def forget_preferences():
    subprocess.run(["defaults", "delete", BUNDLE_ID], stderr=subprocess.DEVNULL)


def main(flow):
    bundle, results = ROOT / "Meatbox.app", ROOT / "results"
    ui_check["require_isolated"](bundle)
    doctor = [ROOT / "scripts/bombadil-mac.sh", "--doctor", "--gui-wrapper", GUI_SESSION]
    subprocess.run(doctor, check=True)
    results.mkdir()
    forget_preferences()
    try:
        with (
            tempfile.TemporaryDirectory(prefix="meatbox-ui-check-home-") as home,
            ui_check["seeded_server"](ROOT / "meatbox") as server,
        ):
            app = App(bundle, Path(home), results)
            try:
                pair(app, server, Path(home))
                FLOWS[flow](app)
            except BaseException:
                app.record_failure()
                raise
            finally:
                app.quit()
            return 0 if ui_check["server_agrees"](server, flow) else 1
    finally:
        forget_preferences()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
