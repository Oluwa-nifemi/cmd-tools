# clj-speed

Fast Clojure REPL startup (`fastlein`, used by `startrepl` in `../repl-tools`) and an Ahead-of-Time (AOT) cached Clojure Language Server Protocol (LSP) server (`clojure-lsp-fast`) for macOS and Linux. Faster format checking and linting (`fastfmt`, `fastlint`) live in [`lint-fmt/`](lint-fmt/README.md).

## Why Install This?

Measured on Apple Silicon against a ~2,700-file Leiningen codebase (`-Xmx4g`):

### REPL (`fastlein` vs plain `lein repl`)

| Scenario | Plain `lein repl` | `fastlein` | Speedup |
|---|---|---|---|
| **New worktree** (first REPL start) | **64–81 s** | **~2.8–3.2 s** | **~20–25× faster** |
| **Restart existing worktree** | **34 s** | **~2.8–3.2 s** | **~11× faster** |
| **Background snapshot update** | — | **~20–24 s** (~33 MB delta) | Shared-base delta snapshots |

How: skips Leiningen's double-boot, reuses prebuilt namespace images + JDK AOT caches across worktrees, and uses dependency-graph invalidation so normal edits only recompile affected namespaces.

### LSP (`clojure-lsp-fast` vs stock `clojure-lsp`)

| Metric | Stock `clojure-lsp` | `clojure-lsp-fast` | Improvement |
|---|---|---|---|
| **New worktree** (same `project.clj`, any depth) | **61–63 s** | **0.7 s** init / **~1–3 s** nav / **~3–5 s** diagnostics | **~15–20× faster** |
| **New worktree** (changed `project.clj` / jars) | **61–63 s** | **2.9 s** init / **~5 s** background catch-up | **~12× faster** |
| **Warm reopen** (same worktree) | **6.4 s** | **0.3–0.6 s** | **~10–20× faster** |
| **True cold start** (no caches) | **61 s** | **16–18 s** | **~3.5× faster** |
| **Warm memory usage** | **3.43 GB** | **~0.6–1.4 GB** | **~60–80% less RAM** |
| **Edit → diagnostics** (warm) | **172–201 ms** | **~35–50 ms** | **~4× faster** |

How: compact on-disk `db.store` instead of ~359 MB `db.transit.json`, cross-worktree snapshots, a Rust library scanner (`depscan`), and a JDK AOT startup cache with automatic background rebuild on Java upgrades.

Installed binaries live in user-local directories and do not run from this checkout:
- `~/.local/share/fastlein` (REPL launcher + snapshot tool)
- `~/.local/clojure-lsp-fast` (LSP launcher, standalone jar, AOT cache, and Rust `depscan` scanner)

### Format and lint (`fastfmt` and `fastlint`)

| Command | Replaces | Before | After |
|---|---|---|---|
| `fastfmt` | `lein cljfmt check` | **35 s** | **~0.1–1.5 s** |
| `fastlint` | `lein clj-kondo` | **32 s** | **~10–15 s** first run, **~0.3–4 s** after typical edits |

These have their own installer and are not part of `setup.sh`: see [`lint-fmt/README.md`](lint-fmt/README.md). CI is unaffected.

## Prerequisites

Both macOS and Linux are supported. You need:

- `git`
- `rustc` and `cargo` (Rust toolchain)
- `lein` (Leiningen)
- `clojure` (Clojure CLI)
- JDK 25 or newer for `clojure-lsp-fast` AOT caching (JDK 27 for `fastlein` image AOT)

Check your machine before installing:

```bash
bash setup.sh --check-only
```

If anything is missing, `setup.sh --check-only` prints copy-pasteable install commands for macOS (`brew install`) or Linux.

## 1-Command Install

Run from `clj-speed/`:

```bash
bash setup.sh
```

`setup.sh` is idempotent and safe to re-run after `git pull` or a JDK upgrade. It auto-detects JDK 25+ on macOS (`JAVA_HOME`, Homebrew `openjdk`, `/usr/libexec/java_home`) and Linux (`JAVA_HOME`, `PATH`, SDKMAN, `/usr/lib/jvm`).

Common options:

```bash
bash setup.sh --link-dir ~/.local/bin          # Also symlink fastlein onto PATH
bash setup.sh --skip-repl                      # Install clojure-lsp-fast only
bash setup.sh --skip-lsp                       # Install fastlein only
bash setup.sh --repl-prefix DIR --lsp-dir DIR  # Custom install locations
bash setup.sh --java-home /path/to/jdk         # Override auto-detected JDK
```

After installing, warm the main-branch REPL image in your Clojure repo (for example `ardoq-api`):

```bash
cd /path/to/ardoq-api
~/.local/share/fastlein/fastlein :prepare
```

## Editor Setup

`setup.sh` never modifies your editor config files. Print copy-pasteable snippets for Zed, VS Code (Calva), Emacs (`eglot` and `lsp-mode`), and Neovim:

```bash
bash setup.sh --print-editor-config
```

Restart your editor after pointing it at `~/.local/clojure-lsp-fast/clojure-lsp`.

## Verification

Run the live health and smoke check:

```bash
python3 health-check.py --smoke
```

Run the full non-destructive verification suite (syntax checks, preflight, JDK detection, `health-check.py --smoke`, and isolated install/uninstall tests in a temporary directory that leave your live `~/.local/share/fastlein` and `~/.local/clojure-lsp-fast` untouched):

```bash
bash verify-all.sh
```

## How Auto-Repair Works

The JDK AOT cache (`clojure-lsp.aot`) is tied to the exact JDK release and jar that built it. When you upgrade Java (for example via Homebrew or SDKMAN):

1. `~/.local/clojure-lsp-fast/clojure-lsp` detects the JDK/AOT mismatch at startup.
2. It falls back immediately to the plain JVM so your editor keeps working without errors.
3. In the background, it launches `lsp/auto-repair.sh` (guarded by an atomic lock directory in `~/.cache/clj-speed/lsp-repair.lock` so multiple editor windows never race).
4. `lsp/auto-repair.sh` locates the new JDK on macOS or Linux and re-runs `lsp/install.sh` to rebuild `clojure-lsp.aot`.
5. The next LSP start uses the rebuilt AOT cache automatically.

Set `CLOJURE_LSP_NO_AUTO_REPAIR=1` in your environment to disable background auto-repair. Repair logs are written to `~/.cache/clj-speed/lsp-repair.log` and start metrics to `~/.cache/clj-speed/starts.jsonl`.

## Troubleshooting

- **Run one REPL with plain Leiningen:** `FASTLEIN_OFF=1 startrepl`
- **Disable `fastlein` for all starts:** `~/.local/share/fastlein/fastlein :off` (re-enable with `:on`)
- **Inspect REPL images and errors:** `~/.local/share/fastlein/fastlein :status`
- **Check detected JDK for LSP:** `sh lsp/auto-repair.sh --print-jdk`
- **Force LSP AOT rebuild manually:** `bash setup.sh --skip-repl`
- **Increase LSP JVM heap:** set `LSP_JAVA_FLAGS="-Xmx4g"` (or `JAVA_TOOL_OPTIONS`) before starting your editor; default cap is `-Xmx2g`.

## Clean Uninstall

Uninstall both `fastlein` and `clojure-lsp-fast` (and their caches):

```bash
bash teardown.sh
```

Keep cached REPL images, LSP caches, and logs while removing the binaries:

```bash
bash teardown.sh --keep-cache
```

After uninstalling, remove the custom `~/.local/clojure-lsp-fast/clojure-lsp` binary path from your editor settings and restart your editor.

## Repository Layout & Maintainer Notes

| Path | What it is |
|---|---|
| `setup.sh`, `teardown.sh`, `verify-all.sh` | One-command install, uninstall, and non-destructive verification |
| `health-check.py` | Live installation health, cache size, start metrics, and timed smoke checks |
| `repl/` | `fastlein` Rust launcher, snapshot image tool, and installer |
| `lsp/clojure-lsp`, `lsp/clj-kondo` | Upstream submodules at the base commit our patches target |
| `lsp/patches/` | Local patches applied on top of those two submodules |
| `lsp/*.sh` | `build.sh` applies patches and builds the jar, `install.sh` builds AOT/depscan, `auto-repair.sh` rebuilds AOT after JDK upgrades, `save-patches.sh` exports edits, `uninstall.sh` removes LSP files |

### Updating `clojure-lsp` or `clj-kondo` patches

Run `bash lsp/build.sh` once, edit files in the submodule, build again, then run `bash lsp/save-patches.sh` and commit `lsp/patches`. Do not commit inside the submodules: those commits would only exist locally.

To move to a newer upstream commit: save the patches, `git stash -u` in the submodule, check out the new commit, `git stash pop`, resolve conflicts, build, save the patches, and commit them together with the submodule pointer.

## Licenses

`repl/img/patched` contains modified Clojure files (EPL 1.0). The patches fall under the licenses of their respective projects: `clojure-lsp` (MIT) and `clj-kondo` (EPL 1.0).
