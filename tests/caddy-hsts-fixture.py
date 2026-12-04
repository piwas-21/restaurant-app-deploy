"""Exercise the RUMI and managed Caddy routes with loopback-only upstreams."""

from contextlib import ExitStack
from http.client import HTTPConnection
from pathlib import Path
import os
import socket
import subprocess
import sys
import time


POLICY = "max-age=63072000; includeSubDomains; preload"
UPSTREAM_POLICY = "max-age=3600"
RUMI = "www.rumirestaurant.ch"
APEX = "rumirestaurant.ch"
MANAGED = "managed.example.test"


def loopback_ports():
    with ExitStack() as stack:
        sockets = [stack.enter_context(socket.socket()) for _ in range(3)]
        for listener in sockets:
            listener.bind(("127.0.0.1", 0))
        return [listener.getsockname()[1] for listener in sockets]


def get(port, host, path):
    connection = HTTPConnection("127.0.0.1", port, timeout=2)
    try:
        connection.request("GET", path, headers={"Host": host})
        response = connection.getresponse()
        return response.status, response.headers, response.read()
    finally:
        connection.close()


def fixture_config(root, uploads, ports):
    edge, frontend, backend = ports
    rumi = (root / "Caddyfile").read_text(encoding="utf-8")
    managed = (root / "tenants/templates/site.caddy.tpl").read_text(encoding="utf-8")
    for host in (RUMI, APEX):
        rumi = rumi.replace(f"\n{host} {{", f"\nhttp://{host}:{edge} {{\n\tbind 127.0.0.1")
    rumi = rumi.replace("/srv/uploads", str(uploads)).replace("frontend:3000", f"127.0.0.1:{frontend}")
    rumi = rumi.replace("backend:8080", f"127.0.0.1:{backend}")
    managed = managed.replace("__DOMAIN__ {", f"http://{MANAGED}:{edge} {{\n\tbind 127.0.0.1")
    managed = managed.replace("/srv/tenants/__SLUG__/uploads", str(uploads))
    managed = managed.replace("frontend-__SLUG__:3000", f"127.0.0.1:{frontend}")
    managed = managed.replace("backend-__SLUG__:8080", f"127.0.0.1:{backend}")
    return f'''{{
    admin off
    auto_https off
}}
{rumi}
{managed}
http://:{frontend} {{
    bind 127.0.0.1
    @upstream_policy path /upstream-policy
    header @upstream_policy Strict-Transport-Security "{UPSTREAM_POLICY}"
    respond "frontend fixture"
}}
http://:{backend} {{
    bind 127.0.0.1
    redir /api/redirect /fr 307
    respond "backend fixture"
}}
'''


def wait_until_listening(server, port, log_path):
    for _ in range(50):
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.1):
                return
        except OSError:
            if server.poll() is not None:
                raise RuntimeError(log_path.read_text(encoding="utf-8")) from None
            time.sleep(0.1)
    raise RuntimeError("Caddy did not start the loopback fixture")


def serve_fixture(root, caddy, scratch):
    ports = loopback_ports()
    uploads = scratch / "uploads"
    uploads.mkdir()
    (uploads / "fixture.txt").write_text("uploaded fixture", encoding="utf-8")
    config = scratch / "HSTS.Caddyfile"
    config.write_text(fixture_config(root, uploads, ports), encoding="utf-8")
    log_path = scratch / "hsts-caddy.log"
    env = {"PATH": os.environ.get("PATH", os.defpath), "XDG_CONFIG_HOME": str(scratch), "XDG_DATA_HOME": str(scratch)}
    env["DEV_PORTAL_AUTH_HASH"] = subprocess.check_output(
        [caddy, "hash-password", "--plaintext", "local-fixture"], text=True, env=env,
    ).strip()
    with log_path.open("w", encoding="utf-8") as log:
        server = subprocess.Popen([caddy, "run", "--adapter", "caddyfile", "--config", config], stdout=log, stderr=log, env=env)
        try:
            wait_until_listening(server, ports[0], log_path)
            check_routes(ports[0])
        finally:
            server.terminate()
            server.wait(timeout=5)


def check_routes(port):
    cases = (
        ("/fr", b"frontend fixture", POLICY),
        ("/upstream-policy", b"frontend fixture", UPSTREAM_POLICY),
        ("/api/health", b"backend fixture", POLICY),
        ("/uploads/fixture.txt", b"uploaded fixture", POLICY),
    )
    for host in (RUMI, MANAGED):
        for path, body, policy in cases:
            status, headers, received = get(port, host, path)
            assert (status, received) == (200, body), (host, path, status, received)
            actual = headers.get_all("Strict-Transport-Security")
            assert actual == [policy], (host, path, actual)
        status, headers, _ = get(port, host, "/api/redirect")
        assert (status, headers["Location"], headers.get_all("Strict-Transport-Security")) == (307, "/fr", [POLICY])
        print(f"{host}: one HSTS header on frontend, API, upload and API redirect; upstream policy preserved")

    status, headers, _ = get(port, APEX, "/fr?fixture=1")
    assert (status, headers["Location"]) == (301, f"https://{RUMI}/fr?fixture=1")
    print("RUMI apex redirect preserves path and query")


if __name__ == "__main__":
    serve_fixture(Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]))
