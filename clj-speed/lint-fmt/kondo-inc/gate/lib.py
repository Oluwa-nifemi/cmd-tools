"""Shared machinery of the gate: running stock and the tool, tree pairs, comparison, log."""
import collections
import hashlib
import json
import os
import platform
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
import zipfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
VERSION = "2026.04.15"
BASE_ARGS = ["--config-dir", ".clj-kondo", "--config", ".clj-kondo/ci-config.edn",
             "--parallel", "--lint", "src", "--lint", "test", "--lint", "resources/migrations/"]
# What stock reads in a worktree.
ROOTS = ["src", "test", "resources/migrations", ".clj-kondo"]
OLD_MTIME = 978307200  # 2001-01-01
SUMMARY = re.compile(r"^linting took \d+ms, errors: (\d+)(?:, warnings: (\d+))?$")

# sha256 of the release zips, as published next to them on GitHub.
STOCK_ZIPS = {
    "linux-amd64": "8e3eb3b013b66976f3f4494d44ed6327105401551a10c060a5a12db144a2ef6e",
    "linux-aarch64": "de76ed4d754c87f34732dee4b2b1fac4a8fc3168bce45a4770e2457f5d84c1c6",
    "macos-amd64": "4298a2d64cc5b706f1c4f4b4e88f0d5ef6136ac79441928b780243ed959e5492",
    "macos-aarch64": "f22182837bf82c8869b275f2778231fa79511c546f903bf3c6fc0ec99fb030b0",
}


class Log:
    def __init__(self, path):
        os.makedirs(os.path.dirname(path), exist_ok=True)
        self.path = path
        self.f = open(path, "w", encoding="utf-8")
        self.results = []

    def log(self, text):
        self.f.write(text + "\n")
        self.f.flush()

    def say(self, text):
        print(text, flush=True)
        self.log(text)

    def result(self, name, ok, detail=""):
        self.results.append((name, ok))
        line = "%s %s%s" % ("PASS" if ok else "FAIL", name, (": " + detail) if detail else "")
        self.say(line[:600])
        if len(line) > 600:
            self.log(line)


def scratch_dir():
    d = os.environ.get("GATE_TMP") or os.path.join(REPO, ".cache", "gate")
    os.makedirs(d, exist_ok=True)
    return os.path.abspath(d)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def platform_key():
    os_name = {"Linux": "linux", "Darwin": "macos"}.get(platform.system())
    arch = {"x86_64": "amd64", "AMD64": "amd64", "arm64": "aarch64", "aarch64": "aarch64"}.get(platform.machine())
    return "%s-%s" % (os_name, arch)


def find_stock(log):
    """env STOCK, or the downloaded and checksum-verified release binary."""
    env = os.environ.get("STOCK")
    if env:
        path = os.path.abspath(env)
    else:
        key = platform_key()
        if key not in STOCK_ZIPS:
            raise SystemExit("gate: no pinned stock binary for %s; set STOCK" % key)
        d = os.path.join(scratch_dir(), "stock-" + VERSION)
        os.makedirs(d, exist_ok=True)
        name = "clj-kondo-%s-%s.zip" % (VERSION, key)
        zpath = os.path.join(d, name)
        if not os.path.exists(zpath):
            url = "https://github.com/clj-kondo/clj-kondo/releases/download/v%s/%s" % (VERSION, name)
            log.say("downloading " + url)
            urllib.request.urlretrieve(url, zpath + ".part")
            os.replace(zpath + ".part", zpath)
        got = sha256_file(zpath)
        if got != STOCK_ZIPS[key]:
            raise SystemExit("gate: checksum mismatch for %s: %s" % (zpath, got))
        with zipfile.ZipFile(zpath) as z:
            z.extract("clj-kondo", d)
        path = os.path.join(d, "clj-kondo")
        os.chmod(path, 0o755)
    out = subprocess.run([path, "--version"], capture_output=True, text=True).stdout.strip()
    if out != "clj-kondo v" + VERSION:
        raise SystemExit("gate: %s is %r, expected v%s" % (path, out, VERSION))
    return path


class Result:
    def __init__(self, rc, out, err, secs, timed_out=False):
        self.rc, self.out, self.err, self.secs, self.timed_out = rc, out, err, secs, timed_out
        self.findings = []
        self.summary = None
        for line in out.split("\n"):
            m = SUMMARY.match(line)
            if m:
                self.summary = (int(m.group(1)), int(m.group(2) or 0))
            elif line:
                self.findings.append(line)
        self.findings.sort()

    def fallback_lines(self):
        return [l for l in self.err.split("\n") if l.startswith("kondo-inc: ")]

    def by_file(self):
        d = collections.defaultdict(list)
        for line in self.findings:
            d[line.split(":", 1)[0]].append(line)
        return d


def changed_files(a, b):
    x, y = a.by_file(), b.by_file()
    return sorted(k for k in set(x) | set(y) if x.get(k) != y.get(k))


class Proc:
    """A run in its own process group, so it can be killed with its children."""

    def __init__(self, cmd, cwd, env):
        self.out = tempfile.TemporaryFile()
        self.err = tempfile.TemporaryFile()
        self.start = time.monotonic()
        self.p = subprocess.Popen(cmd, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                                  stdout=self.out, stderr=self.err, start_new_session=True)

    def kill(self):
        try:
            os.killpg(self.p.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass

    def wait(self, timeout=900):
        # a blocking wait with a watchdog: Popen.wait(timeout) polls, which
        # would distort the measured wall time
        hit = []
        timer = threading.Timer(timeout, lambda: (hit.append(True), self.kill()))
        timer.start()
        self.p.wait()
        secs = time.monotonic() - self.start
        timer.cancel()
        timed_out = bool(hit)
        texts = []
        for f in (self.out, self.err):
            f.seek(0)
            texts.append(f.read().decode("utf-8", "replace"))
            f.close()
        return Result(self.p.returncode, texts[0], texts[1], secs, timed_out)


def run(cmd, cwd, env=None):
    return Proc(cmd, cwd, env or dict(os.environ)).wait()


def git(tree, *args):
    p = subprocess.run(["git", "-c", "user.name=gate", "-c", "user.email=gate@localhost",
                        "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null",
                        "-c", "gc.auto=0"] + list(args), cwd=tree, capture_output=True, text=True)
    if p.returncode:
        raise RuntimeError("git %s in %s: %s" % (" ".join(args), tree, p.stderr))
    return p.stdout


def walk(tree):
    """Relative paths of all files stock can read in this worktree."""
    out = []
    for root in ROOTS:
        for d, dirs, files in os.walk(os.path.join(tree, root)):
            rel = os.path.relpath(d, tree).replace(os.sep, "/")
            if rel == ".clj-kondo":
                dirs[:] = [x for x in dirs if x != ".cache"]
            dirs.sort()
            out.extend(rel + "/" + f for f in sorted(files))
    return out


def read_bytes(path):
    with open(path, "rb") as f:
        return f.read()


def state(tree, prefix=""):
    return {p: hashlib.sha256(read_bytes(os.path.join(tree, p))).hexdigest()
            for p in walk(tree) if p.startswith(prefix)}


INLINE = ".clj-kondo/inline-configs/"


def inline_configs(tree):
    base = os.path.join(tree, INLINE)
    out = {}
    for d, _, files in os.walk(base):
        for f in files:
            p = os.path.join(d, f)
            out[os.path.relpath(p, tree)] = read_bytes(p).decode("utf-8", "replace")
    return out


def set_old_mtimes(tree):
    for p in walk(tree):
        os.utime(os.path.join(tree, p), (OLD_MTIME, OLD_MTIME))


def apply_ops(tree, ops):
    """ops: ("write", path, text) | ("delete", path) | ("move", path, newpath)
    | ("write-keep-mtime", path, text)"""
    for op in ops:
        path = os.path.join(tree, op[1])
        if op[0] in ("write", "write-keep-mtime"):
            os.makedirs(os.path.dirname(path), exist_ok=True)
            st = os.stat(path) if op[0] == "write-keep-mtime" else None
            with open(path, "w", encoding="utf-8", newline="") as f:
                f.write(op[2])
            if st:
                os.utime(path, ns=(st.st_atime_ns, st.st_mtime_ns))
        elif op[0] == "delete":
            os.remove(path)
        elif op[0] == "move":
            dst = os.path.join(tree, op[2])
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            os.rename(path, dst)
        else:
            raise ValueError(op)


def op_paths(ops):
    s = set()
    for op in ops:
        s.add(op[1])
        if op[0] == "move":
            s.add(op[2])
    return s


class Tools:
    def __init__(self, log, stock, inc):
        self.log, self.stock, self.inc = log, stock, inc
        self.stock_hash = sha256_file(stock)
        self.args = BASE_ARGS  # the command of the current corpus
        self.missing_hooks = set()
        self.oracle_runs = 0
        self.memo = os.environ.get("GATE_ORACLE_MEMO")
        if self.memo:
            self.memo = os.path.abspath(self.memo)
            os.makedirs(self.memo, exist_ok=True)

    def note_hooks(self, err):
        self.missing_hooks.update(re.findall(r"WARNING: file (\S+) not found while loading hook", err))
        self.missing_hooks.update(re.findall(r"WARNING: error while trying to read hook for (\S+):", err))

    def oracle(self, tree, args=None):
        args = args or self.args
        key = None
        if self.memo:
            blob = json.dumps([self.stock_hash, args, sorted(state(tree).items())])
            key = os.path.join(self.memo, hashlib.sha256(blob.encode()).hexdigest() + ".json")
            if os.path.exists(key):
                with open(key) as f:
                    m = json.load(f)
                # stock's side effect on the config dir
                shutil.rmtree(os.path.join(tree, INLINE), ignore_errors=True)
                apply_ops(tree, [("write", p, t) for p, t in m["inline"].items()])
                self.note_hooks(m["err"])
                return Result(m["rc"], m["out"], m["err"], m["secs"])
        cache = tempfile.mkdtemp(prefix="oracle-cache-")
        try:
            r = run([self.stock] + args + ["--cache-dir", cache], tree)
        finally:
            shutil.rmtree(cache, ignore_errors=True)
        if r.timed_out or r.summary is None:
            raise RuntimeError("oracle run failed in %s: rc=%s\n%s" % (tree, r.rc, r.err[-2000:]))
        self.oracle_runs += 1
        self.note_hooks(r.err)
        self.log.log("  full stock run %d: %.2fs" % (self.oracle_runs, r.secs))
        if key:
            with open(key + ".tmp%d" % os.getpid(), "w") as f:
                json.dump({"rc": r.rc, "out": r.out, "err": r.err, "secs": r.secs,
                           "inline": inline_configs(tree)}, f)
            os.replace(key + ".tmp%d" % os.getpid(), key)
        return r

    def start_inc(self, tree, cache, args=None):
        env = dict(os.environ, KONDO_INC_CACHE_DIR=cache, STOCK=self.stock)
        return Proc([self.inc] + (args or self.args), tree, env)

    def run_inc(self, tree, cache, args=None):
        return self.start_inc(tree, cache, args).wait()


def compare(oracle, got, s_tree, k_tree):
    """List of differences between the two runs and the two trees; empty = identical."""
    diffs = []
    if got.timed_out:
        diffs.append("tool timed out")
    a, b = collections.Counter(oracle.findings), collections.Counter(got.findings)
    if a != b:
        missing, extra = sorted((a - b).elements()), sorted((b - a).elements())
        diffs.append("findings: %d missing, %d extra" % (len(missing), len(extra)))
        diffs.extend("  - " + l for l in missing[:20])
        diffs.extend("  + " + l for l in extra[:20])
    if oracle.summary != got.summary:
        diffs.append("summary (errors, warnings): oracle %s, tool %s" % (oracle.summary, got.summary))
    if oracle.rc != got.rc:
        diffs.append("exit code: oracle %s, tool %s" % (oracle.rc, got.rc))
    x, y = inline_configs(s_tree), inline_configs(k_tree)
    if x != y:
        diffs.append("inline-configs differ: " + ", ".join(sorted(
            k for k in set(x) | set(y) if x.get(k) != y.get(k))[:10]))
    a, b = state(s_tree), state(k_tree)
    other = sorted(k for k in set(a) | set(b) if a.get(k) != b.get(k) and not k.startswith(INLINE))
    if other:
        diffs.append("worktree files differ: " + ", ".join(other[:10]))
    a, b = (git(t, "status", "--porcelain", "-uall") for t in (s_tree, k_tree))
    if a != b:
        diffs.append("git status differs between the trees: %r / %r" % (a[:300], b[:300]))
    if diffs and got.err.strip():
        diffs.append("tool stderr: " + got.err.strip()[-1500:])
    return diffs


def make_clone(src, dst, branch="gate-main"):
    """A checkout of the prepared corpus repo with old mtimes."""
    subprocess.run(["git", "clone", "-q", "--local", "--no-checkout", src, dst], check=True)
    with open(os.path.join(dst, ".git", "info", "exclude"), "a") as f:
        f.write("\n.clj-kondo/.cache/\n.clj-kondo/inline-configs/\n")
    git(dst, "checkout", "-q", "-B", branch, "origin/HEAD")
    set_old_mtimes(dst)


def snap_files(cache):
    return sorted(os.path.join(d, f) for d, _, fs in os.walk(cache) for f in fs
                  if f.endswith(".snap") and d != cache)
