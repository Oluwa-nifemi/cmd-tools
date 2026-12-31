---
name: repl-tools
description: 'Evaluate Clojure code and run Clojure tests through a project-scoped nREPL using runrepl, runtests, startrepl, killrepl and repls. Use whenever the task involves a Clojure/Leiningen project REPL: evaluating forms, reloading namespaces, running clojure.test tests, starting or stopping the dev system ((go), (user/stop)), a stuck or stale or out-of-memory REPL, REPL memory use, or Postgres "connection slots" errors from dev systems. Make sure to use it even if the user only says "run this test", "check it in the REPL" or "restart the REPL", and prefer it over calling lein repl or clj-nrepl-eval directly. Not for ClojureScript browser REPLs, non-Clojure REPLs, or plain shell commands.'
---

# Project-scoped nREPL

Run tools from the project directory. They resolve the REPL for that worktree
and start one when needed. A first call on a cold project starts the REPL and
then evaluates in the same call, so do not retry or start a second one while it
runs. Expect about 4s, 15-20s soon after an edit, and up to 40s after a
dependency change.

Never run `lein repl` (it starts a JVM the registry, cap and cleanup cannot
see). Never use `clj-nrepl-eval --discover-ports` (it can pick a REPL from
another worktree).

```sh
runrepl '(+ 1 2)'
runrepl --no-start '(+ 1 2)'
runrepl --fresh '(+ 1 2)'      # kill REPL, start clean, evaluate (4-40s, loses state)
runrepl --port-owner 3000 '(user/stop)'   # target the worktree whose app holds port 3000
runtests TEST_NS [SOURCE_NS...]           # reload sources + tests, run tests, one call
startrepl
killrepl [N]                   # current project, or REPL #N from `repls`
repls                          # list live REPLs
```

After editing a file, reload its namespace in the running REPL. A restart is
slower and loses state. Restart only for a dependency change, a branch switch
or a broken REPL.

## Starts use a snapshot: when to doubt it

`startrepl` loads the project from a snapshot of already compiled code
(`fastlein`). It is meant to behave exactly like plain Leiningen. Changed files,
and every file that loads after them, are loaded from source.

Suspect the snapshot only if one of these happens in a freshly started REPL:

- The code behaves like an older version of the file on disk.
- `instance?`, a protocol call or a cast fails on a type that looks right, after
  a `defrecord`, `deftype` or `defprotocol` was edited.
- `ClassNotFoundException` for a class from a jar added to the running REPL.
- The REPL does not start, but the source looks fine.

Then compare with plain Leiningen, without asking the user to do it:

```sh
killrepl
FASTLEIN_OFF=1 startrepl       # plain Leiningen for this start only (~40s)
```

- Same problem: the snapshot is not the cause. Debug the code. Run `killrepl`
  before the next normal start.
- Problem gone: keep working in this REPL and tell the user that the snapshot
  gave a different result, with the file and the error. Read "Snapshot starts"
  in [references/troubleshooting.md](references/troubleshooting.md).

In a REPL that has been running for a while, stale state is far more likely. Reload
the namespaces first.

## Do not run these bare (they hang agents)

- `watchrepl` / `seerepl` run `tail -f` and never exit. Use `watchrepl --no-follow [N]` (last 80 log lines, exits).
- `gotorepl` opens an interactive subshell. Use `gotorepl --print [N]` to get the path.

## Avoid client-side parenthesis repair hangs

`runrepl` sends code through `clj-nrepl-eval` from `clojure-mcp-light`.
That client automatically repairs delimiters before connecting to the REPL.
Malformed code, including an extra closing parenthesis, can hang this repair
step. The client's socket timeout does not cover it.

Check that parentheses, brackets and braces are balanced before submitting
code. Prefer small expressions; do not rely on automatic repair.

If a call hangs, check the submitted code before treating the REPL as dead.
For this repair failure, stop only the stuck client process, correct the code,
and retry. Do not restart the REPL or use `--fresh` for a client-side repair
hang; the REPL has not received the expression.

## Running tests

`runtests ardoq.foo-test ardoq.foo` reloads the source ns, then the test ns,
then runs the tests. Reloading both is needed, or you test old code. The exit
code is non-zero on failures or errors. Check the last lines of output for
`Ran N tests...` and `F failures, E errors.`, because app logs can bury them.

`require :reload` does not remove deleted or renamed vars, so an old test keeps
running. Unmap it, then rerun:

```sh
runrepl '(ns-unmap (quote ardoq.foo-test) (quote old-test-name))'
```

Use `runrepl --fresh` only when stale state is widespread.

## Other tools

- `pgslots [--reclaim]`: every `(go)` fails with "remaining connection slots are reserved". This is a full local Postgres pool, not a broken REPL. Run `pgslots`, then `pgslots --reclaim` (frees idle backends, safe).
- `repl-memory [--kill N]`: show JVM memory of REPLs and Clojure LSP; stop one.

## When something fails

- No REPL can be resolved or started: stop and report. Do not guess a port.
- A REPL disappeared: `~/.cache/zed-clojure-repl/evictions.log` says when and why.
- REPL stale, disconnected or unresponsive: `killrepl`, `startrepl`, reload namespaces, retry once. If it fails again, report the error. Debugging a dead session wastes time.
- Startup or lock wait times out (lock path and owner PID in the error): `killrepl --force`, `startrepl` once, retry once, then report.
- `OutOfMemoryError`, timeouts, env vars, auto-cleanup: read [references/troubleshooting.md](references/troubleshooting.md).
- `runrepl` reads `~/.cache/zed-clojure-repl/registry.json`, outside the Codex workspace. On a permission error, retry with escalation.
