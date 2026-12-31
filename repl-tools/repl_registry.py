"""Shared access to ~/.cache/zed-clojure-repl/registry.json.

Protocol, which the editor follows too: every read-modify-write holds an
exclusive fcntl.flock on registry.lock (created, never deleted), re-reads the
file, and replaces it with os.replace from a temporary file next to it. Nothing
slow (probes, lsof, sleeps, kills) happens while the lock is held: callers take
a snapshot with load(), decide, then apply only their own change with update().

Keys are canonical real paths. Older entries may use a symlinked spelling, so
look them up with find_key().
"""
import contextlib
import fcntl
import json
import os
import sys
import tempfile
import time

# A writer that does not replace atomically can be caught mid-write. Re-read for
# about this long before calling the file corrupt.
READ_ATTEMPTS = 5
READ_PAUSE = 0.1


class Unreadable(Exception):
    pass


def canonical(path):
    return os.path.realpath(path)


def same_dir(first, second):
    if canonical(first) == canonical(second):
        return True
    try:
        # Also covers different letter case on a case-insensitive volume.
        return os.path.samefile(first, second)
    except OSError:
        return False


def find_key(entries, root):
    if root in entries:
        return root
    return next((key for key in entries if same_dir(key, root)), None)


def _read(path):
    try:
        with open(path, encoding="utf-8") as handle:
            registry = json.load(handle)
    except FileNotFoundError:
        return {"worktrees": {}}
    except (OSError, ValueError) as error:
        raise Unreadable(str(error))
    entries = registry.get("worktrees", {}) if isinstance(registry, dict) else None
    if not isinstance(entries, dict) or not all(isinstance(e, dict) for e in entries.values()):
        raise Unreadable("not a registry")
    registry["worktrees"] = entries
    return registry


@contextlib.contextmanager
def _locked(path):
    directory = os.path.dirname(path)
    os.makedirs(directory, exist_ok=True)
    descriptor = os.open(os.path.join(directory, "registry.lock"), os.O_RDWR | os.O_CREAT, 0o644)
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        yield
    finally:
        os.close(descriptor)


def _move_aside(path, error):
    """Call with the lock held. Raises rather than let the file be overwritten."""
    aside = f"{path}.{int(time.time())}.{os.getpid()}.corrupt"
    os.rename(path, aside)
    print(
        f"repl-tools: the nREPL registry could not be read ({error}); moved it to {aside}. "
        "REPLs listed there may still be running but are no longer tracked.",
        file=sys.stderr,
    )


def load(path):
    """A snapshot of the registry. A persistently bad file is moved aside."""
    for _ in range(READ_ATTEMPTS):
        try:
            return _read(path)
        except Unreadable:
            time.sleep(READ_PAUSE)
    with _locked(path):
        try:
            return _read(path)
        except Unreadable as error:
            _move_aside(path, error)
            return {"worktrees": {}}


def _write(path, registry):
    try:
        mode = os.stat(path).st_mode & 0o777
    except OSError:
        mode = 0o644
    descriptor, temporary = tempfile.mkstemp(
        dir=os.path.dirname(path), prefix="registry.json.", suffix=".tmp")
    try:
        with os.fdopen(descriptor, "w") as handle:
            os.fchmod(handle.fileno(), mode)
            json.dump(registry, handle, indent=2)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, path)
    finally:
        with contextlib.suppress(OSError):
            os.remove(temporary)


def update(path, change):
    """Apply change(entries) under the lock; it returns True if it changed them."""
    load(path)  # wait out, or move aside, a bad file before taking the lock
    with _locked(path):
        try:
            registry = _read(path)
        except Unreadable as error:
            _move_aside(path, error)
            registry = {"worktrees": {}}
        if change(registry["worktrees"]):
            _write(path, registry)


def forget(path, key, pid):
    """Drop the entry under KEY, unless it now belongs to another process."""
    def change(entries):
        if key in entries and entries[key].get("pid") == pid:
            del entries[key]
            return True
        return False

    update(path, change)
