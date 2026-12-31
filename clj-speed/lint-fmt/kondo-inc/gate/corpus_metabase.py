"""Corpus 1: metabase at a fixed commit, with the hook imports of its libraries.
"medium" lints a fixed set of its directories; "large" lints all of it."""
import hashlib
import os
import re
import shutil
import subprocess
import urllib.request

import corpus_small
import lib

COMMIT = "80671e664339d49f299d1b667de715ce4bead56f"
URL = "https://github.com/metabase/metabase"
# libraries whose clj-kondo.exports hold hooks metabase's config refers to
# (group, artifact, sha256 of the version deps.edn pins)
JARS = [("io.github.camsaul", "toucan2",
         {"1.0.571": "788dfde306c1a91648d140b56b2fc08717234636e6847dddddca3aba07874297"}),
        ("methodical", "methodical",
         {"1.0.127": "f006f2b3145e5bd6998fa3c0e8911fa488503ceb22bfae9170c7a78c4eecb7ee"})]

MEDIUM = ["api", "channel", "collections", "dashboards", "events", "models", "notification",
          "parameters", "permissions", "pulse", "queries", "revisions"]


def sh(*cmd, **kw):
    subprocess.run(list(cmd), check=True, **kw)


def origin(log):
    """A repository that has COMMIT: env METABASE_ORIGIN, else a shallow clone."""
    path = os.environ.get("METABASE_ORIGIN")
    if path:
        return os.path.abspath(path)
    path = os.path.join(lib.scratch_dir(), "mb-origin")
    if not os.path.isdir(os.path.join(path, ".git")):
        sh("git", "init", "-q", path)
    have = subprocess.run(["git", "-C", path, "cat-file", "-e", COMMIT + "^{commit}"],
                          capture_output=True).returncode == 0
    if not have:
        log.say("fetching %s %s" % (URL, COMMIT))
        sh("git", "-C", path, "fetch", "-q", "--depth", "1", URL, COMMIT)
    return path


def jar(log, deps, group, artifact, pins, dest):
    m = re.search(r"%s/%s\s+\{:mvn/version\s+\"([^\"]+)\"" % (re.escape(group), artifact), deps)
    if not m:
        raise RuntimeError("deps.edn does not pin %s/%s" % (group, artifact))
    version = m.group(1)
    if version not in pins:
        raise RuntimeError("no checksum for %s/%s %s" % (group, artifact, version))
    name = "%s-%s.jar" % (artifact, version)
    path = os.path.join(dest, name)
    url = "https://repo.clojars.org/%s/%s/%s/%s" % (group.replace(".", "/"), artifact, version, name)
    log.say("downloading " + url)
    urllib.request.urlretrieve(url, path)
    got = lib.sha256_file(path)
    if got != pins[version]:
        raise RuntimeError("checksum mismatch for %s: %s" % (name, got))
    return path


def prepare(tools):
    """The pristine repository (cached in the scratch dir)."""
    log = tools.log
    tag = hashlib.sha256(repr((COMMIT, JARS, corpus_small.ci_config(), tools.stock_hash)).encode()).hexdigest()[:12]
    base = os.path.join(lib.scratch_dir(), "metabase-" + tag)
    repo = os.path.join(base, "repo")
    if os.path.exists(os.path.join(base, "ready")):
        return repo
    log.say("preparing metabase in " + base)
    shutil.rmtree(base, ignore_errors=True)
    os.makedirs(repo)
    src = origin(log)
    # check COMMIT out into repo through a temporary index: origin stays untouched
    index = os.path.join(base, "index")
    gitdir = subprocess.run(["git", "-C", src, "rev-parse", "--absolute-git-dir"], check=True,
                            capture_output=True, text=True).stdout.strip()
    sh("git", "--git-dir", gitdir, "--work-tree", repo, "checkout", "-q", COMMIT, "--", ".",
       env=dict(os.environ, GIT_INDEX_FILE=index), cwd=repo)
    os.remove(index)
    with open(os.path.join(repo, "deps.edn"), encoding="utf-8") as f:
        deps = f.read()
    jars = [jar(log, deps, g, a, pins, base) for g, a, pins in JARS]
    r = lib.run([tools.stock, "--config-dir", ".clj-kondo", "--copy-configs", "--dependencies",
                 "--skip-lint", "--lint", os.pathsep.join(jars)], repo)
    log.log(r.out + r.err)
    if r.rc:
        raise RuntimeError("importing hook configs failed: " + r.err[-1000:])
    with open(os.path.join(repo, ".clj-kondo", "ci-config.edn"), "w") as f:
        f.write(corpus_small.ci_config())
    shutil.rmtree(os.path.join(repo, ".clj-kondo", ".cache"), ignore_errors=True)
    shutil.rmtree(os.path.join(repo, lib.INLINE), ignore_errors=True)
    sh("git", "init", "-q", repo)
    lib.git(repo, "symbolic-ref", "HEAD", "refs/heads/gate-main")
    with open(os.path.join(repo, ".git", "info", "exclude"), "a") as f:
        f.write(".clj-kondo/.cache/\n.clj-kondo/inline-configs/\n")
    lib.git(repo, "add", "-A", "-f", ".")
    lib.git(repo, "commit", "-q", "-m", "metabase " + COMMIT)
    open(os.path.join(base, "ready"), "w").close()
    return repo


def medium_args(repo):
    paths = [p for d in MEDIUM for p in ("src/metabase/" + d, "test/metabase/" + d)
             if os.path.isdir(os.path.join(repo, p))]
    i = lib.BASE_ARGS.index("--lint")
    args = lib.BASE_ARGS[:i]
    for p in paths + ["resources/migrations/"]:
        args += ["--lint", p]
    return args
