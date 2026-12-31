"""Speed limits on the whole of metabase. Wall time of the whole process."""
import collections
import os
import shutil
import tempfile

import lib
import steps

REPEATS = 3
REFERENCE = 26.0  # stock median in seconds on the machine the limits were set on


def median(values):
    return sorted(values)[len(values) // 2]


class Speed:
    def __init__(self, tools, pristine, work):
        self.tools, self.log, self.work = tools, tools.log, work
        self.pristine = pristine
        self.s, self.k = os.path.join(work, "S"), os.path.join(work, "K")
        lib.make_clone(pristine, self.s)
        lib.make_clone(pristine, self.k)
        self.cache = os.path.join(work, "tool-cache")
        self.tag = 0

    def stock_run(self, tree):
        cache = tempfile.mkdtemp(prefix="speed-cache-")
        try:
            r = lib.run([self.tools.stock] + self.tools.args + ["--cache-dir", cache], tree)
        finally:
            shutil.rmtree(cache, ignore_errors=True)
        if r.summary is None:
            raise RuntimeError("stock failed: " + r.err[-1000:])
        return r

    def tool(self, label, tree=None, cache=None):
        r = self.tools.run_inc(tree or self.k, cache or self.cache)
        note = r.fallback_lines()
        self.log.say("  %s: %.3fs, exit %s, %d findings%s" %
                     (label, r.secs, r.rc, len(r.findings), ", " + note[0] if note else ""))
        if note:
            self.log.result("speed/%s/no-fallback" % label, False, note[0])
        return r

    def limit(self, name, times, limit, problems):
        m = median(times)
        ok = m <= limit and not problems
        self.log.result("speed/" + name, ok, "median %.3fs, limit %.2fs, runs %s%s" %
                        (m, limit, " ".join("%.3f" % t for t in times),
                         "; " + problems[0] if problems else ""))

    def unused_edit(self, trees, files):
        """Appends an unused binding to each file; returns (file, variable) pairs."""
        names = []
        for f in files:
            self.tag += 1
            name = "gate-unused%d" % self.tag
            text = steps.read(trees[0], f)
            for t in trees:
                lib.apply_ops(t, [("write", f, text + "\n(defn gate-speed%d [] (let [%s 1] nil))\n" %
                                   (self.tag, name))])
            names.append((f, name))
        return names

    def additive(self, got, before, names):
        """A leaf edit only adds findings, and only in the edited files."""
        files = {f for f, _ in names}
        problems = []
        missing = [n for f, n in names
                   if not any(l.startswith(f + ":") and l.endswith("unused binding " + n)
                              for l in got.findings)]
        if missing:
            problems.append("new findings missing: %s" % ", ".join(missing))
        old, new = collections.Counter(before), collections.Counter(got.findings)
        lost = old - new
        foreign = [l for l in (new - old) if l.split(":", 1)[0] not in files]
        if lost or foreign:
            problems.append("findings of unedited code changed: %d lost, %d new elsewhere" %
                            (sum(lost.values()), len(foreign)))
        return problems

    def run(self):
        log = self.log
        runs = []
        for i in range(REPEATS):
            runs.append(self.stock_run(self.s))
            log.say("  stock cold %d: %.3fs" % (i + 1, runs[-1].secs))
        # run 1 saw no inline-configs yet, later runs did: both are used as oracles
        first, oracle = runs[0], runs[-1]
        stock = [r.secs for r in runs]
        base = median(stock)
        cores = os.cpu_count() or 1
        scale = max(1.0, base / REFERENCE) if cores <= 4 else 1.0
        log.say("speed: %d cores, stock median %.2fs; limit scale = %s = %.2f" %
                (cores, base, "max(1, %.2f/%.0f)" % (base, REFERENCE) if cores <= 4 else "1 (> 4 cores)", scale))
        times, problems = [], []
        for i in range(REPEATS):
            # the same tree state as a first stock run: no inline-configs yet
            shutil.rmtree(os.path.join(self.k, lib.INLINE), ignore_errors=True)
            cache = os.path.join(self.work, "cold-cache-%d" % i)
            r = self.tool("tool cold %d" % (i + 1), cache=cache)
            times.append(r.secs)
            if (r.findings, r.summary, r.rc) != (first.findings, first.summary, first.rc):
                problems.append("cold result differs from stock")
        self.limit("cold (<= 1.15 x stock median)", times, 1.15 * base, problems)

        last = None
        for i in range(6):
            r = self.tool("warm-up %d" % (i + 1))
            if last is not None and r.findings == last and i >= 2:
                break
            last = r.findings
        problems = []
        if (r.findings, r.summary, r.rc) != (oracle.findings, oracle.summary, oracle.rc):
            problems.append("warm result differs from stock")
        times = []
        for i in range(REPEATS):
            x = self.tool("no change %d" % (i + 1))
            times.append(x.secs)
            if x.findings != r.findings:
                problems.append("no-change output differs")
        self.limit("no-change", times, 0.3 * scale, problems)

        leaves, wide = self.pick()
        current = r.findings
        for count, label in ((1, "1-leaf-file"), (10, "10-leaf-files")):
            times, problems = [], []
            for i in range(REPEATS):
                files = [leaves.pop(0) for _ in range(count)]
                names = self.unused_edit([self.k, self.s], files)
                x = self.tool("%s %d" % (label, i + 1))
                times.append(x.secs)
                problems += self.additive(x, current, names)
                current = x.findings
            self.limit(label, times, 1.0 * scale, problems)

        lib.git(self.k, "add", "-A")
        lib.git(self.k, "commit", "-q", "-m", "speed state")
        times, problems = [], []
        for i in range(REPEATS):
            path = os.path.join(self.work, "wt%d" % i)
            lib.git(self.k, "worktree", "add", "-q", "--detach", path, "HEAD")
            files = [leaves.pop(0) for _ in range(10)]
            names = self.unused_edit([path], files)
            x = self.tool("new worktree %d" % (i + 1), tree=path)
            times.append(x.secs)
            problems += self.additive(x, current, names)
        self.limit("new-worktree-10-files", times, 1.5 * scale, problems)

        self.wide(wide, current)
        # one stock run shows that all the timed edits above ended in the right place
        o, g = self.stock_run(self.s), self.tool("final check")
        same = (o.findings, o.summary, o.rc) == (g.findings, g.summary, g.rc)
        log.result("speed/final-parity", same, "%d findings" % len(o.findings))

    def pick(self):
        """Leaf files (their namespace is required by no other file) and the most
        widely used var."""
        key = steps.analysis_file(self.pristine, self.tools.args)
        a = steps.analyse(self.log, self.tools.stock, self.pristine, self.tools.args, key)["analysis"]
        files, used, usage = {}, set(), {}
        for d in a["namespace-definitions"]:
            files.setdefault(d["name"], set()).add(d["filename"])
        for u in a["namespace-usages"]:
            if u["filename"] not in files.get(u["to"], ()):
                used.add(u["to"])
        leaves = sorted(next(iter(f)) for n, f in files.items()
                        if len(f) == 1 and n not in used and n != "user"
                        and next(iter(f)).startswith("src/") and next(iter(f)).endswith(".clj"))
        if len(leaves) < 70:  # test namespaces are leaves too
            leaves += sorted(next(iter(f)) for n, f in files.items()
                             if len(f) == 1 and n not in used
                             and next(iter(f)).startswith("test/") and next(iter(f)).endswith(".clj"))
        step = max(1, len(leaves) // 80)
        leaves = leaves[::step] + [l for i, l in enumerate(leaves) if i % step]
        for u in a["var-usages"]:
            usage.setdefault((u["to"], u["name"]), set()).add(u["filename"])
        defs = [d for d in a["var-definitions"]
                if d.get("defined-by") == "clojure.core/defn" and len(d.get("fixed-arities") or []) == 1
                and not d.get("varargs-min-arity") and d["filename"].startswith("src/")
                and d["filename"].endswith((".clj", ".cljc"))]
        wide = max(defs, key=lambda d: (len(usage.get((d["ns"], d["name"]), ())), d["ns"], d["name"]))
        wide["users"] = len(usage.get((wide["ns"], wide["name"]), ()))
        return leaves, wide

    def wide(self, d, before):
        self.log.say("speed: wide edit changes the arity of %s/%s, used in %d files" %
                     (d["ns"], d["name"], d["users"]))
        times, changed = [], True
        for i in range(REPEATS):
            text = steps.read(self.k, d["filename"])
            at = steps.offset(text, d["name-row"], d["name-end-col"])
            at = steps.param_vector(text, at)
            new = text[:at + 1] + "gate-p%d " % i + text[at + 1:]
            for t in (self.k, self.s):
                lib.apply_ops(t, [("write", d["filename"], new)])
            x = self.tool("wide edit %d" % (i + 1))
            times.append(x.secs)
            changed = changed and x.findings != before
        self.log.result("speed/wide-edit (recorded, no limit)", changed, "median %.3fs, runs %s%s" %
                        (median(times), " ".join("%.3f" % t for t in times),
                         "" if changed else "; the edit changed no finding"))


def run(tools, pristine, work):
    Speed(tools, pristine, work).run()
