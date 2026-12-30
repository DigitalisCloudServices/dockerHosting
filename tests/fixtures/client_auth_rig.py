"""Real listeners for tests/test_gateway_client_auth.bats: a stand-in Traefik and two gateways.

Usage: client_auth_rig.py <dir> <site file>

<dir> holds the certificates (ca.pem, cert.pem, key.pem and, signed by nobody Traefik trusts,
other-cert.pem, other-key.pem). The port of each listener is written to <dir>/port-<name>:

  live, twin  gateways. TLS; like APISIX they refuse a handshake that names a server they have no
              certificate for, so they answer only a client that connects by IP.
  demand      Traefik with clientAuth RequireAndVerifyClientCert: TLS 1.3, alert 116 without one.
  open        the same Traefik without clientAuth. It forwards to the port in <site file>.
  api         Traefik's API behind BasicAuth admin:pa55. /api/rawdata has the shape of Traefik v3.6
              (integration/testdata/rawdata-consul.json): keys end in @provider, a router names its
              service without it.
  dead        nothing listens on it.

Files in <dir> steer it: "status-<gateway>-<path>" (slashes as "_") is the status to answer there,
"badcert-<gateway>" makes it present other-cert.pem, "api-port" is the port the API reports instead
of the one in <site file>. Every request is appended to <dir>/requests as "<listener> <path>".
"""

import base64
import http.client
import json
import os
import re
import socket
import ssl
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DIR, SITE_FILE = sys.argv[1], sys.argv[2]
HOST = "uat.example.com"


def path(name):
    return os.path.join(DIR, name)


def read(name, default=None):
    try:
        with open(path(name), encoding="utf-8") as f:
            return f.read().strip()
    except FileNotFoundError:
        return default


def site_port():
    with open(SITE_FILE, encoding="utf-8") as f:
        return re.search(r"127\.0\.0\.1:(\d+)", f.read()).group(1)


def gateway(name, url, host):
    if host != HOST:
        return 404, b""
    return int(read(f"status-{name}-{url.replace('/', '_')}", "200")), b""


def traefik(_name, url, host):
    trust = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    trust.load_verify_locations(path("ca.pem"))
    try:
        backend = http.client.HTTPSConnection("127.0.0.1", int(site_port()), context=trust, timeout=2)
        backend.request("GET", url, headers={"Host": host})
        return backend.getresponse().status, b""
    except OSError as e:
        print(e, file=sys.stderr)
        return 502, b""


def rawdata():
    def route(host, service, **more):
        return {"entryPoints": ["websecure"], "service": service, "rule": f"Host(`{host}`)", "tls": {}, "status": "enabled", **more}

    def service(port):
        url = f"https://127.0.0.1:{port}"
        return {"loadBalancer": {"servers": [{"url": url}], "passHostHeader": True}, "status": "enabled", "serverStatus": {url: "UP"}}

    return {
        "routers": {
            "api@internal": {"entryPoints": ["traefik"], "service": "api@internal", "rule": "PathPrefix(`/api`)", "status": "enabled"},
            "velaair@file": route(HOST, "velaair", status=read("router-status", "enabled")),
            "other@file": route("other.example.com", "other@file"),
        },
        "services": {
            "api@internal": {"status": "enabled"},
            "velaair@file": service(read("api-port") or site_port()),
            "other@file": service(1),
        },
    }


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):  # noqa: N802 - the name http.server calls
        name, reply = self.server.name, self.server.reply
        with open(path("requests"), "a", encoding="utf-8") as f:
            f.write(f"{name} {self.path}\n")
        if name == "api":
            login = "Basic " + base64.b64encode(b"admin:pa55").decode()
            allowed = self.headers.get("Authorization") == login and self.path == "/api/rawdata"
            status, body = (200, json.dumps(rawdata()).encode()) if allowed else (401, b"")
        else:
            status, body = reply(name, self.path, self.headers.get("Host", "").split(":")[0])
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


class Server(ThreadingHTTPServer):
    daemon_threads = True
    context = None

    def handle_error(self, request, client_address):
        pass  # refused handshakes are the point of the rig

    def finish_request(self, request, client_address):
        # The handshake runs in the connection's own thread, not in the accept loop.
        if self.context:
            request = self.context().wrap_socket(request, server_side=True)
        super().finish_request(request, client_address)
        request.close()


def tls(cert="cert.pem", key="key.pem"):
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_3
    context.load_cert_chain(path(cert), path(key))
    return context


def gateway_tls(name):
    prefix = "other-" if read(f"badcert-{name}") is not None else ""
    context = tls(prefix + "cert.pem", prefix + "key.pem")
    context.sni_callback = lambda _sock, server, _ctx: ssl.ALERT_DESCRIPTION_UNRECOGNIZED_NAME if server else None
    return context


def demanding_tls():
    context = tls()
    context.load_verify_locations(path("ca.pem"))
    context.verify_mode = ssl.CERT_REQUIRED
    return context


def serve(name, reply, context):
    server = Server(("127.0.0.1", 0), Handler)
    server.name, server.reply, server.context = name, reply, context
    threading.Thread(target=server.serve_forever, daemon=True).start()
    announce(name, server.server_address[1])


def announce(name, port):
    with open(path(f"port-{name}"), "w", encoding="utf-8") as f:
        f.write(str(port))


serve("live", gateway, lambda: gateway_tls("live"))
serve("twin", gateway, lambda: gateway_tls("twin"))
serve("demand", traefik, demanding_tls)
serve("open", traefik, tls)
serve("api", None, None)
closed = socket.socket()  # bound and never listening: a connection to it is refused
closed.bind(("127.0.0.1", 0))
announce("dead", closed.getsockname()[1])
announce("ready", 0)
threading.Event().wait()
