"""The edit steps, shared by all corpora. Targets are picked from stock's own
analysis of the pristine tree, deterministically."""
import collections
import gzip
import hashlib
import json
import os
import re
import shutil
import tempfile
import time
import traceback

import corpus_small
from lib import (INLINE, ROOTS, apply_ops, changed_files, compare, git, inline_configs,
                 op_paths, read_bytes, run, set_old_mtimes, snap_files)

STEP_NAMES = ["cold", "nochange", "body", "edit10", "edit20", "rename", "delete-var", "arity",
              "macro", "deprecated", "private", "ns-rename", "file-add", "file-delete",
              "file-move", "undo", "inline-add", "inline-remove", "linter-level", "lint-as",
              "hook-edit", "same-size", "branch-switch", "worktree", "concurrent-cold",
              "concurrent-warm", "kill-cold", "kill-warm", "truncated", "bitflip",
              "zero-length", "fail-level", "multi-path"]

CI = ".clj-kondo/ci-config.edn"
HOOK = ".clj-kondo/gate_hooks/probe.clj"


def hook_source(version):
    return """(ns gate-hooks.probe
  (:require [clj-kondo.hooks-api :as api]))

(defn hooked [{:keys [node]}]
  (api/reg-finding! (assoc (meta node) :message "gate hook %s" :type :gate/probe))
  {:node node})
""" % version


def read(tree, path):
    return read_bytes(os.path.join(tree, path)).decode("utf-8")


def appended(tree, path, text):
    s = read(tree, path)
    return ("write", path, s + ("" if s.endswith("\n") else "\n") + text)


def replaced(tree, path, old, new, keep_mtime=False):
    s = read(tree, path)
    if old not in s:
        raise RuntimeError("edit target %r not found in %s" % (old, path))
    return ("write-keep-mtime" if keep_mtime else "write", path, s.replace(old, new, 1))


def offset(text, row, col):
    lines = text.split("\n")
    return sum(len(l) + 1 for l in lines[:row - 1]) + col - 1


def param_vector(text, start):
    """Offset of the first '[' at the nesting depth of `start` (which is inside a
    defn form), skipping strings, comments and attribute maps."""
    depth, i, n = 0, start, len(text)
    while i < n:
        c = text[i]
        if c == '"':
            i += 1
            while i < n and text[i] != '"':
                i += 2 if text[i] == "\\" else 1
        elif c == ";":
            while i < n and text[i] != "\n":
                i += 1
        elif c == "\\":
            i += 1
        elif c == "[" and depth == 0:
            return i
        elif c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
            if depth < 0:
                break
        i += 1
    return None


def analysis_file(pristine, args):
    key = hashlib.sha256(repr(args).encode()).hexdigest()[:12]
    return os.path.join(os.path.dirname(pristine), "analysis-%s.json.gz" % key)


def analyse(log, stock, pristine, args, cache_file=None):
    """stock's analysis output for a copy of the pristine tree."""
    if cache_file and os.path.exists(cache_file):
        with gzip.open(cache_file, "rt", encoding="utf-8") as f:
            return json.load(f)
    tmp = tempfile.mkdtemp(prefix="gate-analysis-")
    try:
        copy = os.path.join(tmp, "tree")
        for root in ROOTS:
            if os.path.isdir(os.path.join(pristine, root)):
                shutil.copytree(os.path.join(pristine, root), os.path.join(copy, root), symlinks=True)
        r = run([stock] + args + ["--config", "{:output {:analysis true :format :json}}",
                                  "--cache-dir", os.path.join(tmp, "cache")], copy)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    log.log("  analysis run of stock: %.1fs" % r.secs)
    data = json.loads(r.out)
    if cache_file:
        with gzip.open(cache_file, "wt", encoding="utf-8") as f:
            json.dump(data, f)
    return data


class Targets:
    """Picks, from stock's analysis output, what the steps edit."""

    def __init__(self, log, data):
        a = data["analysis"]
        ns_files = collections.defaultdict(set)
        for d in a["namespace-definitions"]:
            ns_files[d["name"]].add(d["filename"])
        users = collections.defaultdict(set)
        for u in a["namespace-usages"]:
            if u["filename"] not in ns_files.get(u["to"], ()):
                users[u["to"]].add(u["filename"])
        single = {n: next(iter(f)) for n, f in ns_files.items() if len(f) == 1}
        cands = sorted(n for n, f in single.items()
                       if f.startswith("src/") and f.endswith(".clj") and 1 <= len(users[n]) <= 8)
        if len(cands) < 4:
            raise RuntimeError("too few candidate namespaces: %s" % cands)
        # probes, renamed ns, deleted file, moved file
        self.n, self.n_ren, self.n_del, self.n_move = cands[:4]
        self.ns_file = {n: single[n] for n in cands[:4]}
        tests = sorted(f for n, f in single.items() if f.startswith("test/") and f.endswith(".clj"))
        self.m = tests[0]
        gone = {self.ns_file[x] for x in (self.n_ren, self.n_del, self.n_move)}

        usage = collections.defaultdict(set)
        for u in a["var-usages"]:
            usage[(u["to"], u["name"])].add(u["filename"])
        count = collections.Counter((d["ns"], d["name"]) for d in a["var-definitions"])
        self.vars = []
        for d in sorted(a["var-definitions"], key=lambda d: (d["ns"], d["name"])):
            key = (d["ns"], d["name"])
            others = usage[key] - {d["filename"]} - gone
            if (d.get("defined-by") == "clojure.core/defn" and count[key] == 1
                    and d["ns"] in single and d["filename"].endswith(".clj")
                    and d["filename"].startswith("src/") and d["filename"] not in gone
                    and not d.get("private") and not d.get("deprecated")
                    and len(d.get("fixed-arities") or []) == 1 and not d.get("varargs-min-arity")
                    and 1 <= len(others) <= 8):
                self.vars.append(dict(d, users=sorted(others)))
        kinds = ["rename", "delete-var", "arity", "deprecated", "private"]
        # spread over namespaces first
        chosen, seen = [], set()
        for d in self.vars:
            if d["ns"] not in seen:
                chosen.append(d)
                seen.add(d["ns"])
        chosen += [d for d in self.vars if d not in chosen]
        self.real = dict(zip(kinds, chosen))

        broken = {x["filename"] for x in data["findings"] if x["type"] == "syntax"}
        sources = sorted({f for f in single.values() if f.startswith("src/")} - gone - broken
                         - {self.ns_file[self.n], self.m})
        self.spread = sources[::max(1, len(sources) // 25)]
        log.log("targets: probe ns %s (%s), caller %s, renamed %s, deleted %s, moved %s" %
                (self.n, self.ns_file[self.n], self.m, self.n_ren, self.n_del, self.n_move))
        for k, d in self.real.items():
            log.log("targets: real var for %s: %s/%s used by %s" % (k, d["ns"], d["name"], d["users"]))


class Side:
    """A tree pair and what stock last said about it."""

    def __init__(self, s, k):
        self.s, self.k = s, k
        self.prev = None


class Steps:
    def __init__(self, tools, corpus, side, workdir, targets, selected):
        self.tools, self.log = tools, tools.log
        self.corpus, self.side, self.work, self.t = corpus, side, workdir, targets
        self.selected = selected
        self.cache = os.path.join(workdir, "tool-cache")
        self.ncache = 0
        self.side2 = None
        self.branch_made = False
        self.history = []          # undo ops of each edit on the main pair
        roots = [tools.args[i + 1] for i, x in enumerate(tools.args) if x == "--lint"]
        src = next(r for r in roots if r.startswith("src")).rstrip("/")
        self.add_dir = "src/gate" if src == "src" else src  # for new files
        self.cold_secs = self.warm_secs = 1.0
        self.fallbacks = []

    # ---- basics ------------------------------------------------------------
    def new_cache(self):
        self.ncache += 1
        self.cache = os.path.join(self.work, "tool-cache-%d" % self.ncache)

    def edit(self, ops, side=None):
        side = side or self.side
        undo = []
        for op in reversed(ops):
            if op[0] == "move":
                undo.append(("move", op[2], op[1]))
            elif os.path.exists(os.path.join(side.s, op[1])):
                undo.append(("write", op[1], read(side.s, op[1])))
            else:
                undo.append(("delete", op[1]))
        for tree in (side.s, side.k):
            apply_ops(tree, ops)
        if side is self.side:
            self.history.append(undo)
        return op_paths(ops)

    def judge(self, name, side, oracle, got, expect, edited, config, args):
        """Returns the list of problems of one comparison."""
        problems = compare(oracle, got, side.s, side.k)
        if args is None:  # the findings of other commands are not comparable
            if expect and side.prev is None:
                problems.append("internal: no previous oracle result")
            elif expect:
                changed = changed_files(side.prev, oracle)
                unedited = [f for f in changed if f not in edited]
                self.log.log("%s: oracle findings changed in %s; unedited: %s" %
                             (name, changed[:30], unedited[:30]))
                if expect == "same" and changed:
                    problems.append("gate: expected no change, oracle changed in %s" % changed[:5])
                elif expect == "any" and not changed:
                    problems.append("gate: the edit changed nothing in the oracle")
                elif expect == "other" and not unedited:
                    problems.append("gate: no change in an unedited file (changed: %s)" % changed[:5])
            side.prev = oracle
        if got.fallback_lines():  # every command the gate runs is a supported one
            self.fallbacks.append(name)
            self.log.result(name + "/incremental", False, "fell back: " + got.fallback_lines()[0])
        return problems

    def report(self, name, problems, oracle, side, note=""):
        info = "%d findings, errors/warnings %s, exit %d" % (len(oracle.findings), oracle.summary, oracle.rc)
        if note:
            info += ", " + note
        if problems:
            self.log.result(name, False, problems[0] + " (" + info + ")")
            for p in problems:
                self.log.log("    " + p)
            # do not let diverged inline configs fail every later step
            if inline_configs(side.s) != inline_configs(side.k):
                shutil.rmtree(os.path.join(side.k, INLINE), ignore_errors=True)
                apply_ops(side.k, [("write", p, t) for p, t in inline_configs(side.s).items()])
                self.log.log("    (copied inline-configs from tree S to tree K to continue)")
        else:
            self.log.result(name, True, info)

    def run_pair(self, side, args=None):
        oracle = self.tools.oracle(side.s, args)
        got = self.tools.run_inc(side.k, self.cache, args)
        self.log.log("  runs: stock %.2fs, tool %.2fs rc=%s; tool stderr: %s" %
                     (oracle.secs, got.secs, got.rc, got.err.strip()[-600:]))
        return oracle, got

    def check(self, step, expect=None, edited=(), config=False, side=None, args=None,
              note=""):
        side = side or self.side
        name = self.corpus + "/" + step
        oracle, got = self.run_pair(side, args)
        self.warm_secs = got.secs
        problems = self.judge(name, side, oracle, got, expect, set(edited), config, args)
        self.report(name, problems, oracle, side, note)
        return got

    def settle(self, step, side=None):
        """Run until the oracle repeats (inline-configs written and loaded)."""
        side = side or self.side
        name = self.corpus + "/" + step
        problems = []
        for i in range(5):
            last = side.prev
            oracle, got = self.run_pair(side)
            problems += compare(oracle, got, side.s, side.k)
            side.prev = oracle
            if last and last.findings == oracle.findings:
                break
        else:
            problems.append("gate: oracle does not settle")
        self.report(name, problems, side.prev, side, "%d runs" % (i + 1))

    # ---- the steps ---------------------------------------------------------
    def run_all(self):
        self.guard("cold", self.step_cold)
        self.guard("warm-up", lambda: self.settle("warm-up"))
        if "nochange" in self.selected:
            self.guard("nochange", lambda: self.check("nochange", "same", config=None))
        n = len(snap_files(self.cache))
        self.log.result(self.corpus + "/incremental/cache-entries", n > 0,
                        "%d *.snap entries after warm-up" % n)
        self.guard("setup-probes", self.step_setup)
        for name in STEP_NAMES[2:]:
            if name in self.selected:
                self.guard(name, getattr(self, "step_" + name.replace("-", "_")))
        self.log.result(self.corpus + "/incremental/no-fallback", not self.fallbacks,
                        "fallback in: %s" % ", ".join(self.fallbacks) if self.fallbacks else "")

    def guard(self, name, f):
        start = time.monotonic()
        try:
            f()
        except Exception as e:
            self.log.result(self.corpus + "/" + name, False, "gate error: %s" % e)
            self.log.log(traceback.format_exc())
        self.log.log("  step %s took %.1fs" % (name, time.monotonic() - start))

    def step_cold(self):
        self.new_cache()
        got = self.check("cold", config=None)
        self.cold_secs = got.secs

    def nfile(self, ns):
        return self.t.ns_file[ns]

    def step_setup(self):
        t, s, n = self.t, self.side.s, self.t.n
        ops = [appended(s, self.nfile(n), """
(defn gate-ren [x] x)
(defn gate-del [x] x)
(defn gate-ar [x] x)
(defn gate-mac [] "s")
(defn gate-dep [x] x)
(defn gate-priv [x] x)
(defn gate-body [x] x)
(defn gate-ss [x y] x)
(defn gate-br [x] x)
(defmacro gate-def [& body] nil)
(defmacro gate-inl [& body] nil)
(defmacro gate-hooked [& body] nil)
""")]
        calls = """
(require '%(n)s)
(%(n)s/gate-ren 1)
(%(n)s/gate-del 1)
(%(n)s/gate-ar 1)
(inc (%(n)s/gate-mac))
(%(n)s/gate-dep 1)
(%(n)s/gate-priv 1)
(%(n)s/gate-ss 1 2)
(%(n)s/gate-br 1)
(%(n)s/gate-def gate-zz1)
gate-zz1
(%(n)s/gate-inl gate-zz2)
gate-zz2
(%(n)s/gate-hooked 1)
(%(n)s/gate-e10)
(%(n)s/gate-e20)
""" % {"n": n}
        for other in (t.n_ren, t.n_del, t.n_move):
            ops.append(appended(s, self.nfile(other), "\n(defn gate-fix [x] x)\n"))
            calls += "(require '%s)\n(%s/gate-fix 1 2)\n" % (other, other)
        calls += "(require 'gate.added)\n(gate.added/f 1 2)\n"
        ops.append(appended(s, t.m, calls))
        hooks = ":hooks {:analyze-call {%s/gate-hooked gate-hooks.probe/hooked}}" % n
        ops.append(("write", CI, corpus_small.ci_config(top=hooks)))
        ops.append(("write", HOOK, hook_source("v1")))
        edited = self.edit(ops)
        self.check("setup-probes", "other" if len(edited) == 0 else "any", edited, config=True)
        self.settle("setup-probes/settle")

    def step_body(self):
        f = self.nfile(self.t.n)
        e = self.edit([replaced(self.side.s, f, "(defn gate-body [x] x)",
                                "(defn gate-body [x] (let [gate-unused 1] x))")])
        self.check("body", "any", e)

    def many(self, step, count, extra):
        s, f = self.side.s, self.nfile(self.t.n)
        files = self.t.spread[:count - 1]
        ops = [appended(s, f, "(defn %s [] 1)\n" % extra)]
        ops += [appended(s, p, "\n(defn %s-%d [] (let [gate-unused 1] nil))\n" % (extra, i))
                for i, p in enumerate(files)]
        e = self.edit(ops)
        self.check(step, "other", e, note="%d files edited" % len(e))

    def step_edit10(self):
        self.many("edit10", 10, "gate-e10")

    def step_edit20(self):
        self.many("edit20", 20, "gate-e20")

    def real_edit(self, kind, edits):
        """edits(text, var) -> new text for the real var picked for this kind."""
        d = self.t.real.get(kind)
        if not d:
            self.log.log("%s: no real var candidate, probe only" % kind)
            return None
        text = read(self.side.s, d["filename"])
        return ("write", d["filename"], edits(text, d))

    def var_step(self, kind, old, new, real):
        f = self.nfile(self.t.n)
        ops = [replaced(self.side.s, f, old, new)]
        r = self.real_edit(kind, real) if real else None
        if r:
            if r[1] == f:  # same file as the probes: apply both
                r = ("write", f, r[2].replace(old, new, 1))
                ops = []
            ops.append(r)
        e = self.edit(ops)
        self.check(kind, "other", e)

    @staticmethod
    def insert_before_name(prefix):
        def f(text, d):
            i = offset(text, d["name-row"], d["name-col"])
            return text[:i] + prefix + text[i:]
        return f

    def step_rename(self):
        def real(text, d):
            i = offset(text, d["name-row"], d["name-end-col"])
            return text[:i] + "-gate-renamed" + text[i:]
        self.var_step("rename", "(defn gate-ren [", "(defn gate-ren2 [", real)

    def step_delete_var(self):
        def real(text, d):
            return text[:offset(text, d["row"], d["col"])] + text[offset(text, d["end-row"], d["end-col"]):]
        self.var_step("delete-var", "(defn gate-del [x] x)\n", "", real)

    def step_arity(self):
        def real(text, d):
            i = param_vector(text, offset(text, d["name-row"], d["name-end-col"]))
            if i is None:
                raise RuntimeError("no parameter vector for %s/%s" % (d["ns"], d["name"]))
            return text[:i + 1] + "gate-p " + text[i + 1:]
        self.var_step("arity", "(defn gate-ar [x]", "(defn gate-ar [x y]", real)

    def step_macro(self):
        self.var_step("macro", "(defn gate-mac []", "(defmacro gate-mac []", None)

    def step_deprecated(self):
        self.var_step("deprecated", "(defn gate-dep [", "(defn ^:deprecated gate-dep [",
                      self.insert_before_name("^:deprecated "))

    def step_private(self):
        self.var_step("private", "(defn gate-priv [", "(defn ^:private gate-priv [",
                      self.insert_before_name("^:private "))

    def step_ns_rename(self):
        ns = self.t.n_ren
        f = self.nfile(ns)
        text = read(self.side.s, f)
        new, k = re.subn(r"(\(ns\s+(?:\^\S+\s+)*)%s(?![\w.\-])" % re.escape(ns),
                         lambda m: m.group(1) + ns + "-gate-renamed", text, count=1)
        if not k:
            raise RuntimeError("ns form not found in " + f)
        e = self.edit([("write", f, new)])
        self.check("ns-rename", "other", e)

    def step_file_add(self):
        e = self.edit([("write", self.add_dir + "/added.clj", "(ns gate.added)\n\n(defn f [x] x)\n")])
        self.check("file-add", "other", e)

    def step_file_delete(self):
        e = self.edit([("delete", self.nfile(self.t.n_del))])
        self.check("file-delete", "other", e)

    def step_file_move(self):
        f = self.nfile(self.t.n_move)
        e = self.edit([("move", f, f[:-len(".clj")] + ".cljs")])
        self.check("file-move", "other", e)

    def step_undo(self):
        e = self.edit([replaced(self.side.s, self.nfile(self.t.n), "(defn gate-br [x]",
                                "(defn gate-br [x y]")])
        self.check("undo/change", "other", e)
        ops = self.history.pop()
        for tree in (self.side.s, self.side.k):
            apply_ops(tree, ops)
        self.log.log("undo: reverting %s" % sorted(op_paths(ops)))
        self.check("undo", "other", op_paths(ops))

    INL_OLD = "(defmacro gate-inl ["
    INL_NEW = "(defmacro ^{:clj-kondo/lint-as 'clojure.core/def} gate-inl ["

    def step_inline_add(self):
        f = self.nfile(self.t.n)
        e = self.edit([replaced(self.side.s, f, self.INL_OLD, self.INL_NEW)])
        self.check("inline-add", None, e, config=True)
        self.check("inline-add/next-run", "other", e, config=True)
        self.inline_added = True

    def step_inline_remove(self):
        if not getattr(self, "inline_added", False):
            self.step_inline_add()
        f = self.nfile(self.t.n)
        e = self.edit([replaced(self.side.s, f, self.INL_NEW, self.INL_OLD)])
        self.check("inline-remove", None, e, config=True)
        self.check("inline-remove/next-run", "other", e, config=True)
        self.inline_added = False

    def step_linter_level(self):
        e = self.edit([replaced(self.side.s, CI, ":invalid-arity {:level :warning}",
                                ":invalid-arity {:level :error}")])
        self.check("linter-level", "other", e, config=True)

    def step_lint_as(self):
        e = self.edit([replaced(self.side.s, CI, ";;GATE-TOP",
                                ":lint-as {%s/gate-def clojure.core/def}\n ;;GATE-TOP" % self.t.n)])
        self.check("lint-as", "other", e, config=True)

    def step_hook_edit(self):
        e = self.edit([("write", HOOK, hook_source("v2"))])
        self.check("hook-edit", "other", e, config=True)

    def step_same_size(self):
        f = self.nfile(self.t.n)
        self.settle("same-size/before")
        op = replaced(self.side.s, f, "(defn gate-ss [x y] x)", "(defn gate-ss [x  ] x)",
                      keep_mtime=True)
        before = os.stat(os.path.join(self.side.k, f))
        e = self.edit([op])
        after = os.stat(os.path.join(self.side.k, f))
        assert (before.st_size, before.st_mtime_ns) == (after.st_size, after.st_mtime_ns)
        self.check("same-size", "other", e)

    # ---- branches and worktrees ---------------------------------------------
    def commit(self, side, message):
        for tree in (side.s, side.k):
            # -f: the corpus may ignore files the gate adds under .clj-kondo
            git(tree, "add", "-A", "-f", "--", ".", ":(exclude).clj-kondo/.cache",
                ":(exclude).clj-kondo/inline-configs")
            git(tree, "commit", "-q", "--allow-empty", "-m", message)

    def make_branch(self):
        if self.branch_made:
            return
        self.commit(self.side, "gate state")
        for tree in (self.side.s, self.side.k):
            git(tree, "checkout", "-q", "-b", "gate-other")
        f = self.nfile(self.t.n)
        ops = [replaced(self.side.s, f, "(defn gate-br [x]", "(defn gate-br [x y]"),
               ("write", self.add_dir + "/branch_only.clj",
                "(ns gate.branch-only)\n\n(defn f [] (let [unused 1] nil))\n")]
        for tree in (self.side.s, self.side.k):
            apply_ops(tree, ops)
        self.commit(self.side, "gate other branch")
        self.branch_files = op_paths(ops)
        self.checkout("gate-main")
        self.branch_made = True

    def checkout(self, branch):
        for tree in (self.side.s, self.side.k):
            git(tree, "checkout", "-q", branch)
            set_old_mtimes(tree)

    def step_branch_switch(self):
        self.make_branch()
        self.settle("branch-switch/before")
        self.checkout("gate-other")
        self.check("branch-switch", "other", self.branch_files)
        self.checkout("gate-main")
        self.check("branch-switch/back", "other", self.branch_files)

    def make_worktree(self):
        if self.side2:
            return
        self.make_branch()
        trees = []
        for tree, label in ((self.side.s, "S2"), (self.side.k, "K2")):
            path = os.path.join(self.work, label)
            git(tree, "worktree", "add", "-q", path, "gate-other")
            set_old_mtimes(path)
            trees.append(path)
        self.side2 = Side(*trees)
        self.side2.prev = self.side.prev

    def step_worktree(self):
        self.make_worktree()
        self.check("worktree", "other", self.branch_files, config=None, side=self.side2)
        self.settle("worktree/settle", self.side2)
        e = self.edit([replaced(self.side2.s, self.nfile(self.t.n), "(defn gate-br [x y]",
                                "(defn gate-br [x]")], self.side2)
        self.check("worktree/edit", "other", e, side=self.side2)

    def both_at_once(self, step, sides, expects, edited, config):
        oracles = [self.tools.oracle(sd.s) for sd in sides]
        procs = [self.tools.start_inc(sd.k, self.cache) for sd in sides]
        gots = [p.wait() for p in procs]
        for i, (sd, o, g) in enumerate(zip(sides, oracles, gots)):
            name = "%s/%s/tree%d" % (self.corpus, step, i + 1)
            self.log.log("  tool %.2fs rc=%s; stderr: %s" % (g.secs, g.rc, g.err.strip()[-600:]))
            self.report(name, self.judge(name, sd, o, g, expects, edited[i], config, None), o, sd)

    def step_concurrent_cold(self):
        self.make_worktree()
        self.new_cache()
        self.both_at_once("concurrent-cold", [self.side, self.side2], None, [set(), set()], None)

    def step_concurrent_warm(self):
        self.make_worktree()
        self.settle("concurrent-warm/before1")
        self.settle("concurrent-warm/before2", self.side2)
        f = self.nfile(self.t.n)
        e1 = self.edit([appended(self.side.s, f, "(defn gate-cw1 [] (let [u 1] nil))\n")])
        e2 = self.edit([appended(self.side2.s, f, "(defn gate-cw2 [a] 1)\n"),
                        appended(self.side2.s, self.t.m, "(%s/gate-cw2)\n" % self.t.n)], self.side2)
        self.both_at_once("concurrent-warm", [self.side, self.side2], "any", [e1, e2], False)

    # ---- robustness ----------------------------------------------------------
    def bump(self, tag):
        """A small visible edit, so a damaged or half-written cache is not bypassed."""
        return self.edit([appended(self.side.s, self.nfile(self.t.n),
                                   "(defn gate-%s [] (let [gate-unused 1] nil))\n" % tag)])

    def kill_run(self, secs):
        p = self.tools.start_inc(self.side.k, self.cache)
        time.sleep(max(0.05, secs / 2))
        alive = p.p.poll() is None
        p.kill()
        p.wait()
        return "killed after %.2fs" % (secs / 2) if alive else "run had finished before the kill"

    def step_kill_cold(self):
        self.new_cache()
        note = self.kill_run(self.cold_secs)
        self.check("kill-cold", None, config=None, note=note)

    def step_kill_warm(self):
        self.settle("kill-warm/before")
        e = self.bump("kw")
        # at several points of the run; the first kill must hit a running process
        landed = []
        for delay in (0.03, 0.08, 0.15, 0.25, 0.35):
            p = self.tools.start_inc(self.side.k, self.cache)
            time.sleep(delay)
            alive = p.p.poll() is None
            p.kill()
            p.wait()
            if not alive:
                break
            landed.append("%.2fs" % delay)
        self.log.result(self.corpus + "/kill-warm/interrupted", bool(landed),
                        "killed after " + ", ".join(landed) if landed else "every run finished first")
        self.check("kill-warm", "any", e, config=None)

    def damage(self, step, how):
        self.settle(step + "/before")
        e = self.bump(step.replace("-", ""))
        files = snap_files(self.cache)[::2]
        for p in files:
            data = bytearray(read_bytes(p))
            if how == "truncate":
                data = data[:len(data) // 2]
            elif how == "bitflip" and data:
                data[len(data) // 2] ^= 0x10
            else:
                data = bytearray()
            os.chmod(p, 0o644)
            with open(p, "wb") as f:
                f.write(data)
        self.check(step, "any", e, config=None, note="%d cache entries damaged" % len(files))

    def step_truncated(self):
        self.damage("truncated", "truncate")

    def step_bitflip(self):
        self.damage("bitflip", "bitflip")

    def step_zero_length(self):
        self.damage("zero-length", "zero")

    def step_fail_level(self):
        self.check("fail-level", args=self.tools.args + ["--fail-level", "error"], config=None)

    def step_multi_path(self):
        base = self.tools.args
        i = base.index("--lint")
        args = base[:i] + ["--lint"] + [p for p in base[i:] if p != "--lint"]
        self.check("multi-path", args=args, config=None)
