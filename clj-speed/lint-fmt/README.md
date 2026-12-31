# lint-fmt

Faster replacements for `cljfmt check|fix` and `clj-kondo` linting of a Clojure project.

```bash
bash install.sh
# once per repository: match what the project's own format and lint commands cover
git config fastfmt.paths "src test dev"
git config fastlint.args "--lint src --lint test --parallel"

fastfmt          # check
fastfmt fix      # rewrite
fastlint
```

- `cljfmt-fast`: a Rust port of cljfmt 0.16.4. Refuses (exit 3) the few config keys it does not
  implement, `:report` and `:results`.
  Known difference: with `:align-map-columns? true` (off by default), code where a line ends in a
  lone backslash (a newline character literal) can be aligned differently from stock.
- `kondo-inc`: clj-kondo 2026.04.15 with a cache, so only changed files and their dependants are
  analysed again. The first run in a repository is the slow one. It prints fewer progress dots.

Both are pinned to those versions. After upgrading cljfmt or clj-kondo in a project, compare the
outputs again before trusting them.

`cljfmt-fast` is derived from [cljfmt](https://github.com/weavejester/cljfmt) and `kondo-inc`
patches and builds [clj-kondo](https://github.com/clj-kondo/clj-kondo); both upstreams are under
the Eclipse Public License 1.0, and so is the code here that derives from them.
