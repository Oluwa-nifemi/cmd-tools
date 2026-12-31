"""Checks which commands repl_startup.py builds. usage: test_cider.py REPO TMPDIR"""
import os
import sys

sys.path.insert(0, sys.argv[1])
import repl_startup

tmp = sys.argv[2]
repl_startup.note = lambda message: None
os.environ["HOME"] = os.path.join(tmp, "home")
DEPS = ["clojure", "-M:dev:nrepl"]
NREPL = '{:aliases {:nrepl {:extra-deps {nrepl/nrepl {:mvn/version "1.3.1"}} :main-opts ["-m" "nrepl.cmdline"%s]}}}'
failures = []


def plan(name, argv, **files):
    root = os.path.join(tmp, name)
    os.makedirs(root, exist_ok=True)
    for key, text in files.items():
        with open(os.path.join(root, {"nrepl": ".nrepl.edn"}.get(key, key + (".clj" if key == "project" else ".edn"))), "w") as handle:
            handle.write(text)
    return repl_startup.cider_command(root, argv)


def expect(name, condition):
    if not condition:
        failures.append(name)


command = plan("plain", DEPS, deps=NREPL % "")
expect("deps gets the dependency", command and "cider/cider-nrepl" in command[2])
expect("deps selects our alias", command and command[3] == "-M:dev:nrepl:zed-cider")
expect("deps gets the middleware", command and command[-2:] == ["--middleware", "[cider.nrepl/cider-middleware]"])
expect("the declared nrepl is kept", command and "nrepl/nrepl" not in command[2])
command = plan("own", DEPS, deps=NREPL % ' "--middleware" "[my.mw/wrap]"')
expect("project middleware is kept", command and command[-1] == "[my.mw/wrap cider.nrepl/cider-middleware]")
expect("cider already there", plan("has", DEPS, deps=NREPL % ' "--middleware" "[cider.nrepl/cider-middleware]"') is None)
expect("custom main left alone", plan("custom", DEPS, deps='{:aliases {:nrepl {:main-opts ["-m" "my.dev"]}}}') is None)
expect("no main-opts left alone", plan("nomain", DEPS, deps="{:deps {}}") is None)
expect(".nrepl.edn middleware left alone",
       plan("config", DEPS, deps=NREPL % "", nrepl="{:middleware [my.mw/wrap]}") is None)
expect("comments and discards parse", plan(
    "edn", DEPS, deps="; c\n#_{:x 1} " + NREPL % ' #_"--bind" "-i"') is not None)

command = plan("lein", ["lein", "repl"], project='(defproject a "1")')
expect("lein gets plugin and nrepl", command and '[cider/cider-nrepl "0.50.2"]' in command
       and '[nrepl/nrepl "1.3.1"]' in command and command[-1] == "repl")
expect("lein with cider is left alone", plan(
    "leinhas", ["lein", "repl"], project='(defproject a "1" :plugins [[cider/cider-nrepl "0.40.0"]])') is None)
expect("a commented-out cider does not count", plan(
    "comment", ["lein", "repl"], project='(defproject a "1") ; cider-nrepl') is not None)
os.environ["ZED_CLOJURE_CIDER_NREPL_VERSION"] = "0.49.0"
command = plan("version", ["lein", "repl"], project='(defproject a "1")')
expect("version override", command and '[cider/cider-nrepl "0.49.0"]' in command)
expect("fastlein unchanged", plan("fast", ["/x/fastlein", "repl", ":headless"]) is None)

for name in failures:
    print("     failed:", name)
sys.exit(bool(failures))
