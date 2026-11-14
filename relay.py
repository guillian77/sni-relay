#!/usr/bin/env python3
"""SNI split relay — route HTTPS by domain name through a WireGuard interface.

pfSense DNATs TCP/443 of a source (VLAN or host) to this listener. We read the
TLS ClientHello (no decryption, no certificate), extract the SNI, and then:

  * domain in domains.txt  -> connect bound to WG_IFACE (foreign exit IP)
  * anything else          -> connect normally (home WAN IP)

Everything after the handshake is a plain byte pump.
"""
import argparse
import asyncio
import logging
import os
import socket
import ssl
import sys

LOG = logging.getLogger("sni-relay")
MAX_HELLO = 16384


_CACHE = {"path": None, "mtime": None, "pats": []}


def get_domains(path):
    """Read the list, re-reading only when the file changed (edit = live)."""
    try:
        mtime = os.stat(path).st_mtime
    except FileNotFoundError:
        return []
    if _CACHE["path"] != path or _CACHE["mtime"] != mtime:
        _CACHE.update(path=path, mtime=mtime, pats=load_domains(path))
        LOG.info("domain list reloaded: %d entries", len(_CACHE["pats"]))
    return _CACHE["pats"]


def load_domains(path):
    out = []
    try:
        with open(path, "r", encoding="utf-8") as fh:
            for line in fh:
                line = line.split("#", 1)[0].strip().lower().rstrip(".")
                if line:
                    out.append(line)
    except FileNotFoundError:
        LOG.warning("domain list %s missing, everything goes direct", path)
    return out


def dom_match(host, patterns):
    """True if host equals a pattern or is a subdomain of it."""
    host = host.lower().rstrip(".")
    for p in patterns:
        if host == p or host.endswith("." + p):
            return True
    return False


def parse_sni(data):
    """Extract SNI from a TLS record. Returns None if absent/unparseable."""
    try:
        if len(data) < 6 or data[0] != 0x16:
            return None
        p = 5  # skip record header
        if data[p] != 0x01:
            return None
        p += 4                      # handshake type + length
        p += 2 + 32                 # version + random
        p += 1 + data[p]            # session id
        p += 2 + int.from_bytes(data[p:p + 2], "big")   # cipher suites
        p += 1 + data[p]            # compression methods
        p += 2                      # extensions length
        end = len(data)
        while p + 4 <= end:
            etype = int.from_bytes(data[p:p + 2], "big")
            elen = int.from_bytes(data[p + 2:p + 4], "big")
            p += 4
            if etype == 0x0000:     # server_name
                p += 2              # server name list length
                ntype = data[p]
                nlen = int.from_bytes(data[p + 1:p + 3], "big")
                if ntype != 0:
                    return None
                return data[p + 3:p + 3 + nlen].decode("idna").lower().rstrip(".")
            p += elen
        return None
    except (IndexError, UnicodeError):
        return None


async def read_hello(reader):
    """Read at least one full TLS record; return the bytes read."""
    head = await asyncio.wait_for(reader.read(5), timeout=10)
    if len(head) < 5:
        return head
    want = 5 + int.from_bytes(head[3:5], "big")
    buf = head
    while len(buf) < want and len(buf) < MAX_HELLO:
        chunk = await asyncio.wait_for(reader.read(want - len(buf)), timeout=10)
        if not chunk:
            break
        buf += chunk
    return buf


async def resolve(host, port):
    loop = asyncio.get_running_loop()
    infos = await loop.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    if not infos:
        raise OSError("no address for %s" % host)
    fam, _, _, _, addr = infos[0]
    return fam, addr


async def dial(host, port, wg_iface, devel_ip=None):
    """Open a TCP connection, optionally pinned to a network interface."""
    loop = asyncio.get_running_loop()
    if devel_ip:                       # test mode: no DNS for fake names
        fam, addr = socket.AF_INET, (devel_ip, port)
    else:
        fam, addr = await resolve(host, port)
    sock = socket.socket(fam, socket.SOCK_STREAM)
    sock.setblocking(False)
    if wg_iface:
        # CAP_NET_ADMIN required; without it the call fails loudly.
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE,
                        (wg_iface + "\0").encode())
    try:
        await asyncio.wait_for(loop.sock_connect(sock, addr), timeout=10)
    except BaseException:
        sock.close()
        raise
    return sock, addr


async def pump(reader, writer):
    try:
        while True:
            data = await reader.read(65536)
            if not data:
                break
            writer.write(data)
            await writer.drain()
    except (ConnectionResetError, BrokenPipeError, asyncio.IncompleteReadError):
        pass
    finally:
        try:
            writer.close()
        except Exception:
            pass


async def handle(c_reader, c_writer, cfg):
    peer = c_writer.get_extra_info("peername")
    try:
        hello = await read_hello(c_reader)
        host = parse_sni(hello) if hello else None
        if not host:
            LOG.info("%s: no SNI -> dropping", peer[0])
            return
        use_wg = dom_match(host, get_domains(cfg["domains_path"]))
        iface = cfg["wg_iface"] if use_wg else None
        try:
            sock, addr = await dial(host, cfg["connect_port"], iface,
                                    cfg.get("devel_ip"))
        except OSError as exc:
            LOG.warning("%s -> %s (%s) FAILED: %s", peer[0], host,
                        "wg" if use_wg else "direct", exc)
            return
        LOG.info("%s -> %s %s via %s", peer[0], host, addr[0],
                 cfg["wg_iface"] if use_wg else "direct")
        r, w = await asyncio.open_connection(sock=sock)
        w.write(hello)
        await w.drain()
        await asyncio.gather(pump(c_reader, w), pump(r, c_writer))
    except (asyncio.TimeoutError, ssl.SSLError, ConnectionResetError):
        pass
    except Exception as exc:                      # never kill the listener
        LOG.error("handler error: %r", exc)
    finally:
        try:
            c_writer.close()
        except Exception:
            pass


async def main(cfg):
    server = await asyncio.start_server(
        lambda r, w: handle(r, w, cfg), cfg["listen_host"], cfg["listen_port"])
    LOG.info("listening on %s:%s | wg=%s | %d domains",
             cfg["listen_host"], cfg["listen_port"], cfg["wg_iface"],
             len(cfg["domains"]))
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--listen", default="0.0.0.0:443",
                    help="host:port to listen on")
    ap.add_argument("--domains", default="/etc/sni-relay/domains.txt")
    ap.add_argument("--wg-iface", default="wg0")
    ap.add_argument("--connect-port", type=int, default=443)
    ap.add_argument("--devel-connect-port", type=int, default=None,
                    help=argparse.SUPPRESS)
    ap.add_argument("--devel-resolve-ip", default=None,
                    help=argparse.SUPPRESS)
    a = ap.parse_args()
    logging.basicConfig(level=logging.INFO,
                        format="%(asctime)s %(levelname)s %(message)s")
    lh, lp = a.listen.rsplit(":", 1)
    port = a.devel_connect_port or a.connect_port
    asyncio.run(main({"listen_host": lh, "listen_port": int(lp),
                      "domains_path": a.domains,
                      "domains": load_domains(a.domains),
                      "wg_iface": a.wg_iface, "connect_port": port,
                      "devel_ip": a.devel_resolve_ip}))
    sys.exit(0)
