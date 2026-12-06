"""Verify the Caddy handover transaction against an isolated loopback edge."""

from contextlib import ExitStack
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Thread
import os
import socket
import subprocess
import sys
import time


HOST = "handover.fixture.test"
FRONTEND = "/api/frontend/version"
BACKEND = "/api/backend/version"
ASSETS = {
    "previous": "/_next/static/chunks/previous-1234567890abcdef.js",
    "candidate": "/_next/static/chunks/candidate-0123456789abcdef.js",
}
BODY = {"previous": b"previous immutable bytes", "candidate": b"candidate immutable bytes"}
REVISION = {"previous": b"1" * 40, "candidate": b"2" * 40, "backend": b"3" * 40, "backend-peer": b"4" * 40}

TRANSACTION = r'''
set -euo pipefail
source "$FIXTURE_LIBRARY"
render_fixture() {
    local output=$1
    cp -- "$FIXTURE_CANDIDATE" "$output"
}
validate_tenant_caddy_candidate() {
    local route=$1 pending=$2
    mkdir -- "$pending/routes" &&
        cp -- caddy-tenants/*.caddy "$pending/routes/" &&
        cp -- "$pending/replacement" "$pending/routes/${route##*/}" || return 1
    awk -v shadow="$pending/routes/*.caddy" '
        /^import / {print "import " shadow; next}
        {print}
    ' Caddyfile | "$FIXTURE_CADDY" validate --config - --adapter caddyfile
}
reload_tenant_caddy_routes() {
    [[ -S "$FIXTURE_SOCKET" ]] || return 1
    "$FIXTURE_CADDY" reload --address "unix/$FIXTURE_SOCKET" --config Caddyfile --adapter caddyfile &&
        printf 'acknowledged\n' >> "$FIXTURE_RELOADS"
}
readback() {
    "$FIXTURE_PYTHON" -I -B "$FIXTURE_SCRIPT" readback "$@"
}
check_ready() {
    local pending=$1
    [[ -s "$pending/previous" && ! -e "$pending/activating" ]] &&
        readback "$FIXTURE_DIRECT" "$FIXTURE_NEXT" direct &&
        readback "$FIXTURE_EDGE" "$FIXTURE_PRIOR" edge
}
check_candidate() {
    local pending=$1
    [[ -f "$pending/activating" ]] && readback "$FIXTURE_EDGE" "$FIXTURE_NEXT" edge
}
check_prior() {
    local pending=$1
    [[ -f "$pending/activating" ]] && readback "$FIXTURE_EDGE" "$FIXTURE_PRIOR" edge
}
with_caddy_lifecycle_lock update_tenant_caddy_route fixture render_fixture check_ready check_candidate check_prior
'''


class FixtureUpstream(ThreadingHTTPServer):
    def __init__(self, stack, role):
        super().__init__(("127.0.0.1", 0), Handler)
        self.role = role
        self.ready = True
        self.edge_version_budget = None
        thread = Thread(target=self.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        thread.start()
        stack.callback(self.server_close)
        stack.callback(thread.join)
        stack.callback(self.shutdown)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        role = self.server.role
        responses = {BACKEND: REVISION[role]} if role in {"backend", "backend-peer"} else {
            "/health": b"ready",
            FRONTEND: REVISION[role],
            ASSETS[role]: BODY[role],
        }
        status, body = (200, responses[self.path]) if self.path in responses else (404, b"missing")
        if self.path == "/health" and not self.server.ready:
            status, body = 503, b"unready"
        if self.path == FRONTEND and self.headers.get("Host") == HOST:
            budget = self.server.edge_version_budget
            if budget is not None:
                if budget == 0:
                    status, body = 503, b"edge version unavailable"
                else:
                    self.server.edge_version_budget -= 1
        self.send_response(status)
        self.end_headers()
        self.wfile.write(body)


def get(port, path, host=HOST):
    connection = HTTPConnection("127.0.0.1", port, timeout=2)
    try:
        connection.request("GET", path, headers={"Host": host})
        response = connection.getresponse()
        return response.status, response.read(), response.getheader("Cache-Control", "")
    finally:
        connection.close()


def expect(port, path, status, body=None, host=HOST):
    actual_status, actual_body, cache_control = get(port, path, host)
    if actual_status != status or (body is not None and actual_body != body):
        raise RuntimeError(f"{path} expected HTTP {status} and exact fixture bytes, got HTTP {actual_status}")
    return cache_control


def readback(port, role, scope, backend_role="backend"):
    host = HOST if scope == "edge" else "direct.fixture.test"
    expect(port, "/health", 200, b"ready", host=host)
    expect(port, FRONTEND, 200, REVISION[role], host=host)
    expect(port, ASSETS[role], 200, BODY[role], host=host)
    expect(port, "/_next/static/chunks/missing-0000000000000000.js", 404, host=host)
    if scope == "edge":
        expect(port, BACKEND, 200, REVISION[backend_role])
        expect(port, "/api/backend/missing", 404)
        if role == "candidate":
            policy = expect(port, ASSETS["previous"], 200, BODY["previous"])
            if policy != "private, no-store":
                raise RuntimeError("retained asset cache policy changed")
    elif role == "candidate":
        expect(port, ASSETS["previous"], 404, host=host)


def fragment(edge, frontend, backend, retained=None):
    retention = "" if retained is None else f'''
    handle {ASSETS["previous"]} {{
        root * "{retained}"
        header Cache-Control "private, no-store"
        file_server
    }}'''
    return f'''http://{HOST}:{edge} {{
    bind 127.0.0.1
    handle /api/backend/* {{
        reverse_proxy 127.0.0.1:{backend}
    }}{retention}
    handle {{
        reverse_proxy 127.0.0.1:{frontend}
    }}
}}
'''


def wait_for_edge(process, endpoint, port, log):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline and process.poll() is None:
        if endpoint.is_socket():
            try:
                readback(port, "previous", "edge")
                return
            except OSError:
                pass
        time.sleep(0.05)
    raise RuntimeError("loopback Caddy failed to start\n" + log.read_text(encoding="utf-8"))


def stop_edge(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=5)


def run_case(scratch, env, candidate, direct, prior_role, next_role, expected_status, diagnostic=""):
    case_env = {
        **env, "FIXTURE_CANDIDATE": str(candidate), "FIXTURE_DIRECT": str(direct.server_port),
        "FIXTURE_PRIOR": prior_role, "FIXTURE_NEXT": next_role,
    }
    result = subprocess.run(
        ["bash", "-c", TRANSACTION], cwd=scratch, env=case_env, capture_output=True,
        text=True, timeout=45,
    )
    if result.returncode != expected_status or diagnostic not in result.stderr:
        raise RuntimeError(f"unexpected transaction result {result.returncode}\n{result.stdout}{result.stderr}")


def run_fixture(root, caddy):
    with ExitStack() as stack:
        scratch = Path(stack.enter_context(TemporaryDirectory(prefix="caddy-handover-", dir="/tmp"))).resolve()
        routes = scratch / "caddy-tenants"
        routes.mkdir()
        route = routes / "fixture.caddy"
        previous, candidate, backend = [
            FixtureUpstream(stack, role) for role in ("previous", "candidate", "backend")
        ]
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            edge = listener.getsockname()[1]
        endpoint = scratch / "admin.sock"
        (scratch / "Caddyfile").write_text(f'''{{
    admin unix/{endpoint}
    auto_https off
    persist_config off
}}
import caddy-tenants/*.caddy
''', encoding="utf-8")
        retained = scratch / "retained"
        archived = retained / ASSETS["previous"].lstrip("/")
        archived.parent.mkdir(parents=True)
        archived.write_bytes(BODY["previous"])
        old, new = scratch / "previous.caddy", scratch / "candidate.caddy"
        old.write_text(fragment(edge, previous.server_port, backend.server_port), encoding="utf-8")
        new.write_text(fragment(edge, candidate.server_port, backend.server_port, retained), encoding="utf-8")
        route.write_bytes(old.read_bytes())
        reloads = scratch / "reloads"
        reloads.touch()
        env = {
            "PATH": os.environ.get("PATH", os.defpath),
            "XDG_DATA_HOME": str(scratch), "XDG_CONFIG_HOME": str(scratch),
            "FIXTURE_CADDY": str(caddy), "FIXTURE_LIBRARY": str(root / "caddy-lifecycle.sh"),
            "FIXTURE_PYTHON": sys.executable, "FIXTURE_SCRIPT": str(Path(__file__).resolve()),
            "FIXTURE_SOCKET": str(endpoint), "FIXTURE_EDGE": str(edge), "FIXTURE_RELOADS": str(reloads),
        }
        log = scratch / "caddy.log"
        with log.open("w", encoding="utf-8") as output:
            process = subprocess.Popen(
                [caddy, "run", "--config", "Caddyfile", "--adapter", "caddyfile"],
                cwd=scratch, env=env, stdout=output, stderr=output,
            )
        stack.callback(stop_edge, process)
        wait_for_edge(process, endpoint, edge, log)

        candidate.ready = False
        run_case(scratch, env, new, candidate, "previous", "candidate", 1, "/health expected HTTP 200")
        readback(edge, "previous", "edge")
        assert route.read_bytes() == old.read_bytes() and list(routes.iterdir()) == [route]
        assert not reloads.read_bytes()

        candidate.ready = True
        candidate.edge_version_budget = 0
        run_case(scratch, env, new, candidate, "previous", "candidate", 1, "serving readback did not confirm the updated route")
        readback(edge, "previous", "edge")
        assert route.read_bytes() == old.read_bytes() and list(routes.iterdir()) == [route]
        assert reloads.read_bytes() == b"acknowledged\n" * 2

        candidate.edge_version_budget = None
        run_case(scratch, env, new, candidate, "previous", "candidate", 0)
        readback(edge, "candidate", "edge")
        assert route.read_bytes() == new.read_bytes() and list(routes.iterdir()) == [route]
        assert reloads.read_bytes() == b"acknowledged\n" * 3

        previous.edge_version_budget = 0
        candidate.edge_version_budget = 1  # Preflight passes, rollback readback fails.
        run_case(scratch, env, old, previous, "candidate", "previous", 1, "serving readback did not confirm the rollback")
        pending, = routes.glob(".fixture.*")
        assert (pending / "activating").is_file()
        assert (pending / "previous").read_bytes() == route.read_bytes() == new.read_bytes()
        run_case(scratch, env, old, previous, "candidate", "previous", 1, "an interrupted Caddy activation needs review")
        assert (pending / "activating").is_file()
        assert reloads.read_bytes() == b"acknowledged\n" * 5
        expect(edge, BACKEND, 200, REVISION["backend"])


def run_selector_fixture(root, caddy):
    with ExitStack() as stack:
        scratch = Path(stack.enter_context(TemporaryDirectory(prefix="caddy-selector-", dir="/tmp"))).resolve()
        prior, candidate, backend, peer = [
            FixtureUpstream(stack, role) for role in ("previous", "candidate", "backend", "backend-peer")
        ]
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            edge = listener.getsockname()[1]
        endpoint = scratch / "admin.sock"
        state = scratch / "state"
        state.mkdir()
        selector = scratch / "archive" / "selector"
        selector.mkdir(parents=True)
        retained = selector.parent / "prior-image"
        archived = retained / ASSETS["previous"].lstrip("/")
        archived.parent.mkdir(parents=True)
        archived.write_bytes(BODY["previous"])
        now = int(time.time()) // 100
        for bucket in (now - 1, now, now + 1):
            (selector / f"b-{bucket}").symlink_to("../prior-image")

        render = """
source ./tenant-caddy-route.sh
source ./demo-frontend-selector-route.sh
canonical_demo_route() { render_tenant_caddy_route "$1" demo "$TEST_ADDRESS" active "$2"; }
render_demo_selector_route /dev/stdout "$TEST_UPSTREAM"
"""
        host = f"http://{HOST}:{edge}"
        upstreams = {"backend-demo": backend, "sofra-ingress-demo-backend": peer}
        routes = {}
        for upstream, server in upstreams.items():
            result = subprocess.run(["bash", "-euo", "pipefail", "-c", render], cwd=root,
                                    env=dict(os.environ, TEST_ADDRESS=host, TEST_UPSTREAM=upstream),
                                    capture_output=True, text=True, timeout=5, check=True)
            route = result.stdout.replace(f"{host} {{", f"{host} {{\n    bind 127.0.0.1", 1)
            bindings = {"frontend-demo:3000": f"127.0.0.1:{prior.server_port}",
                        "frontend-demo-b:3000": f"127.0.0.1:{candidate.server_port}",
                        f"{upstream}:8080": f"127.0.0.1:{server.server_port}",
                        "/srv/tenants/demo/frontend-assets/selector": str(selector),
                        "/etc/caddy/tenants/.demo-frontend-handover": str(state)}
            for placeholder, value in bindings.items():
                assert placeholder in route, placeholder
                route = route.replace(placeholder, value)
            routes[upstream] = route
        assert routes["backend-demo"].replace(f"127.0.0.1:{backend.server_port}",
                                              f"127.0.0.1:{peer.server_port}", 1) == routes["sofra-ingress-demo-backend"]
        sibling = "sibling.fixture.test"
        base = (f"{{\n admin unix/{endpoint}\n auto_https off\n persist_config off\n}}\n"
                f"http://{sibling}:{edge} {{\n bind 127.0.0.1\n respond sibling\n}}\n")
        config = scratch / "Caddyfile"
        config.write_text(base + routes["backend-demo"])
        log = scratch / "caddy.log"
        with log.open("w", encoding="utf-8") as output:
            process = subprocess.Popen([caddy, "run", "--config", "Caddyfile", "--adapter", "caddyfile"], cwd=scratch,
                                       env=dict(os.environ, XDG_DATA_HOME=str(scratch), XDG_CONFIG_HOME=str(scratch)),
                                       stdout=output, stderr=output)
        stack.callback(stop_edge, process)
        wait_for_edge(process, endpoint, edge, log)
        for _ in range(3):
            (state / "pending").write_text("candidate\n")
            (state / "pending").replace(state / "selected")
            readback(edge, "candidate", "edge")
            name = ASSETS["previous"].rsplit("/", 1)[-1]
            for bad in (f"chunks/./{name}", f"chunks/fake/../{name}", f"chunks//{name}"):
                expect(edge, "/_next/static/" + bad, 404)
            (state / "selected").unlink()
            readback(edge, "previous", "edge")
        (state / "selected").write_text("candidate\n")
        for upstream, role in (("sofra-ingress-demo-backend", "backend-peer"), ("backend-demo", "backend")):
            config.write_text(base + routes[upstream])
            subprocess.run([caddy, "reload", "--address", f"unix/{endpoint}", "--config", config,
                            "--adapter", "caddyfile"], check=True, capture_output=True, timeout=8)
            readback(edge, "candidate", "edge", backend_role=role)
            expect(edge, "/", 200, b"sibling", host=sibling)
            assert (state / "selected").read_text() == "candidate\n"
        for bucket in (now, now + 1):
            (selector / f"b-{bucket}").unlink()
        expect(edge, FRONTEND, 200, REVISION["candidate"])
        expect(edge, ASSETS["previous"], 404)
        assert archived.read_bytes() == BODY["previous"] and process.poll() is None


if __name__ == "__main__":
    if sys.argv[1] == "readback":
        readback(int(sys.argv[2]), sys.argv[3], sys.argv[4])
    else:
        source, binary = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
        run_fixture(source, binary)
        run_selector_fixture(source, binary)
        print("PASS: real Caddy switches and rolls back Demo using the rendered selector and expiring asset buckets")
        print("PASS: real Caddy handover readiness, retained asset, verified rollback and pending guard")
