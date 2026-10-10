#!/usr/bin/env python3
"""Download the big layers of a container image in small pieces, so a dropped
connection costs one piece and not the whole image. Run it again to continue.

Usage: fetch_layers.py IMAGE FOLDER [DIGEST_TO_SKIP...]
Prints "DIGEST SIZE FILE" for each layer. containerd checks the digest later.
       fetch_layers.py --info IMAGE         prints "ID SIZE LAYER,LAYER"
       fetch_layers.py --tags REPOSITORY    prints "TAG ID SIZE" for each version
ID is the digest of the image's configuration.
Exits 2 if this registry cannot be used this way, 1 if the network failed.
"""
import json
import os
import re
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor

PIECE = int(os.environ.get("EDEN_FETCH_PIECE", 32 << 20))
WORKERS = 8
TRIES = int(os.environ.get("EDEN_FETCH_TRIES", "25"))
TIMEOUT = 30
INDEX = ("application/vnd.oci.image.index.v1+json",
         "application/vnd.docker.distribution.manifest.list.v2+json")
MANIFEST = ("application/vnd.oci.image.manifest.v1+json",
            "application/vnd.docker.distribution.manifest.v2+json")


class Unsupported(Exception):
    pass


def split(image):
    host, _, rest = image.partition("/")
    if not rest or ("." not in host and ":" not in host and host != "localhost"):
        host, rest = "docker.io", image
    if "@" in rest:
        repo, ref = rest.split("@", 1)
    else:
        m = re.fullmatch(r"(.+?)(?::([^:/]+))?", rest)
        repo, ref = m[1], m[2] or "latest"
    if host == "docker.io":
        host = "registry-1.docker.io"
        repo = repo if "/" in repo else "library/" + repo
    return host, repo, ref


class Registry:
    def __init__(self, host, repo):
        plain = host.split(":")[0] in ("localhost", "127.0.0.1")
        self.base = f"{'http' if plain else 'https'}://{host}/v2/{repo}"
        self.repo, self.token, self.until, self.lock = repo, None, 0, threading.Lock()

    def login(self, challenge):
        """Anonymous token, as any client gets for a public image."""
        kind, _, rest = challenge.partition(" ")
        field = dict(re.findall(r'(\w+)="([^"]*)"', rest))
        if kind.lower() != "bearer" or "realm" not in field:
            raise Unsupported("the registry wants a password")
        query = {"scope": f"repository:{self.repo}:pull"}
        if "service" in field:
            query["service"] = field["service"]
        with urllib.request.urlopen(field["realm"] + "?" + urllib.parse.urlencode(query), timeout=TIMEOUT) as r:
            answer = json.load(r)
        self.token = answer.get("token") or answer.get("access_token")
        self.until = time.monotonic() + int(answer.get("expires_in") or 60) * 0.7

    def open(self, path, headers):
        for again in (True, False):
            req = urllib.request.Request(self.base + path, headers=headers)
            with self.lock:
                token = self.token if time.monotonic() < self.until else None
            if token:
                # Not sent on to the download server the registry redirects to
                req.add_unredirected_header("Authorization", "Bearer " + token)
            try:
                return urllib.request.urlopen(req, timeout=TIMEOUT)
            except urllib.error.HTTPError as e:
                if e.code != 401 or not again:
                    raise
                with self.lock:
                    self.login(e.headers.get("WWW-Authenticate", ""))


def retry(work):
    for n in range(1, TRIES + 1):
        try:
            return work()
        except urllib.error.HTTPError as e:
            if e.code in (400, 401, 404, 405, 416):
                raise Unsupported(f"the registry answered {e.code}") from None
            error = e
        except (OSError, EOFError, ValueError) as e:
            error = e
        if n < TRIES:
            time.sleep(min(2 * n, 20))
    raise ConnectionError(getattr(error, "reason", None) or error)


def manifest(reg, ref):
    def get():
        with reg.open(f"/manifests/{ref}", {"Accept": ", ".join(INDEX + MANIFEST)}) as r:
            return json.load(r)
    m = retry(get)
    if "manifests" in m:
        for one in m["manifests"]:
            p = one.get("platform", {})
            if p.get("os") == "linux" and p.get("architecture") == "amd64":
                return manifest(reg, one["digest"])
        raise Unsupported("no Intel/AMD version of this image")
    if "layers" not in m:
        raise Unsupported("unknown image format")
    return m


def describe(m):
    return m["config"]["digest"], sum(x["size"] for x in m["layers"]), ",".join(x["digest"] for x in m["layers"])


def info(image):
    host, repo, ref = split(image)
    print(*describe(manifest(Registry(host, repo), ref)))


def tags(image):
    host, repo, _ = split(image)
    reg = Registry(host, repo)

    def get():
        with reg.open("/tags/list", {}) as r:
            return json.load(r)["tags"]
    names = retry(get)

    def one(tag):
        try:
            return describe(manifest(reg, tag))
        except Unsupported:  # not an Intel/AMD image
            return None
    with ThreadPoolExecutor(WORKERS) as pool:
        for tag, d in zip(names, pool.map(one, names)):
            if d:
                print(tag, d[0], d[1])


def download(reg, digest, size, path):
    record = path + ".pieces"
    have = set()
    if os.path.exists(path) and os.path.getsize(path) == size and os.path.exists(record):
        with open(record) as f:
            have = {int(x) for x in f.read().split()}
    else:
        open(record, "w").close()
        with open(path, "wb") as f:
            f.truncate(size)
    todo = [i for i in range((size + PIECE - 1) // PIECE) if i not in have]
    if have:
        print(f"    Continuing: {len(have) * PIECE >> 20} MB are already here", file=sys.stderr)
    lock, state = threading.Lock(), {"got": size - sum(min(PIECE, size - i * PIECE) for i in todo), "said": time.monotonic()}
    out, log = os.open(path, os.O_WRONLY), open(record, "a")

    def piece(i):
        start = i * PIECE
        want = min(PIECE, size - start)

        def get():
            with reg.open(f"/blobs/{digest}", {"Range": f"bytes={start}-{start + want - 1}"}) as r:
                if r.status != 206:
                    raise Unsupported("the registry cannot send pieces")
                data = r.read(want)
            if len(data) != want:
                raise EOFError("the connection closed early")
            return data
        os.pwrite(out, retry(get), start)
        with lock:
            log.write(f"{i}\n")
            log.flush()
            state["got"] += want
            if time.monotonic() - state["said"] >= 15 or state["got"] == size:
                state["said"] = time.monotonic()
                print(f"    {state['got'] / 1e9:.1f} of {size / 1e9:.1f} GB", file=sys.stderr, flush=True)

    pool = ThreadPoolExecutor(WORKERS)
    try:
        for job in [pool.submit(piece, i) for i in todo]:
            job.result()
    except BaseException:
        pool.shutdown(wait=False, cancel_futures=True)
        raise
    pool.shutdown()
    os.close(out)
    log.close()


def main():
    image, folder, skip = sys.argv[1], sys.argv[2], set(sys.argv[3:])
    host, repo, ref = split(image)
    reg = Registry(host, repo)
    os.makedirs(folder, exist_ok=True)
    layers = {x["digest"]: x["size"] for x in manifest(reg, ref)["layers"] if x["size"] > 2 * PIECE}
    names = {d.replace(":", "_") for d in layers}
    for old in os.listdir(folder):  # pieces of an older image
        if old.split(".")[0] not in names:
            os.remove(os.path.join(folder, old))
    for digest, size in layers.items():
        if digest in skip:
            continue
        path = os.path.join(folder, digest.replace(":", "_"))
        download(reg, digest, size, path)
        print(digest, size, path, flush=True)


try:
    if sys.argv[1] == "--info":
        info(sys.argv[2])
    elif sys.argv[1] == "--tags":
        tags(sys.argv[2])
    else:
        main()
except Unsupported as e:
    print(f"    Not downloading in pieces: {e}", file=sys.stderr)
    code = 2
except KeyboardInterrupt:
    code = 130
except Exception as e:  # network or disk
    print(f"    Download stopped: {e}", file=sys.stderr)
    code = 1
else:
    code = 0
sys.stdout.flush()
sys.stderr.flush()
os._exit(code)  # do not wait for downloads still running
