#!/usr/bin/env python3
"""End-to-end test of relay.py: real TLS handshakes through the relay."""
import os
import socket
import ssl
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
CERT = os.path.join(HERE, "test-cert.pem")
KEY = os.path.join(HERE, "test-key.pem")
BACKEND_PORT = 9443
RELAY_PORT = 8443
FAIL = []


def check(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + (" — " + detail if detail else ""))
    if not ok:
        FAIL.append(name)


def make_cert():
    if os.path.exists(CERT):
        return
    subprocess.run([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
        "-keyout", KEY, "-out", CERT, "-days", "2",
        "-subj", "/CN=example.test",
        "-addext", "subjectAltName=DNS:example.test,DNS:sub.geo.test,DNS:geo.test,DNS:notgeo.test",
    ], check=True, capture_output=True)


def backend():
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(CERT, KEY)
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", BACKEND_PORT))
    srv.listen(8)

    def loop():
        while True:
            try:
                c, _ = srv.accept()
            except OSError:
                return
            try:
                with ctx.wrap_socket(c, server_side=True) as tls:
                    tls.recv(65536)
                    tls.sendall(b"HELLO-FROM-BACKEND")
            except Exception:
                pass
    threading.Thread(target=loop, daemon=True).start()
    return srv


def client(sni):
    ctx = ssl.create_default_context(cafile=CERT)
    with socket.create_connection(("127.0.0.1", RELAY_PORT), timeout=8) as raw:
        with ctx.wrap_socket(raw, server_hostname=sni) as tls:
            tls.sendall(b"ping")
            return tls.recv(4096)


def start_relay(domains, iface):
    path = os.path.join(HERE, "test-domains.txt")
    with open(path, "w") as fh:
        fh.write("\n".join(domains) + "\n")
    log = open(os.path.join(HERE, "relay.log"), "w")
    proc = subprocess.Popen(
        [sys.executable, os.path.join(HERE, "relay.py"),
         "--listen", "127.0.0.1:%d" % RELAY_PORT,
         "--domains", path, "--wg-iface", iface,
         "--devel-connect-port", str(BACKEND_PORT),
         "--devel-resolve-ip", "127.0.0.1"],
        stdout=log, stderr=subprocess.STDOUT)
    time.sleep(1.2)
    return proc


def main():
    make_cert()
    srv = backend()
    # wg-not-there: bind to a non-existent interface must fail
    proc = start_relay(["geo.test"], "wglab0")
    try:
        # 1. domain not listed -> direct route -> TLS works end to end
        try:
            out = client("example.test")
            check("non-listed domain relayed over direct route", out == b"HELLO-FROM-BACKEND", repr(out))
        except Exception as exc:
            check("non-listed domain relayed over direct route", False, repr(exc))
        # 2. listed domain -> pinned to wg iface -> bind fails -> dropped
        try:
            client("geo.test")
            check("listed domain pinned to wg iface", False, "connected, should have been pinned")
        except (ConnectionError, OSError, ssl.SSLError) as exc:
            check("listed domain pinned to wg iface", True, type(exc).__name__)
        # 3. subdomain of listed domain also routed
        try:
            client("sub.geo.test")
            check("subdomain inherits routing", False, "connected, should have been pinned")
        except (ConnectionError, OSError, ssl.SSLError) as exc:
            check("subdomain inherits routing", True, type(exc).__name__)
        # 4. live reload: add example.test to the list while running
        import time as _t
        _t.sleep(0.05)
        with open(os.path.join(HERE, "test-domains.txt"), "w") as fh:
            fh.write("geo.test\nexample.test\n")
        try:
            client("example.test")
            check("live reload of domain list", False, "still direct, list not reloaded")
        except (ConnectionError, OSError, ssl.SSLError) as exc:
            check("live reload of domain list", True, type(exc).__name__)
        # 5. look-alike domain not matched
        try:
            out = client("notgeo.test")
            check("look-alike not matched", out == b"HELLO-FROM-BACKEND", repr(out))
        except Exception as exc:
            check("look-alike not matched", False, repr(exc))
    finally:
        proc.terminate()
        srv.close()
    log = open(os.path.join(HERE, "relay.log")).read()
    print("\n--- relay log ---")
    print(log.strip())
    print("\n%d failure(s)" % len(FAIL))
    return 1 if FAIL else 0


if __name__ == "__main__":
    sys.exit(main())
