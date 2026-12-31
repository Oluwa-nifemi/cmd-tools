#!/usr/bin/env python3
"""Acceptance gate for kondo-inc: compares it with a full run of stock clj-kondo.

Environment: KONDO_INC (tool under test, default <repo>/build/kondo-inc), STOCK
(stock binary; default: download and verify the release), GATE_TMP (scratch,
default <repo>/.cache/gate), GATE_LOG, GATE_ORACLE_MEMO (memoise oracle runs
across gate runs; off by default), METABASE_ORIGIN (a clone that has the pinned
metabase commit; default: fetched into GATE_TMP).
"""
import argparse
import os
import shutil
import subprocess
import sys
import time
import traceback

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.dont_write_bytecode = True

import corpus_metabase  # noqa: E402
import corpus_small  # noqa: E402
import lib  # noqa: E402
import random_edits  # noqa: E402
import speed  # noqa: E402
import steps  # noqa: E402

PARTS = ["small", "random", "large", "speed", "medium"]


def prepare_small(work):
    pristine = os.path.join(work, "pristine")
    corpus_small.write(pristine)
    subprocess.run(["git", "init", "-q", pristine], check=True)
    lib.git(pristine, "symbolic-ref", "HEAD", "refs/heads/gate-main")
    lib.git(pristine, "add", "-A", "-f")
    lib.git(pristine, "commit", "-q", "-m", "corpus")
    return pristine


def make_pair(pristine, work):
    s, k = os.path.join(work, "S"), os.path.join(work, "K")
    lib.make_clone(pristine, s)
    lib.make_clone(pristine, k)
    return steps.Side(s, k)


def run_steps(tools, corpus, pristine, work, selected):
    cache_file = None if corpus == "small" else steps.analysis_file(pristine, tools.args)
    targets = steps.Targets(tools.log, steps.analyse(tools.log, tools.stock, pristine, tools.args, cache_file))
    side = make_pair(pristine, work)
    steps.Steps(tools, corpus, side, work, targets, selected).run_all()


def run_metabase(tools, corpus, work, selected):
    pristine = corpus_metabase.prepare(tools)
    user_memo = tools.memo
    if not user_memo:
        # one full stock run per distinct state: remember them for this run only
        tools.memo = os.path.join(work, "oracle-memo")
        os.makedirs(tools.memo)
    tools.args = corpus_metabase.medium_args(pristine) if corpus == "medium" else lib.BASE_ARGS
    tools.missing_hooks.clear()
    before = tools.oracle_runs
    try:
        run_steps(tools, corpus, pristine, work, selected)
    finally:
        tools.memo, tools.args = user_memo, lib.BASE_ARGS
        tools.log.say("%s: %d full stock runs" % (corpus, tools.oracle_runs - before))
        tools.log.result(corpus + "/hooks-resolved", not tools.missing_hooks,
                         "missing: " + ", ".join(sorted(tools.missing_hooks)) if tools.missing_hooks else "")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--only", choices=PARTS, help="run one part (medium is only run this way)")
    ap.add_argument("--steps", help="comma separated; of: " + ",".join(steps.STEP_NAMES))
    ap.add_argument("--seed", type=int, default=20260415)
    ap.add_argument("--sequences", type=int, default=200)
    ap.add_argument("--replay", metavar="SEED:INDEX", help="replay one random case")
    ap.add_argument("--keep", action="store_true", help="keep the scratch trees")
    a = ap.parse_args()
    selected = a.steps.split(",") if a.steps else steps.STEP_NAMES
    unknown = sorted(set(selected) - set(steps.STEP_NAMES))
    if unknown:
        ap.error("unknown steps: %s" % ",".join(unknown))

    scratch = lib.scratch_dir()
    run_dir = os.path.join(scratch, "run-%d" % os.getpid())
    shutil.rmtree(run_dir, ignore_errors=True)
    os.makedirs(run_dir)
    log = lib.Log(os.environ.get("GATE_LOG") or os.path.join(scratch, "gate-%d.log" % os.getpid()))
    log.say("log: " + log.path)
    start = time.monotonic()
    stock = lib.find_stock(log)
    inc = os.path.abspath(os.environ.get("KONDO_INC") or os.path.join(lib.REPO, "build", "kondo-inc"))
    if not os.access(inc, os.X_OK):
        log.say("FAIL setup: tool under test %s is not an executable" % inc)
        return 1
    tools = lib.Tools(log, stock, inc)
    log.say("stock: %s\ntool: %s\noracle memo: %s" % (stock, inc, tools.memo or "off"))

    if a.replay:
        parts = ["random"]
    elif a.only:
        parts = [a.only]
    else:
        parts = ["small", "random", "large", "speed"]
    for part in parts:
        work = os.path.join(run_dir, part)
        os.makedirs(work)
        t0 = time.monotonic()
        try:
            if part == "small":
                run_steps(tools, "small", prepare_small(work), work, selected)
            elif part == "random":
                random_edits.run(tools, prepare_small(work), work, a.seed, a.sequences, a.replay,
                                 os.path.join(scratch, "failures"))
            elif part == "speed":
                speed.run(tools, corpus_metabase.prepare(tools), work)
            else:
                run_metabase(tools, part, work, selected)
        except Exception as e:
            log.result(part, False, "gate error: %s" % e)
            log.log(traceback.format_exc())
        log.say("-- %s took %.1fs" % (part, time.monotonic() - t0))

    failed = [n for n, ok in log.results if not ok]
    log.say("%d passed, %d failed, %.1fs; log: %s" %
            (len(log.results) - len(failed), len(failed), time.monotonic() - start, log.path))
    if not log.results:
        failed = ["nothing ran"]
    if not a.keep:
        shutil.rmtree(run_dir, ignore_errors=True)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
