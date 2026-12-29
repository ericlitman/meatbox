#!/usr/bin/env python3
import json
import os
import secrets
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlencode, urlsplit

LOCAL = "fake-t3-local"
PAGE = b"""<!doctype html><title>Fake T3 Code</title><p>Connections</p>
<script>fetch("/landed", {method: "POST", body: location.href})</script>"""


class FakeT3:
    def __init__(self, home, log):
        self.home, self.log = home, log
        self.links, self.entries, self.threads = {}, {}, {}
        self.calls, self.landed = [], []
        self.lock = threading.Lock()
        self.links_open = threading.Event()
        self.links_open.set()
        self.http = ThreadingHTTPServer(("127.0.0.1", 0), handler(self))
        self.http.daemon_threads = True
        self.origin = f"http://127.0.0.1:{self.http.server_port}"
        data = home / "userdata"
        data.mkdir(parents=True)
        (data / "environment-id").write_text(LOCAL)
        runtime = {"pid": os.getpid(), "origin": self.origin}
        (data / "server-runtime.json").write_text(json.dumps(runtime))

    def __enter__(self):
        threading.Thread(target=self.http.serve_forever, daemon=True).start()
        return self

    def __exit__(self, *_):
        self.links_open.set()
        self.http.shutdown()
        self.http.server_close()

    def record(self, name, host=None):
        with self.lock:
            self.calls.append((name, host))
            entry = {"time": round(time.time(), 3), "request": name, "environmentId": host}
            with open(self.log, "a") as stream:
                stream.write(json.dumps(entry) + "\n")

    def count(self, name, host=None):
        with self.lock:
            return sum(call == name and host in (None, on) for call, on in self.calls)

    def link(self, host, label, status="reachable", access="full-access"):
        self.links[host] = {
            "environmentId": host,
            "label": label,
            "status": status,
            "access": access,
        }

    def launched(self, host):
        return [each for each in list(self.threads.values()) if each["host"] == host]

    def call(self, name, arguments):
        host = arguments.get("environmentId", LOCAL)
        self.record(name, host)
        tool = getattr(self, name, None) if name in TOOLS else None
        if not tool:
            raise ValueError(f"unexpected tool {name}")
        return tool(host, arguments)

    def t3_environment_read(self, host, _):
        return {"environmentId": host, "platform": {"os": "darwin"}}

    def t3_environment_links(self, *_):
        self.links_open.wait()
        return {"links": list(self.links.values())}

    def orchestrator_capabilities(self, host, _):
        kind = "codex" if host == LOCAL else "pi"
        provider = {
            "driverKind": kind,
            "providerInstanceId": kind,
            "models": [{"id": "synthetic"}],
            "canRunChildTask": True,
            "constraints": [],
        }
        return {"runtimeMode": "full-access", "providers": [provider]}

    def t3_project_list(self, *_):
        return {"projects": [], "nextCursor": None}

    def t3_mcp_servers_read(self, host, _):
        entry = self.entries.get(host)
        return {"servers": {"meatbox": entry} if entry else {}}

    def t3_mcp_server_update(self, host, arguments):
        self.entries[host] = arguments["server"]
        return {}

    def t3_thread_launch(self, host, arguments):
        thread = {
            "host": host,
            "title": arguments["title"],
            "message": arguments["message"],
            "threadId": f"thread-{secrets.token_hex(4)}",
            "latestRunId": arguments["clientRequestId"],
            "finished": threading.Event(),
        }
        self.threads[thread["threadId"]] = thread
        return {"threadId": thread["threadId"], "runId": thread["latestRunId"]}

    def t3_thread_list(self, host, arguments):
        fields = ("title", "threadId", "latestRunId")
        wanted = arguments["titleContains"]
        found = [each for each in self.launched(host) if wanted in each["title"]]
        return {"threads": [{field: each[field] for field in fields} for each in found]}

    def t3_thread_wait(self, _, arguments):
        thread = self.threads[arguments["threadId"]]
        finished = thread["finished"].wait(arguments["timeoutMs"] / 1000)
        return {
            "threadId": thread["threadId"],
            "runId": thread["latestRunId"],
            "timedOut": not finished,
            "status": "completed" if finished else "running",
        }

    def t3_thread_organize(self, *_):
        return {}


TOOLS = {name for name in vars(FakeT3) if name.startswith(("t3_", "orchestrator_"))}


def handler(t3):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def reply(self, status, body=b"", kind="application/json", **headers):
            data = body if isinstance(body, bytes) else json.dumps(body).encode()
            self.send_response(status)
            for name, value in headers.items():
                self.send_header(name.replace("_", "-"), value)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def body(self):
            return self.rfile.read(int(self.headers.get("Content-Length") or 0))

        def do_GET(self):
            url = urlsplit(self.path)
            t3.record(f"GET {url.path}")
            if url.path == "/oauth/authorize":
                query = {name: values[0] for name, values in parse_qs(url.query).items()}
                answer = {"code": "synthetic", "state": query["state"], "iss": t3.origin}
                location = f"{query['redirect_uri']}?{urlencode(answer)}"
                return self.reply(302, Location=location)
            if url.path == "/settings/connections":
                return self.reply(200, PAGE, "text/html")
            documents = {
                "/.well-known/t3/environment": {"environmentId": LOCAL},
                "/.well-known/oauth-protected-resource/mcp": {
                    "resource": f"{t3.origin}/mcp",
                    "authorization_servers": [t3.origin],
                },
                "/.well-known/oauth-authorization-server": {
                    "issuer": t3.origin,
                    "code_challenge_methods_supported": ["S256"],
                    "authorization_endpoint": f"{t3.origin}/oauth/authorize",
                    "token_endpoint": f"{t3.origin}/oauth/token",
                    "revocation_endpoint": f"{t3.origin}/oauth/revoke",
                    "registration_endpoint": f"{t3.origin}/oauth/register",
                },
            }
            if url.path in documents:
                return self.reply(200, documents[url.path])
            return self.reply(404)

        def do_POST(self):
            body = self.body()
            if self.path == "/mcp":
                return self.mcp(json.loads(body))
            t3.record(f"POST {self.path}")
            if self.path == "/landed":
                t3.landed.append(body.decode())
                return self.reply(204)
            token = {"access_token": "synthetic", "token_type": "Bearer", "expires_in": 86400}
            replies = {
                "/oauth/register": {"client_id": "synthetic"},
                "/oauth/token": token,
                "/oauth/revoke": {},
            }
            if self.path in replies:
                return self.reply(200, replies[self.path])
            return self.reply(404)

        def do_DELETE(self):
            self.reply(204)

        def mcp(self, request):
            if "id" not in request:
                return self.reply(202)
            if request["method"] == "initialize":
                result = {"protocolVersion": "2025-06-18", "capabilities": {}}
            else:
                params = request["params"]
                try:
                    content = t3.call(params["name"], params["arguments"])
                    result = {"structuredContent": content}
                except (KeyError, ValueError) as problem:
                    result = {"isError": True, "structuredContent": {"message": str(problem)}}
            answer = {"jsonrpc": "2.0", "id": request["id"], "result": result}
            try:
                self.reply(200, answer, Mcp_Session_Id="synthetic")
            except ConnectionError:
                t3.record("client disconnected")

    return Handler
