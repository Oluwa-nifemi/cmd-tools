"""Seeded random edit sequences on the synthetic corpus, each compared with the oracle.

Sequences come in blocks of RESET. A block starts from the pristine corpus with an
empty tool cache; inside it the state accumulates. Sequence i draws from its own
generator seeded "SEED:i", so --replay SEED:INDEX re-runs the block up to INDEX."""
import collections
import os
import random
import re
import shutil
import traceback

import lib
import steps
from lib import BASE_ARGS

RESET = 25
CI = steps.CI
CODE = (".clj", ".cljc", ".cljs")
DEF = re.compile(r"\((defn-?|def|defmacro|defprotocol|defrecord)(\s+(?:\^(?::[\w\-/]+|\{[^}]*\})\s+)*)"
                 r"([^\s()\[\]{}\"^;']+)")
NS = re.compile(r"\(ns\s+(?:\^\S+\s+)*([^\s(){}\"]+)")
LINTERS = ["deprecated-var", "private-call", "invalid-arity", "unresolved-var", "refer-all",
           "unused-namespace", "redefined-var", "deprecated-namespace", "type-mismatch",
           "unused-referred-var", "unresolved-namespace", "unused-binding", "unused-private-var",
           "unused-import", "missing-protocol-method", "namespace-name-mismatch",
           "redundant-ignore"]
VALUES = ['"s"', "1", ":k", "nil", "[]", "{}", "true", "#{}", "'sym"]


def top_forms(text):
    """(start, end) of the top-level lists."""
    out, depth, start, i, n = [], 0, None, 0, len(text)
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
        elif c in "([{":
            if depth == 0 and c == "(":
                start = i
            depth += 1
        elif c in ")]}":
            depth = max(0, depth - 1)
            if depth == 0 and c == ")" and start is not None:
                out.append((start, i + 1))
                start = None
        i += 1
    return out


class Tree:
    def __init__(self, root):
        self.root = root
        self.files = {p: steps.read(root, p) for p in lib.walk(root)
                      if p.endswith(CODE) and not p.startswith(".clj-kondo")}

    def ns(self, path):
        m = NS.search(self.files[path])
        return m.group(1) if m else None

    def defs(self, kinds=None):
        """Top-level def forms: dicts with path, kind, name, offsets."""
        out = []
        for p, text in self.files.items():
            for a, b in top_forms(text):
                m = DEF.match(text, a, b)
                if m and (not kinds or m.group(1) in kinds):
                    out.append({"path": p, "kind": m.group(1), "name": m.group(3), "start": a,
                                "end": b, "name_at": m.start(3), "meta_at": m.start(2),
                                "ns": self.ns(p) or "user"})
        return out


def splice(text, a, b, new):
    return text[:a] + new + text[b:]


def write(path, text):
    return ("write", path, text)


def append(tree, path, s):
    t = tree.files[path]
    return write(path, t + ("" if t.endswith("\n") else "\n") + s + "\n")


class Mutator:
    def __init__(self):
        self.counter = 0
        self.history = []

    def fresh(self, base="g"):
        self.counter += 1
        return "%s%d" % (base, self.counter)

    def pick(self, rng, seq):
        return rng.choice(seq) if seq else None

    def pick_def(self, rng, tree, kinds=("defn", "defn-", "defmacro", "def")):
        return self.pick(rng, tree.defs(kinds))

    def pick_file(self, rng, tree):
        return self.pick(rng, sorted(tree.files))

    # every mutation returns (description, ops) or None when not applicable
    def add_unused(self, rng, tree):
        p = self.pick_file(rng, tree)
        name = self.fresh()
        return "append fn with unused binding to " + p, [
            append(tree, p, "(defn %s [] (let [u 1] nil))" % name)]

    def add_call(self, rng, tree):
        d, p = self.pick_def(rng, tree), self.pick_file(rng, tree)
        args = " ".join(rng.choice(VALUES) for _ in range(rng.randrange(4)))
        req = "(require '%s)\n" % d["ns"] if d["ns"] != "user" and rng.random() < 0.85 else ""
        sym = d["name"] if d["ns"] == "user" else d["ns"] + "/" + d["name"]
        return "call %s with [%s] in %s" % (sym, args, p), [append(tree, p, "%s(%s %s)" % (req, sym, args))]

    def type_use(self, rng, tree):
        d, p = self.pick_def(rng, tree, ("defn", "defn-")), self.pick_file(rng, tree)
        f = rng.choice(["inc", "name", "count", "keys", "dec", "assoc"])
        extra = " :a 1" if f == "assoc" else ""
        return "pass result of %s/%s to %s in %s" % (d["ns"], d["name"], f, p), [
            append(tree, p, "(require '%s)\n(defn %s [] (%s (%s/%s 1)%s))" %
                   (d["ns"], self.fresh(), f, d["ns"], d["name"], extra))]

    def params(self, rng, tree):
        d = self.pick_def(rng, tree, ("defn", "defn-", "defmacro"))
        if not d:
            return None
        text = tree.files[d["path"]]
        i = steps.param_vector(text, d["name_at"] + len(d["name"]))
        if i is None or i > d["end"]:
            return None
        return d, text, i

    def add_param(self, rng, tree):
        x = self.params(rng, tree)
        if x:
            d, text, i = x
            return "add a parameter to %s/%s" % (d["ns"], d["name"]), [
                write(d["path"], splice(text, i + 1, i + 1, self.fresh("p") + " "))]

    def drop_param(self, rng, tree):
        x = self.params(rng, tree)
        if x:
            d, text, i = x
            m = re.compile(r"\[([\w\-]+)[ ]*").match(text, i)
            if m:
                return "drop the first parameter of %s/%s" % (d["ns"], d["name"]), [
                    write(d["path"], splice(text, i + 1, m.end(), ""))]

    def return_type(self, rng, tree):
        d = self.pick_def(rng, tree, ("defn", "defn-"))
        v = rng.choice(VALUES)
        other = self.pick_def(rng, tree, ("defn",))
        if other and other["ns"] == d["ns"] and rng.random() < 0.3:
            v = "(%s 1)" % other["name"]
        text = tree.files[d["path"]]
        return "make %s/%s return %s" % (d["ns"], d["name"], v), [
            write(d["path"], splice(text, d["end"] - 1, d["end"] - 1, " " + v))]

    def rename_def(self, rng, tree):
        d = self.pick_def(rng, tree)
        text = tree.files[d["path"]]
        e = d["name_at"] + len(d["name"])
        return "rename %s/%s" % (d["ns"], d["name"]), [
            write(d["path"], splice(text, e, e, "-" + self.fresh("r")))]

    def delete_form(self, rng, tree):
        forms = [(p, a, b) for p, t in sorted(tree.files.items()) for a, b in top_forms(t)
                 if not re.match(r"\((ns|in-ns)[\s)]", t[a:b])]
        p, a, b = rng.choice(forms)
        t = tree.files[p]
        return "delete %r from %s" % (t[a:b][:40], p), [write(p, splice(t, a, b, ""))]

    def toggle_meta(self, rng, tree, meta, kinds=("defn", "defmacro", "def")):
        d = self.pick_def(rng, tree, kinds)
        if not d:
            return None
        text = tree.files[d["path"]]
        cur = text[d["meta_at"]:d["name_at"]]
        if meta in cur:
            new, verb = cur.replace(meta + " ", "", 1), "remove"
        else:
            new, verb = cur + meta + " ", "add"
        return "%s %s on %s/%s" % (verb, meta, d["ns"], d["name"]), [
            write(d["path"], splice(text, d["meta_at"], d["name_at"], new))]

    def private(self, rng, tree):
        return self.toggle_meta(rng, tree, "^:private")

    def deprecated(self, rng, tree):
        return self.toggle_meta(rng, tree, "^:deprecated")

    def inline_meta(self, rng, tree):
        meta = rng.choice(["^{:clj-kondo/lint-as 'clojure.core/def}",
                           "^{:clj-kondo/lint-as 'clojure.core/declare}",
                           "^{:clj-kondo/config '{:linters {:unresolved-symbol {:level :off}}}}",
                           "^{:clj-kondo/config '{:linters {:invalid-arity {:level :off}}}}",
                           "^{:clj-kondo/ignore [:invalid-arity]}"])
        present = [d for d in tree.defs(("defn", "defmacro"))
                   if ":clj-kondo/" in tree.files[d["path"]][d["meta_at"]:d["name_at"]]]
        if present and rng.random() < 0.4:
            d = rng.choice(present)
            text = tree.files[d["path"]]
            return "remove inline config of %s/%s" % (d["ns"], d["name"]), [
                write(d["path"], splice(text, d["meta_at"], d["name_at"], " "))]
        return self.toggle_meta(rng, tree, meta, ("defmacro", "defn"))

    def toggle_macro(self, rng, tree):
        d = self.pick_def(rng, tree, ("defn", "defmacro"))
        new = "defmacro" if d["kind"] == "defn" else "defn"
        text = tree.files[d["path"]]
        a = d["start"] + 1
        return "turn %s/%s into %s" % (d["ns"], d["name"], new), [
            write(d["path"], splice(text, a, a + len(d["kind"]), new))]

    def add_file(self, rng, tree):
        d = self.pick_def(rng, tree)
        n = self.fresh("n")
        root = rng.choice(["src", "src", "test"])
        ext = rng.choice([".clj", ".clj", ".cljc", ".cljs"])
        refer = rng.choice([":as o", ":refer :all", ":refer [%s]" % d["name"]])
        sym = d["name"] if "refer" in refer else "o/" + d["name"]
        req = "\n  (:require [%s %s])" % (d["ns"], refer) if d["ns"] != "user" else ""
        path = "%s/gen/%s%s" % (root, n, ext)
        return "add %s requiring %s %s" % (path, d["ns"], refer), [write(
            path, "(ns gen.%s%s)\n\n(defn f [x] (%s x))\n\n(defn g [] \"%s\")\n" % (n, req, sym, n))]

    def delete_file(self, rng, tree):
        if len(tree.files) < 25:
            return None
        p = self.pick_file(rng, tree)
        return "delete " + p, [("delete", p)]

    def move_file(self, rng, tree):
        p = self.pick_file(rng, tree)
        base, ext = os.path.splitext(p)
        root = "resources/migrations" if p.startswith("resources/") else p.split("/")[0]
        if rng.random() < 0.5:
            new = "%s/%s/%s%s" % (root, self.fresh("d"), os.path.basename(base), ext)
        else:
            new = base + rng.choice([e for e in CODE if e != ext])
        if new in tree.files:
            return None
        return "move %s to %s" % (p, new), [("move", p, new)]

    def rename_ns(self, rng, tree):
        files = [p for p in sorted(tree.files) if tree.ns(p)]
        p = rng.choice(files)
        t = tree.files[p]
        m = NS.search(t)
        new = m.group(1) + "-" + self.fresh("ns")
        return "rename namespace %s in %s" % (m.group(1), p), [write(p, splice(t, m.start(1), m.end(1), new))]

    def undo(self, rng, tree):
        if not self.history:
            return None
        ops = self.history.pop()
        return "undo the previous edit (%s)" % ", ".join(sorted(lib.op_paths(ops))), ops

    def movable(self, text):
        return [(a, b) for a, b in top_forms(text)
                if not re.match(r"\((ns|in-ns|require)[\s)]", text[a:b])]

    def merge(self, rng, tree):
        files = [p for p in sorted(tree.files) if tree.ns(p) and "(in-ns" not in tree.files[p]]
        a = rng.choice(files)
        others = [p for p in files if p != a and os.path.splitext(p)[1] == os.path.splitext(a)[1]]
        if not others or len(tree.files) < 25:
            return None
        b = rng.choice(others)
        tb = tree.files[b]
        body = "\n".join(tb[i:j] for i, j in self.movable(tb))
        return "merge %s into %s" % (b, a), [append(tree, a, body), ("delete", b)]

    def split(self, rng, tree):
        files = [p for p in sorted(tree.files) if tree.ns(p) and len(self.movable(tree.files[p])) >= 2
                 and "(in-ns" not in tree.files[p]]
        p = self.pick(rng, files)
        if not p:
            return None
        t, ns = tree.files[p], tree.ns(p)
        forms = self.movable(t)
        moved = forms[len(forms) // 2:]
        tag = self.fresh("s")
        base, ext = os.path.splitext(p)
        body = "\n\n".join(t[i:j] for i, j in moved)
        for i, j in reversed(moved):
            t = splice(t, i, j, "")
        m = NS.search(t)
        end = next(b for a, b in top_forms(t) if a == m.start())
        t = splice(t, end, end, "\n(require '[%s-%s :refer :all])" % (ns, tag))
        return "split %s" % p, [write(p, t), write("%s_%s%s" % (base, tag, ext),
                                                   "(ns %s-%s)\n\n%s\n" % (ns, tag, body))]

    def move_def(self, rng, tree):
        d = self.pick_def(rng, tree)
        dst = self.pick_file(rng, tree)
        if dst == d["path"]:
            return None
        src = tree.files[d["path"]]
        return "move %s/%s to %s" % (d["ns"], d["name"], dst), [
            write(d["path"], splice(src, d["start"], d["end"], "")),
            append(tree, dst, src[d["start"]:d["end"]])]

    def ignore(self, rng, tree):
        mark = "#_:clj-kondo/ignore\n"
        have = [p for p in sorted(tree.files) if mark in tree.files[p]]
        if have and rng.random() < 0.35:
            p = rng.choice(have)
            return "remove an ignore in " + p, [write(p, tree.files[p].replace(mark, "", 1))]
        p = self.pick_file(rng, tree)
        forms = top_forms(tree.files[p])
        if forms:
            a, _ = rng.choice(forms)
            return "add an ignore in " + p, [write(p, splice(tree.files[p], a, a, mark))]

    def syntax_error(self, rng, tree):
        mark = "\n(oops\n"
        have = [p for p in sorted(tree.files) if tree.files[p].endswith(mark)]
        if have and rng.random() < 0.6:
            p = rng.choice(have)
            return "fix the syntax error in " + p, [write(p, tree.files[p][:-len(mark)])]
        p = self.pick_file(rng, tree)
        return "add a syntax error to " + p, [write(p, tree.files[p] + mark)]

    def refer_all(self, rng, tree):
        d, p = self.pick_def(rng, tree), self.pick_file(rng, tree)
        if d["ns"] == "user":
            return None
        form = rng.choice(["(require '[%s :refer :all])", "(use '%s)", "(require '[%s :refer [" +
                           d["name"] + "]])"]) % d["ns"]
        return "add %s and a use of %s to %s" % (form, d["name"], p), [
            append(tree, p, "%s\n(%s 1)" % (form, d["name"]))]

    def protocol(self, rng, tree):
        protos = tree.defs(("defprotocol",))
        d = self.pick(rng, protos)
        if not d:
            return None
        t = tree.files[d["path"]]
        if rng.random() < 0.6:
            m = self.fresh("m")
            return "add method %s to protocol %s" % (m, d["name"]), [
                write(d["path"], splice(t, d["end"] - 1, d["end"] - 1, "\n  (%s [this x])" % m))]
        methods = list(re.finditer(r"\n\s*\([\w\-]+ \[[^\]]*\]\)", t[d["start"]:d["end"]]))
        if methods:
            x = rng.choice(methods)
            return "remove a method from protocol " + d["name"], [
                write(d["path"], splice(t, d["start"] + x.start(), d["start"] + x.end(), ""))]

    def ns_meta(self, rng, tree):
        attr = rng.choice([" {:clj-kondo/config {:linters {:unused-binding {:level :off}}}}",
                           " {:clj-kondo/config {:linters {:invalid-arity {:level :off}}}}",
                           " {:deprecated \"2\"}"])
        p = rng.choice([p for p in sorted(tree.files) if tree.ns(p)])
        t = tree.files[p]
        if attr in t:
            return "remove ns metadata from " + p, [write(p, t.replace(attr, "", 1))]
        m = NS.search(t)
        return "add ns metadata%s to %s" % (attr, p), [write(p, splice(t, m.end(1), m.end(1), attr))]

    def same_size(self, rng, tree):
        """Same length, same mtime."""
        found = [(p, m) for p, t in sorted(tree.files.items())
                 for m in re.finditer(r"\[([a-z]) ([a-z])\]|(?<=[ (\[])\d(?=[ )\]])", t)]
        if not found:
            return None
        p, m = rng.choice(found)
        t = tree.files[p]
        old = m.group(0)
        new = "[%s  ]" % m.group(1) if old.startswith("[") else str((int(old) + 1) % 10)
        return "same-size edit %r -> %r in %s, mtime kept" % (old, new, p), [
            ("write-keep-mtime", p, splice(t, m.start(), m.end(), new))]

    # ---- configuration -------------------------------------------------------
    def linter_level(self, rng, tree):
        ci = steps.read(tree.root, CI)
        name, level = rng.choice(LINTERS), rng.choice(["off", "info", "warning", "error"])
        ci, n = re.subn(r"(:%s \{:level :)\w+" % name, lambda m: m.group(1) + level, ci)
        return "set %s to %s" % (name, level), [write(CI, ci)]

    def config_entry(self, rng, tree, key, value):
        """Replace or drop the line of ci-config that holds `key`."""
        ci = steps.read(tree.root, CI)
        had = re.search(r"^ %s .*\n" % key, ci, re.M)
        ci = re.sub(r"^ %s .*\n" % key, "", ci, flags=re.M)
        if had and rng.random() < 0.4:
            return "remove %s from ci-config" % key, [write(CI, ci)]
        ci = ci.replace(" ;;GATE-TOP", " %s %s\n ;;GATE-TOP" % (key, value))
        return "set %s %s in ci-config" % (key, value), [write(CI, ci)]

    def lint_as(self, rng, tree):
        d = self.pick_def(rng, tree, ("defn", "defmacro"))
        target = rng.choice(["def", "defn", "declare", "let", "fn"])
        return self.config_entry(rng, tree, ":lint-as", "{%s/%s clojure.core/%s}" % (d["ns"], d["name"], target))

    def hooks(self, rng, tree):
        d = self.pick_def(rng, tree, ("defn", "defmacro"))
        hook = rng.choice(["gate-hooks.probe/hooked", "hooks.route/with-thing", "hooks.route/defroute"])
        return self.config_entry(rng, tree, ":hooks", "{:analyze-call {%s/%s %s}}" % (d["ns"], d["name"], hook))

    def exclude(self, rng, tree):
        pat = rng.choice(["_test", "src/app/r", "dup_"])
        if rng.random() < 0.5:  # not linted at all, or linted but not reported
            return self.config_entry(rng, tree, ":exclude-files", '"%s"' % pat)
        value = rng.choice([':exclude-files ["%s"]' % pat, ':include-files ["%s"]' % pat,
                            ":linter-name true", ":langs true", ":show-rule-name-in-message true"])
        return self.config_entry(rng, tree, ":output", "{:progress true %s}" % value)

    def config_in_ns(self, rng, tree):
        ns = rng.choice([tree.ns(p) for p in sorted(tree.files) if tree.ns(p)])
        linter = rng.choice(LINTERS)
        return self.config_entry(rng, tree, ":config-in-ns", "{%s {:linters {:%s {:level :off}}}}" % (ns, linter))

    def hook_code(self, rng, tree):
        which = rng.choice(["message", "util", "macro", "probe"])
        if which == "probe":
            v = self.fresh("v")
            return "edit the probe hook", [write(steps.HOOK, steps.hook_source(v))]
        if which == "message":
            p = ".clj-kondo/hooks/route.clj"
            t = steps.read(tree.root, p)
            v = self.fresh("v")
            return "edit a message in hooks.route", [write(p, re.sub(
                r'"route path should be[^"]*"', '"route path should be a string %s"' % v, t))]
        if which == "util":
            p = ".clj-kondo/hooks/util.clj"
            t = steps.read(tree.root, p)
            if "(str msg" in t:
                new = re.sub(r':message \(str msg "[^"]*"\)', ":message msg", t)
            else:
                new = t.replace(":message msg", ':message (str msg " %s")' % self.fresh("v"))
            return "edit hooks.util (required by hooks.route)", [write(p, new)]
        p = ".clj-kondo/hooks/macro.clj"
        t = steps.read(tree.root, p)
        a, b = "(list 'if test else then)", "(list 'if test else)"
        return "edit the macroexpand hook", [write(p, t.replace(a, b) if a in t else t.replace(b, a))]

    # kind: weight
    KINDS = {"add_unused": 2, "add_call": 6, "type_use": 4, "add_param": 4, "drop_param": 3,
             "return_type": 5, "rename_def": 4, "delete_form": 3, "private": 3, "deprecated": 3,
             "inline_meta": 4, "toggle_macro": 3, "add_file": 3, "delete_file": 2, "move_file": 3,
             "rename_ns": 2, "undo": 4, "merge": 1, "split": 2, "move_def": 2, "ignore": 3,
             "syntax_error": 2, "refer_all": 3, "protocol": 2, "ns_meta": 2, "same_size": 3,
             "linter_level": 3, "lint_as": 2, "hooks": 2, "exclude": 1, "config_in_ns": 2,
             "hook_code": 3}

    def mutate(self, rng, side):
        """One edit applied to both trees; returns (kind, description, ops)."""
        names, weights = zip(*self.KINDS.items())
        while True:
            kind = rng.choices(names, weights)[0]
            tree = Tree(side.s)
            x = getattr(self, kind)(rng, tree)
            if not x:
                continue
            desc, ops = x
            if kind != "undo":
                undo = []
                for op in reversed(ops):
                    if op[0] == "move":
                        undo.append(("move", op[2], op[1]))
                    elif os.path.exists(os.path.join(side.s, op[1])):
                        undo.append(("write", op[1], steps.read(side.s, op[1])))
                    else:
                        undo.append(("delete", op[1]))
                self.history.append(undo)
            for t in (side.s, side.k):
                lib.apply_ops(t, ops)
            return kind, desc, ops


class Block:
    def __init__(self, tools, pristine, work, start):
        d = os.path.join(work, "block-%d" % start)
        os.makedirs(d)
        s, k = os.path.join(d, "S"), os.path.join(d, "K")
        lib.make_clone(pristine, s)
        lib.make_clone(pristine, k)
        self.dir, self.side, self.tools = d, steps.Side(s, k), tools
        self.cache = os.path.join(d, "tool-cache")
        self.mut = Mutator()
        self.case_log = []
        # warm up: inline-configs settle
        for _ in range(3):
            self.run()

    def run(self):
        oracle = self.tools.oracle(self.side.s)
        got = self.tools.run_inc(self.side.k, self.cache)
        return oracle, got

    def resync(self):
        """After a failure: make K equal to S again and drop the tool cache."""
        shutil.rmtree(self.side.k)
        shutil.copytree(self.side.s, self.side.k, symlinks=True)
        shutil.rmtree(self.cache, ignore_errors=True)


def save(block, dest, lines):
    shutil.rmtree(dest, ignore_errors=True)
    os.makedirs(dest)
    for name, path in (("S", block.side.s), ("K", block.side.k), ("tool-cache", block.cache)):
        if os.path.isdir(path):
            shutil.copytree(path, os.path.join(dest, name), symlinks=True)
    with open(os.path.join(dest, "case.txt"), "w") as f:
        f.write("\n".join(lines) + "\n")


def run(tools, pristine, work, seed, count, replay, failures):
    log = tools.log
    if replay:
        seed, last = (int(x) for x in replay.split(":"))
        first, count = last - last % RESET, last + 1
    else:
        first = 0
    kinds = collections.Counter()
    changed = fallbacks = 0
    block = None
    for i in range(first, count):
        name = "random/%d:%d" % (seed, i)
        try:
            if i % RESET == 0 or block is None:
                block = Block(tools, pristine, work, i)
            rng = random.Random("%d:%d" % (seed, i))
            edits = []
            config = False
            for _ in range(rng.randint(1, 5)):
                kind, desc, ops = block.mut.mutate(rng, block.side)
                kinds[kind] += 1
                edits.append(desc)
                log.log("  %s edit: %s" % (name, desc))
                if any(p.startswith(".clj-kondo") or ":clj-kondo/" in str(ops) for p in lib.op_paths(ops)):
                    config = True
            block.case_log.append("%s: %s" % (name, "; ".join(edits)))
            before = block.side.prev
            oracle, got = block.run()
            block.side.prev = oracle
            if before and before.findings != oracle.findings:
                changed += 1
            problems = lib.compare(oracle, got, block.side.s, block.side.k)
            if replay and i == count - 1:
                log.say("replayed case, edits: " + "; ".join(edits))
                log.say("trees kept in %s (use --keep)" % block.dir)
                for p in problems:
                    log.say("    " + p)
            if got.fallback_lines():
                fallbacks += 1
                log.result(name + "/incremental", False, "fell back: " + got.fallback_lines()[0])
            if problems:
                dest = os.path.join(failures, "%d-%d" % (seed, i))
                save(block, dest, ["replay: gate.sh --replay %d:%d" % (seed, i),
                                   "edits of the failing sequence: " + "; ".join(edits), "",
                                   "all sequences since the last reset:"] + block.case_log + [""] + problems)
                log.result(name, False, "%s; edits: %s; saved %s" % (problems[0], "; ".join(edits), dest))
                for p in problems:
                    log.log("    " + p)
                block.resync()
            else:
                log.result(name, True, "%d edits, %d findings" % (len(edits), len(oracle.findings)))
        except Exception as e:
            log.result(name, False, "gate error: %s" % e)
            log.log(traceback.format_exc())
            block = None
    log.say("random: %d sequences, oracle findings changed in %d, edits by kind: %s" %
            (count - first, changed, dict(sorted(kinds.items()))))
    log.result("random/incremental/no-fallback", fallbacks == 0,
               "%d fallbacks" % fallbacks if fallbacks else "")
