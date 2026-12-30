# clj-speed

A faster Clojure REPL start (`fastlein`, used by `startrepl` in `../repl-tools`) and a faster Clojure LSP.

| Folder | What it is |
|---|---|
| `repl` | REPL start: Rust launcher, snapshot tool, installer |
| `lsp/clojure-lsp`, `lsp/clj-kondo` | submodules: the upstream projects, at the commit our changes were made on |
| `lsp/patches` | our changes to those two |
| `lsp/*.sh` | `build.sh` applies the patches and builds, `install.sh` installs, `save-patches.sh` saves edits |

Installed programs don't run from here: they are in `~/.local/share/fastlein` and `~/.local/clojure-lsp-fast` (used by Zed).

Old packages, measurements and the full git histories are in `../local/clj-speed`. That folder is not in git and must not be
published: it has notes about private code. `source-bundles/repl-unfinished-branches.bundle` there has the unfinished small-snapshot work.

## Install

REPL (needs `rustc` and JDK 27):

    bash repl/install.sh

LSP (needs the `clojure` command, JDK 25 or newer, and `cargo` for the library scanner):

    bash lsp/build.sh
    bash lsp/install.sh ~/.local/clojure-lsp-fast "$(brew --prefix openjdk)/libexec/openjdk.jdk/Contents/Home"

Run the last line again after every Java upgrade, or LSP starts get slower. Restart Zed afterwards.

## Change clojure-lsp or clj-kondo

Run `lsp/build.sh` once, edit the files in the submodule, build again, then run `lsp/save-patches.sh` and commit `lsp/patches`.
Don't commit inside the submodules: those commits would exist only on this machine, and a fresh clone couldn't get them.

To move to a newer upstream version: save the patches, `git stash -u` in the submodule, check out the new commit, `git stash pop`,
solve conflicts, build, save the patches, and commit them together with the submodule.

## Undo

- One REPL start with plain Leiningen: `FASTLEIN_OFF=1 startrepl`. All starts: `~/.local/share/fastlein/fastlein :off`.
- Remove the REPL programs: `~/.local/share/fastlein/fastlein :uninstall`. `startrepl` then uses Leiningen.
- Remove the LSP: `bash lsp/uninstall.sh ~/.local/clojure-lsp-fast`, and remove `lsp.clojure-lsp.binary.path` from Zed's settings.

## Licenses

`repl/img/patched` has changed files of Clojure (EPL 1.0). The patches fall under the licenses of their projects: clojure-lsp MIT, clj-kondo EPL 1.0.
