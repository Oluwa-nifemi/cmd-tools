"""Startup helpers for repl-lib.sh.

usage: repl_startup.py excerpt LOG
           Print the useful part of a failed startup's log.
       repl_startup.py cider ROOT PROGRAM [ARG...]
           Print, one argument per line, the command with cider-nrepl added.
           Print nothing to leave the command as it is.
"""
import os
import re
import sys

NREPL_VERSION = "1.3.1"
CIDER_VERSION = "0.50.2"
CIDER_LIB = "cider/cider-nrepl"
CIDER_MIDDLEWARE = "cider.nrepl/cider-middleware"

# Stack frames and other lines that bury the message.
NOISE = re.compile(
    r"^Picked up \w*JAVA\w*OPTIONS|^\s+at |^\s*\.\.\. \d+ more|^\s+[\w.$/-]+ \([\w.]+:\d+\)"
    r"|^\s*\[?\[[\w.$-]+ [\w$-]+ \S+ -?\d+\]|^WARNING:|^\s*$")
ERROR = re.compile(
    r"Exception in thread|Syntax error|Execution error|Error building|Error loading|Error reading"
    r"|Could not |Caused by:|^#error|[\w.$]+(Exception|Error)\b|^error\b", re.IGNORECASE)


def excerpt(log_path):
    try:
        with open(log_path, errors="replace") as handle:
            lines = [line.rstrip()[:400] for line in handle if not NOISE.search(line)]
    except OSError as error:
        return [f"(cannot read the log: {error})"]
    first = next((i for i, line in enumerate(lines) if ERROR.search(line)), None)
    if first is None:
        return lines[-20:] or ["(the log is empty)"]
    shown = lines[first:first + 15]
    # The root cause can be far below the first exception.
    later = [line for line in lines[first + 15:] if line.startswith("Caused by:")]
    return shown + later[-3:]


class Str(str):
    """An EDN string, as opposed to a symbol or keyword."""


TOKEN = re.compile(
    r'(?P<skip>[\s,]+|;[^\n]*)|(?P<string>"(?:\\.|[^"\\])*")|(?P<discard>#_)'
    r'|(?P<open>#\{|[\[({])|(?P<close>[\])}])|(?P<char>\\(?:\w+|.))'
    r'|(?P<atom>[^\s,;"\[\](){}\\]+)')


def read_edn(text):
    """Enough EDN to inspect deps.edn. Raises ValueError on anything else."""
    tokens, position = [], 0
    while position < len(text):
        match = TOKEN.match(text, position)
        if not match:
            raise ValueError("unreadable EDN")
        position = match.end()
        if match.lastgroup != "skip":
            tokens.append((match.lastgroup, match.group()))
    tokens.reverse()

    def freeze(value):
        return tuple(map(freeze, value)) if isinstance(value, list) else value

    def form():
        if not tokens:
            raise ValueError("unexpected end of EDN")
        kind, token = tokens.pop()
        if kind == "discard":
            form()
            return form()
        if kind == "string":
            return Str(token[1:-1].replace('\\"', '"').replace("\\\\", "\\"))
        if kind == "close":
            raise ValueError("unbalanced EDN")
        if kind == "atom" and token.startswith("#"):
            form()  # tag or namespaced-map prefix: keep the value only
            raise ValueError("tagged EDN is not supported")
        if kind != "open":
            return token
        items = []
        while True:
            while tokens and tokens[-1][0] == "discard":
                tokens.pop()
                form()
            if not tokens:
                raise ValueError("unexpected end of EDN")
            if tokens[-1][0] == "close":
                tokens.pop()
                break
            items.append(form())
        if token != "{":
            return items
        if len(items) % 2:
            raise ValueError("odd EDN map")
        return {freeze(k): v for k, v in zip(items[::2], items[1::2])}

    return form()


def note(message):
    print(f"repl-tools: {message}", file=sys.stderr)


def read_text(path):
    try:
        with open(path, errors="replace") as handle:
            return handle.read()
    except FileNotFoundError:
        return ""


def without_comments(text):
    return re.sub(r'("(?:\\.|[^"\\])*")|;[^\n]*', lambda m: m.group(1) or "", text)


def lein_command(root, version, argv):
    lein_home = os.environ.get("LEIN_HOME") or os.path.expanduser("~/.lein")
    declared = "\n".join(without_comments(read_text(path)) for path in (
        os.path.join(root, "project.clj"), os.path.join(root, "profiles.clj"),
        os.path.join(lein_home, "profiles.clj")))
    if "cider-nrepl" in declared:
        note("cider-nrepl is already declared in the Leiningen configuration; not adding another")
        return None
    nrepl = []
    if not re.search(r'\[\s*(?:nrepl/)?nrepl\s+"[1-9]', without_comments(read_text(os.path.join(root, "project.clj")))):
        nrepl = ["update-in", ":dependencies", "conj", f'[nrepl/nrepl "{NREPL_VERSION}"]', "--"]
    return ["lein", *nrepl,
            "update-in", ":plugins", "conj", f'[{CIDER_LIB} "{version}"]', "--", *argv[1:]]


def deps_command(root, version, argv):
    """deps.edn gets the middleware only when nrepl.cmdline is what will run."""
    def leave(reason):
        note(f"starting without cider-nrepl: {reason}")

    config = os.environ.get("CLJ_CONFIG")
    if not config:
        xdg = os.environ.get("XDG_CONFIG_HOME")
        config = os.path.join(xdg, "clojure") if xdg else os.path.expanduser("~/.clojure")
    deps, aliases = {}, {}
    for path in (os.path.join(config, "deps.edn"), os.path.join(root, "deps.edn")):
        text = read_text(path)
        if not text.strip():
            continue
        try:
            data = read_edn(text)
            deps.update(data.get(":deps", {}))
            aliases.update(data.get(":aliases", {}))
        except (ValueError, TypeError, AttributeError) as error:
            return leave(f"cannot parse {path} ({error})")

    libs, main = set(deps), None
    for name in (":dev", ":nrepl"):
        alias = aliases.get(name, {})
        if not isinstance(alias, dict):
            return leave(f"alias {name} is not a map")
        for key in (":extra-deps", ":deps", ":replace-deps"):
            libs.update(alias.get(key, {}))
        main = alias.get(":main-opts", main)
    if not (isinstance(main, list) and all(isinstance(o, Str) for o in main)
            and main[:2] == ["-m", "nrepl.cmdline"]):
        return leave("the :nrepl alias does not run `-m nrepl.cmdline`")
    options = main[2:]
    if any("cider" in option for option in options):
        return None  # already installed by the project
    if {"-n", "--handler", "-c", "--connect"} & set(options):
        return leave("the :nrepl alias uses its own handler or connects elsewhere")

    # A later --middleware replaces an earlier one, so repeat the project's.
    middleware = []
    flags = [i for i, option in enumerate(options) if option in ("-m", "--middleware")]
    if flags:
        try:
            middleware = read_edn(options[flags[-1] + 1])
            if not isinstance(middleware, list) or not all(type(m) is str for m in middleware):
                raise ValueError("not a vector of symbols")
        except (IndexError, ValueError) as error:
            return leave(f"cannot parse the project's --middleware ({error})")
    else:
        config_dir = os.environ.get("NREPL_CONFIG_DIR") or os.path.expanduser("~/.nrepl")
        for path in (os.path.join(config_dir, "nrepl.edn"), os.path.join(root, ".nrepl.edn")):
            settings = without_comments(read_text(path))
            if ":middleware" in settings or ":handler" in settings:
                return leave(f"{path} sets middleware, which a command-line flag would replace")

    extra = []
    if CIDER_LIB not in libs:
        extra.append(f'{CIDER_LIB} {{:mvn/version "{version}"}}')
    if not {"nrepl/nrepl", "nrepl"} & libs:
        extra.append(f'nrepl/nrepl {{:mvn/version "{NREPL_VERSION}"}}')
    command = [argv[0]]
    selected = list(argv[1:])
    if extra:
        # An alias of our own also survives a project alias using :replace-deps.
        command += ["-Sdeps", "{:aliases {:zed-cider {:extra-deps {%s}}}}" % " ".join(extra)]
        selected = [a + ":zed-cider" if a.startswith("-M:") else a for a in selected]
    merged = " ".join([*middleware, CIDER_MIDDLEWARE])
    return command + selected + ["--middleware", f"[{merged}]"]


def cider_command(root, argv):
    if os.environ.get("ZED_CLOJURE_CIDER_NREPL") == "0":
        return None
    version = os.environ.get("ZED_CLOJURE_CIDER_NREPL_VERSION") or CIDER_VERSION
    if not re.fullmatch(r"[0-9A-Za-z._-]+", version):
        note(f"ignoring cider-nrepl: invalid version {version!r}")
        return None
    if argv[0] == "lein":
        return lein_command(root, version, argv)
    if argv[0] == "clojure":
        return deps_command(root, version, argv)
    return None  # fastlein, bb and shadow-cljs are left alone


if __name__ == "__main__":
    if sys.argv[1] == "excerpt":
        print("\n".join(excerpt(sys.argv[2])))
    else:
        command = cider_command(sys.argv[2], sys.argv[3:])
        if command:
            print("\n".join(command))
