# REPL troubleshooting reference

## Startup and lock timeouts

Starting a REPL can take up to 240s on a busy machine
(`ZED_CLOJURE_REPL_START_SECONDS`). A normal startup returns once ready. A
failed startup returns at once, with the log path and the first exception. Let
the call that started it finish.

A second `startrepl` or `runrepl` for the same project waits on the startup
lock for 240s (`ZED_CLOJURE_REPL_LOCK_WAIT_SECONDS`), then fails with the lock
path and owner PID. Give the command at least 250s before your tool call times
out, or you will not see that error.

## Automatic cleanup

`startrepl`, `runrepl` and `repls` stop a REPL when its worktree folder is
deleted or it has been idle for 24 hours (`ZED_CLOJURE_REPL_IDLE_SECONDS`).
Starting a REPL evicts the least recently used one at the cap of 3
(`ZED_CLOJURE_MAX_REPLS`). Idleness and the cap never stop a REPL that has a
client connected to its nREPL port, or that serves an app on a non-loopback
port. If nothing can be evicted, the new REPL starts over the cap and says so.

Every stop is recorded with its time and reason in
`~/.cache/zed-clojure-repl/evictions.log`. Read it when a REPL has disappeared.

A registry file that cannot be parsed is moved aside with a `.corrupt` suffix.

## cider-nrepl

For Leiningen and `nrepl.cmdline` deps.edn projects, `startrepl` adds
cider-nrepl without editing the project, and retries without it if startup
fails. `ZED_CLOJURE_CIDER_NREPL=0` turns this off. The tools here do not need
it; it is only useful to editors such as Calva or CIDER.

## Heap limit

Every Leiningen REPL gets a 4 GB heap from `:jvm-opts ["-Xmx4g"]` in
`~/.lein/profiles.clj`. It was sized from measurements: a heavy test
namespace peaked at about 2.9 GB, with 0.6 GB live after garbage collection.

On `java.lang.OutOfMemoryError` in a test, `(go)` or an evaluation, first rule
out a runaway result, such as printing a huge collection. If the work is
legitimate, change `-Xmx4g` to `-Xmx6g` in that file. Then run `killrepl` and
`startrepl`, because a running REPL keeps its old limit. Tell the user you
raised it.

## Snapshot starts

`startrepl` runs `~/.local/share/fastlein/fastlein` instead of `lein repl` when it
is installed. If it is missing or fails, plain Leiningen is used.

```sh
F=~/.local/share/fastlein/fastlein
$F :status      # on or off, snapshots, disk use, recent log
$F :off         # plain Leiningen for every start, until $F :on
```

Use `:off` only when the snapshot is shown to be wrong, and tell the user, because
it makes every start slow. Do not delete `~/.cache/fastlein` by hand: running REPLs
use files in it.

Snapshots are rebuilt in the background when files have been quiet for 60s and
when a REPL stops. A build takes 1-2 minutes, so a Java process using CPU
after an edit is normal. Do not kill it.

Source, rebuild and undo steps: `~/Documents/work/cmd-tools/clj-speed/README.md`.
