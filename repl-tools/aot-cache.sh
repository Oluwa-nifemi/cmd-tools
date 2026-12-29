#!/bin/sh
# Shared cache of precompiled libraries, so a REPL start only compiles the
# project's own code. Sourced by repl-lib.sh; run directly to build:
#   aot-cache.sh build ROOT
#
# Never put the project's own Clojure classes in the jar. It is shared between
# worktrees, so they would make one branch run another branch's code.
#
# The jar also holds the compiled src/java classes. Without them Leiningen runs
# javac in a JVM that auto-loads dev/user.clj, which loads the whole app twice.

AOT_CACHE_DIR="${HOME}/.cache/zed-clojure-repl/aot"
AOT_KEEP=3

# Prints the jar path for ROOT, or nothing when the project is not eligible.
aot_jar_path() {
    [ "${ZED_CLOJURE_AOT:-1}" != 0 ] || return 0
    [ -f "$1/project.clj" ] && [ -f "$1/dev/user.clj" ] || return 0
    key="$(
        cd "$1"
        {
            cat project.clj "$HOME/.lein/profiles.clj" 2>/dev/null || true
            # project.clj can slurp dependency lists from other files.
            git ls-files -- '*-deps.edn' 'src/java' 2>/dev/null | LC_ALL=C sort | while IFS= read -r file; do
                printf '%s\n' "$file"
                cat "$file" 2>/dev/null || true
            done
            java -version 2>&1 || true
        } | shasum -a 256 | cut -c1-20
    )"
    printf '%s\n' "$AOT_CACHE_DIR/$key.jar"
}

aot_build() (
    set -eu
    root="$1"
    jar_path="$(aot_jar_path "$root")"
    [ -n "$jar_path" ] && [ ! -f "$jar_path" ] || exit 0
    mkdir -p "$AOT_CACHE_DIR"
    work="$jar_path.build"
    if ! mkdir "$work" 2>/dev/null; then
        # Another build owns it, unless it died and left the folder behind.
        [ -n "$(find "$work" -maxdepth 0 -mmin +15)" ] || exit 0
        rm -rf "$work"
        mkdir "$work"
    fi
    trap 'rm -rf "$work"' EXIT HUP INT TERM
    classes="$work/classes"
    mkdir "$classes"
    cd "$root"

    # Without dev/ the JVM cannot auto-load user.clj before compilation starts.
    classpath="$(lein classpath 2>/dev/null | tail -n 1 | tr ':' '\n' | grep -vxF "$(pwd -P)/dev" | grep -vxF "$root/dev" | paste -sd: -)"
    if [ -d src/java ]; then
        find src/java -name '*.java' > "$work/java-files"
        javac --release 21 -nowarn -cp "$classpath" -d "$classes" "@$work/java-files"
    fi
    cat > "$work/compile.clj" <<'CLJ'
(let [ns-form (with-open [r (java.io.PushbackReader. (java.io.FileReader. "dev/user.clj"))]
                (binding [*read-eval* false] (read r)))
      requires (->> ns-form (filter seq?) (filter #(= :require (first %))) (mapcat rest))
      namespaces (map #(if (sequential? %) (first %) %) requires)]
  (binding [*compile-path* (System/getProperty "aot.classes")]
    (run! compile namespaces))
  (System/exit 0))
CLJ
    java -Xmx4g -Duser.timezone=UTC "-Daot.classes=$classes" -cp "$classes:$classpath" \
        clojure.main "$work/compile.clj"

    for source_dir in src dev test; do
        [ -d "$source_dir" ] || continue
        for entry in "$source_dir"/*; do
            name="$(basename "$entry")"
            name="${name%.clj*}"
            [ "$name" != java ] || continue
            rm -rf "${classes:?}/$name" "$classes/${name}__init.class"
            find "$classes" -maxdepth 1 -name "$name\$*" -delete
        done
    done
    jar --create --no-compress --file "$work/libs.jar" -C "$classes" .
    mv "$work/libs.jar" "$jar_path"
    # shellcheck disable=SC2012
    ls -t "$AOT_CACHE_DIR"/*.jar | tail -n "+$((AOT_KEEP + 1))" | while IFS= read -r old; do rm -f "$old"; done
)

if [ "$(basename "$0")" = aot-cache.sh ] && [ "${1:-}" = build ]; then
    aot_build "$2"
fi
