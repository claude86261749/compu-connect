#!/usr/bin/env python3
"""Talk to the Remote Compute MCP server (server.py) from the command line. Needs the cryptography package.

The URL and token come from REMOTE_COMPUTE_URL and REMOTE_COMPUTE_TOKEN, or from a file of those two lines at
~/.remote-compute.env. Every request and reply is sealed end to end with keys derived from the token (see seal() in
server.py), and the token itself is never sent, so neither the tunnel nor a proxy that ends TLS can read them.

    client.py info
    client.py run 'nvidia-smi' [--cwd DIR] [--timeout S]
    client.py spawn 'python3 train.py' [--cwd DIR] [--name NAME]
    client.py job ID [--tail BYTES]      client.py jobs      client.py kill ID [--signal INT]
    client.py ls [PATH]
    client.py push LOCAL REMOTE          a file, or a directory (sent as a tarball, unpacked into REMOTE)
    client.py pull REMOTE LOCAL          a file
    client.py tools                      what the server offers
    client.py mcp                        be a local stdio MCP server that forwards, sealed, to the remote one:
                                         claude mcp add remote-compute -- python3 /path/to/client.py mcp
"""

import argparse
import base64
import io
import json
import os
import stat
import sys
import tarfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

try:
    from cryptography.exceptions import InvalidTag
    from cryptography.hazmat.backends import default_backend
    from cryptography.hazmat.primitives import hashes
    from cryptography.hazmat.primitives.ciphers.aead import AESGCM
    from cryptography.hazmat.primitives.kdf.hkdf import HKDF
except ImportError:
    sys.exit("client.py needs the cryptography package: pip install cryptography")

CHUNK = 4 * 1024 * 1024


def config():
    env = {}
    f = Path.home() / ".remote-compute.env"
    if f.exists():
        if f.stat().st_mode & (stat.S_IRWXG | stat.S_IRWXO):
            print("warning: %s holds the token and others can read it; chmod 600 it" % f, file=sys.stderr)
        for line in f.read_text().splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                env[k.strip()] = v.strip()
    url = os.environ.get("REMOTE_COMPUTE_URL") or env.get("REMOTE_COMPUTE_URL")
    token = os.environ.get("REMOTE_COMPUTE_TOKEN") or env.get("REMOTE_COMPUTE_TOKEN")
    if not url or not token:
        sys.exit("set REMOTE_COMPUTE_URL and REMOTE_COMPUTE_TOKEN, or write them to ~/.remote-compute.env")
    u = urllib.parse.urlsplit(url)
    if u.scheme != "https" and not (u.scheme == "http" and u.hostname in ("127.0.0.1", "localhost", "::1")):
        sys.exit("REMOTE_COMPUTE_URL must be https:// (plain http only to this machine)")
    return url, token


# ---------- end-to-end sealing: must match server.py ----------

MAGIC = b"RC1"
_keys = None


def keys(token):
    global _keys
    if _keys is None:

        def key(info):
            return AESGCM(
                HKDF(algorithm=hashes.SHA256(), length=32, salt=b"compu-connect/e2e/v1", info=info, backend=default_backend()).derive(
                    token.encode()
                )
            )

        _keys = key(b"client to server"), key(b"server to client")
    return _keys


class RemoteError(Exception):
    pass


def post(msg, timeout=120):
    """Send one JSON-RPC message (or batch), sealed; return the server's reply, None for a notification."""
    url, token = config()
    c2s, s2c = keys(token)
    nonce = os.urandom(12)
    plain = json.dumps({"ts": time.time(), "msg": msg}).encode()
    req = urllib.request.Request(
        url,
        data=MAGIC + nonce + c2s.encrypt(nonce, plain, b"RC1 req"),
        headers={"Content-Type": "application/octet-stream"},
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            body = r.read()
    except urllib.error.HTTPError as e:
        raise RemoteError("HTTP %d: %s" % (e.code, e.read().decode(errors="replace")[:500]))
    except (urllib.error.URLError, OSError) as e:
        raise RemoteError("could not reach %s: %s" % (url, e))
    try:
        if not body.startswith(MAGIC) or len(body) < len(MAGIC) + 28:
            raise InvalidTag()
        rn = body[len(MAGIC) : len(MAGIC) + 12]
        reply = json.loads(s2c.decrypt(rn, body[len(MAGIC) + 12 :], b"RC1 rep" + nonce))
    except InvalidTag:
        raise RemoteError("the reply isn't sealed with this token for this request: wrong token, or tampered with on the way")
    if isinstance(reply, dict) and reply.get("id") is None and "error" in reply:
        raise RemoteError(reply["error"].get("message"))  # the server turned down the request as a whole
    return reply


_id = 0


def rpc(method, params=None, timeout=120):
    global _id
    _id += 1
    try:
        msg = post({"jsonrpc": "2.0", "id": _id, "method": method, "params": params or {}}, timeout)
    except RemoteError as e:
        sys.exit(str(e))
    if "error" in msg:
        sys.exit("error: %s" % msg["error"].get("message"))
    return msg["result"]


def bridge():
    """A stdio MCP server (one JSON-RPC message per line) that forwards each message, sealed, to the remote one."""
    lock = threading.Lock()

    def out(m):
        with lock:
            sys.stdout.write(json.dumps(m) + "\n")
            sys.stdout.flush()

    def one(msg):
        try:
            r = post(msg, 150)
        except RemoteError as e:
            ids = [m.get("id") for m in (msg if isinstance(msg, list) else [msg]) if isinstance(m, dict)]
            r = [{"jsonrpc": "2.0", "id": i, "error": {"code": -32000, "message": str(e)}} for i in ids if i is not None]
            r = r[0] if len(r) == 1 and not isinstance(msg, list) else (r or None)
        if r is not None:
            out(r)

    pending = []
    config()  # fail now, not on the first message, if the URL or token is missing
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except ValueError as e:
            out({"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": str(e)}})
            continue
        # Each in its own thread, so a ping or a second call isn't stuck behind a long run.
        t = threading.Thread(target=one, args=(msg,), daemon=True)
        t.start()
        pending.append(t)
        pending[:] = [t for t in pending if t.is_alive()]
    for t in pending:  # stdin closed: let the replies already on their way arrive
        t.join(160)
    return 0


def call(tool, args):
    # The HTTP wait outlasts the longest run the server allows.
    r = rpc("tools/call", {"name": tool, "arguments": {k: v for k, v in args.items() if v is not None}}, 150)
    text = "".join(c.get("text", "") for c in r.get("content", []))
    return text, r.get("isError", False)


def show(tool, **args):
    text, err = call(tool, args)
    print(text)
    return 1 if err else 0


def push(local, remote):
    p = Path(local)
    if p.is_dir():
        buf = io.BytesIO()
        skip = {"node_modules", "target", ".git", "dist", ".cache", "__pycache__"}
        with tarfile.open(fileobj=buf, mode="w:gz") as t:
            t.add(p, arcname=".", filter=lambda ti: None if Path(ti.name).name in skip else ti)
        data, staged = buf.getvalue(), remote.rstrip("/") + ".upload.tgz"
    else:
        data, staged = p.read_bytes(), remote
    for i in range(0, max(len(data), 1), CHUNK):
        text, err = call(
            "write_file",
            dict(path=staged, content=base64.b64encode(data[i : i + CHUNK]).decode(), encoding="base64", append=i > 0),
        )
        if err:
            sys.exit(text)
    if p.is_dir():
        q = json.dumps(remote)
        return show("run", command="mkdir -p %s && tar -xzf %s -C %s && rm %s" % (q, json.dumps(staged), q, json.dumps(staged)))
    print("sent %d bytes to %s" % (len(data), remote))
    return 0


def pull(remote, local):
    out, off = bytearray(), 0
    while True:
        text, err = call("read_file", dict(path=remote, offset=off, length=CHUNK, encoding="base64"))
        if err:
            sys.exit(text)
        r = json.loads(text)
        out += base64.b64decode(r["data"])
        off += r["length"]
        if r["length"] == 0 or off >= r["size"]:
            break
    Path(local).parent.mkdir(parents=True, exist_ok=True)
    Path(local).write_bytes(bytes(out))
    print("got %d bytes into %s" % (len(out), local))
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("tools")
    sub.add_parser("mcp")
    sub.add_parser("info")
    sub.add_parser("jobs")
    s = sub.add_parser("run")
    s.add_argument("command")
    s.add_argument("--cwd")
    s.add_argument("--timeout", type=float, default=85)
    s = sub.add_parser("spawn")
    s.add_argument("command")
    s.add_argument("--cwd")
    s.add_argument("--name")
    s = sub.add_parser("job")
    s.add_argument("id")
    s.add_argument("--tail", type=int)
    s = sub.add_parser("kill")
    s.add_argument("id")
    s.add_argument("--signal")
    s = sub.add_parser("ls")
    s.add_argument("path", nargs="?", default=".")
    s = sub.add_parser("push")
    s.add_argument("local")
    s.add_argument("remote")
    s = sub.add_parser("pull")
    s.add_argument("remote")
    s.add_argument("local")
    a = ap.parse_args()

    if a.cmd == "mcp":
        return bridge()
    if a.cmd == "tools":
        for t in rpc("tools/list")["tools"]:
            print("%-11s %s" % (t["name"], t["description"]))
        return 0
    if a.cmd == "info":
        return show("info")
    if a.cmd == "jobs":
        return show("jobs")
    if a.cmd == "run":
        return show("run", command=a.command, cwd=a.cwd, timeout=a.timeout)
    if a.cmd == "spawn":
        return show("spawn", command=a.command, cwd=a.cwd, name=a.name)
    if a.cmd == "job":
        return show("job", id=a.id, tail=a.tail)
    if a.cmd == "kill":
        return show("kill", id=a.id, signal=a.signal)
    if a.cmd == "ls":
        return show("list_dir", path=a.path)
    if a.cmd == "push":
        return push(a.local, a.remote)
    if a.cmd == "pull":
        return pull(a.remote, a.local)


if __name__ == "__main__":
    sys.exit(main())
