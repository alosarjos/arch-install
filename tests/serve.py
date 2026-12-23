"""HTTP server for the guest (http://10.0.2.2:PORT): install.sh, test files, pacman package cache."""
import os
import re
import shutil
import tempfile
import threading
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, quote, unquote, urlsplit

REPO = Path(__file__).resolve().parent.parent
MIRROR = "https://geo.mirror.pkgbuild.com"
REPOS = ("core", "extra", "multilib")
# What check-settings.sh needs inside the installed system
TEST_FILES = {"/tests/check-settings.sh": "tests/check-settings.sh",
              "/tests/expected.tsv": "tests/expected.tsv",
              "/tests/inventory.sh": "tests/scripts/inventory.sh",
              "/tests/host-explicit.txt": "data/host-explicit.txt"}


def fetch(url, dest):
    """Download url to dest atomically; several containers may share the directory."""
    dest.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=dest.parent, prefix=".part-")
    try:
        with urllib.request.urlopen(url, timeout=60) as resp, os.fdopen(fd, "wb") as out:
            shutil.copyfileobj(resp, out, 1 << 20)
            length = resp.headers.get("Content-Length")
            # A dropped connection looks like a normal end of stream to copyfileobj.
            if length and out.tell() != int(length):
                raise OSError(f"short download: {url}")
        os.chmod(tmp, 0o644)
        os.replace(tmp, dest)
    finally:
        Path(tmp).unlink(missing_ok=True)


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        url = urlsplit(self.path)
        path = unquote(url.path)
        if path == "/install.sh" and self.server.script.is_file():
            data = self.server.script.read_bytes()
            cut = parse_qs(url.query).get("cut")
            if cut:
                if not cut[0].isdigit():
                    return self.send_error(400)
                data = data[:int(cut[0])]  # Content-Length matches: a clean, truncated reply
            self.reply(len(data))
            self.wfile.write(data)
        elif path in TEST_FILES:
            data = (REPO / TEST_FILES[path]).read_bytes()
            self.reply(len(data))
            self.wfile.write(data)
        elif path.startswith("/pkg/"):
            self.package(path[len("/pkg/"):])
        else:
            self.send_error(404)

    def package(self, name):
        # A plain file name: no slashes, no leading dot.
        if not re.fullmatch(r"[A-Za-z0-9@_+][A-Za-z0-9@._+:~-]*", name):
            return self.send_error(404)
        cached = self.server.cache / name
        state = "hit"
        if not cached.is_file():
            state = "miss"
            for repo in REPOS:
                try:
                    fetch(f"{MIRROR}/{repo}/os/x86_64/{quote(name)}", cached)
                    break
                except urllib.error.HTTPError as e:
                    if e.code != 404:
                        return self.send_error(502, str(e))
                except OSError as e:
                    return self.send_error(502, str(e))
            else:
                return self.send_error(404)
        with cached.open("rb") as f:
            self.reply(os.fstat(f.fileno()).st_size, {"X-Cache": state})
            shutil.copyfileobj(f, self.wfile)

    def reply(self, length, headers={}):
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(length))
        for key, value in headers.items():
            self.send_header(key, value)
        self.end_headers()


def start(script=REPO / "install.sh", cache=REPO / "build/pkgcache"):
    """Serve in a background thread on a free port; returns the port."""
    # QEMU's user network forwards 10.0.2.2 to the container's loopback.
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.script, server.cache = Path(script), Path(cache)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server.server_port
