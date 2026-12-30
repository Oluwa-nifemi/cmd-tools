# leinlaunch: Leiningen out of the start path

Build: `rustc --edition 2021 -O -o leinlaunch leinlaunch.rs` (std only). Use: `leinlaunch [with-profile P] repl :headless [:host H] [:port N]`.
Hit: exec java. Miss: exec real lein with a "java" shim (JAVA_CMD) that records the JVM lein is about to start, then execs it unchanged. So a miss costs nothing extra and nothing about lein is reimplemented. Anything doubtful: plain lein, reason on stderr.

## Plan file (the interface for combining; every record is in PLAN-FORMAT.md)
`leinlaunch plan repl :headless ...` prints the path of a VALID plan (exit 0) or exits 3. Run it in the project directory. It never creates one: a plan appears after one launcher run that missed.
Location: `$LEINLAUNCH_CACHE` (default ~/.cache/leinlaunch)/<hash root>/<hash inputs>.plan, mode 0600, written atomically.
Lines are TAB-separated; fields escape \\ \t \n \r as two characters.

| record | meaning |
|---|---|
| leinlaunch-plan 1 | header |
| key H | hash of all inputs |
| cwd DIR | working directory of the JVM |
| arg A | argv in order, argv[0] = java command. `@CP@` = classpath, `@INIT@` = init file |
| cp E | one classpath entry, in order |
| init PATH TEXT | the form lein generated (server, :init, :injections, :global-vars). Write TEXT to a fresh file, replacing PATH (lein's temp name, which the form deletes on exit) with that file's path |
| setenv K V / unsetenv K | changes to apply to the CURRENT environment |
| stamp KIND PATH VALUE | must still match (file = size/mtime/ctime/inode; tree = hash of the same, recursive) |
| pom PATH | pom.properties whose git revision= line a hit refreshes |
| day N | only with SNAPSHOTs: valid on that UTC day only |
| end H | checksum of everything above |

argv is normally: java -classpath @CP@ <jvm flags> clojure.main -i @INIT@.
Do not read a plan file without asking `leinlaunch plan` first: that is where validity is checked.

## Exec step hooks (hits only; not part of the key)
- LEINLAUNCH_CP_PREPEND=x.jar[:y.jar]  in front of the classpath
- LEINLAUNCH_JVM_OPTS="-XX:AOTCache=..."  inserted just before clojure.main (whitespace split), so they override
- LEINLAUNCH_EXEC=/prog  instead of java, runs `/prog PLANFILE` with cwd and environment already applied; use it to replace the main form
The caller owns the validity of what it adds (e.g. a stale AOT jar in front loads stale code).

## Unquote (~) in project.clj
lein evaluates it, so it is cacheable only when it provably depends on nothing but config and named files.
Accepted ONLY as the value of :dependencies / :managed-dependencies, built from: literals; quoted data (no ~ inside);
into concat vec vector list get get-in merge conj, keywords as functions; -> and ->> over those;
slurp of a literal relative path (no ':', not absolute, no options), directly or as the first thread step;
read-string only directly on slurped content. None of these names is redefined in leiningen.core.project, where
project.clj is evaluated, and a project.clj with any other top-level form is refused. Slurped files are part of
the key, must contain no ~ #= or tagged literals, and their strings pass the version checks. A project that slurps
must be started from its root (lein resolves the path against its working directory).
Everything else falls back, naming the offending symbol.

## Profiles
:RELEASE, ranges, :aot, :middleware, :plugins etc. matter only in profiles that can be active. "Can be active" is an
over-approximation: :base :system :user :provided :dev :repl :default :leiningen/default; names given to with-profile
(+ or -, both count); any profile whose value carries :repl metadata; and everything referred to by an active
composite, from project.clj, profiles.clj (project, user, system) and profiles.d, to a fixed point.
An inactive profile is still evaluated by defproject, so an unquote in it must satisfy the rule above.
`with-profile` with ':' groups and aliases named repl / with-profile fall back.

## Audited plugins (trusted without any setting, only for the exact jar read; hash compiled in)
lein finds a plugin's effect on the REPL in: the namespaces <artifact>.plugin (hooks, middleware), a resource
<artifact>/profiles.clj, and nothing else unless its task is run.
- com.ebaxt.lein-ver 1.2.0: contains leiningen/ver.clj (the `lein ver` task), lein_ver/version.clj, version.clj.tpl,
  VERSION, project.clj. No .plugin namespace, no profiles.clj. It does NOT derive the version at repl start: the
  version is the literal in project.clj, which `lein ver write` rewrites (then the key changes). The git and file
  reads in ver.clj happen only in the task.
- dev.weavejester/lein-cljfmt 0.16.4: only leiningen/cljfmt.clj. Task only.
- com.github.clj-kondo/lein-clj-kondo 2026.08.04, .10.20, .10.26, .12.01, .12.07: only leiningen/clj_kondo.clj
  (identical source). Task only.
Their library dependencies go on lein's own classpath; lein looks up nothing in them by the plugin's name.
Any other plugin or version is accepted when it can be shown to only add tasks: its jar holds nothing but task
namespaces leiningen/<task> of its own (none named like a built-in task or leiningen.plugin*), META-INF and
project.clj; and no jar in its dependency tree (read from the poms in ~/.m2, every local version) holds
leiningen/wagons.clj, leiningen.plugin*, or the <plugin>.plugin namespace or <plugin>/profiles.clj of an active
plugin, which are all that lein 2.12/2.13 loads without being asked. Otherwise it falls back, unless listed in
~/.config/leinlaunch/trusted-plugins or LEINLAUNCH_TRUSTED_PLUGINS (your assertion).
A plugin jar that is not in ~/.m2 yet (a profile just activated for the first time) falls back once.

## Without a terminal ("lein repl" from an editor or tool)
What real lein 2.12 does: silent open pipe: server plus client waiting on the pipe; SIGINT to the group kills
nothing and SIGTERM leaves lein's JVM; piped forms: evaluated, exit; /dev/null: exit 0.
- stdin a terminal, file, /dev/null, or a pipe with data or EOF within 100 ms (LEINLAUNCH_PIPE_WAIT_MS): real lein,
  untouched.
- silent pipe or socket: the server only, as `repl :headless` (hit, miss and fallback alike), so it dies with its group.
  THE CASE THAT DIFFERS: a producer that writes its first byte later than the wait looks the same. Its input is not
  evaluated; a WARNING line says so. Raise LEINLAUNCH_PIPE_WAIT_MS for such use.
- .nrepl-port: a stale file is removed at start if nothing accepts connections on its port (loopback and configured
  hosts); a live one is left, as lein does. lein writes it after the server is bound, and removes it on exit but
  not after SIGKILL. A client that reads the file in the first instant of a start can still see the stale one.
- Editor and shell share a plan when LEIN_*, JAVA_*, locale, HOME etc. and the resolved java and lein are equal;
  PATH and TERM alone do not matter. Otherwise each has its own plan.
- Homebrew's wrapper is understood in exactly this form, `#!/bin/bash` and `JAVA_HOME="${JAVA_HOME:-H}" JAVA_CMD="${JAVA_CMD:-${JAVA_HOME:-H2}/bin/java}" exec "LEIN" "$@"`: JAVA_HOME and JAVA_CMD are worked out as bash does, LEIN is part of the key, and the JDK is identified from the resolved java. A wrapper setting only JAVA_HOME is read too; /usr/bin/java without a JDK falls back with one line.

## Installing as "lein"
`sh install.sh install` renames the lein found on PATH to lein.leinlaunch-orig in the same directory, puts the
binary there as "lein" and records the real one in ~/.config/leinlaunch/real-lein. `uninstall` reverses it. A
lein upgrade that overwrites the file simply restores plain lein. All other tasks exec the real lein.

## Worktrees (relocatable plans)
(see "Relocation" below)

## What is checked
Key: args, root and cwd; LEIN_*, JAVA_*, JDK_*, JVM_OPTS, proxy, locale, HOME etc.; contents of project.clj, profiles.clj (project, user, /etc/leiningen), profiles.d, .nrepl.edn files, checkouts (targets and their project.clj/profiles.clj); java sources; resolved java binary and JDK; lein script; trusted plugin jars.
Stamps: every classpath jar and its .pom, directory entries' existence, javac output, pom.properties, lein's jar, agent jars.

## Falls back to plain lein
A repl start other than the forms above; project.clj not a single defproject; ~ outside the rule above; ` #= or tagged literals in any config; active :middleware :hooks :aot :prep-tasks :java-cmd :eval-in; unaudited plugins; active version ranges, LATEST, RELEASE, :update :always; init.clj, leinrc, .lein-classpath; nested checkouts; java being a shell wrapper (jenv/asdf); a lein wrapper that sets JAVA_CMD in any way but Homebrew's (below); LEIN_FAST_TRAMPOLINE, also as a .lein-fast-trampoline file; aliases named javac, compile or update-in. The line printed says what would make it work.
## Remaining differences from lein repl :headless (fixture dump of cp, JVM args, system properties, env, loaded-libs, *ns*, vars, cwd, .nrepl-port)
- env SHLVL one lower; _ differs; TRAMPOLINE_FILE absent (random per lein run).
- No parent lein JVM: the started process IS the REPL JVM; stdin is direct rather than pumped.
- A miss differs only in TRAMPOLINE_FILE.
- On a hit lein does not restore permissions on a read-only .nrepl-port (lein's with-write-permissions).
- With a terminal, `lein repl` is not accelerated: it runs plain lein, unchanged.

## Semantic holes
- Parent POMs and pom-only dependencies in ~/.m2 are not stamped; a hand-edited one is missed.
- A transitive version range resolves again only when lein runs.
- A trusted plugin is your assertion that its effect depends only on the config files and its jars. Plugin dependency jars are not stamped.
- Environment variables outside the key can only matter to code lein runs; such code is refused, except trusted plugins.
- :scm :dir is ignored for the pom revision.
- A jar changed between lein resolving and the stamp being taken (milliseconds) would be missed.

## macOS arm64
To install, use the top-level
`./install.sh`.

## Relocation: reusing a sibling worktree's plan
Every plan whose inputs allow it is also filed under a "relocatable key": the same hash with the project root
abstracted out of every location. File CONTENTS and environment values are hashed as they are. A miss in another root
(worktree or separate clone; git is not consulted) takes such a plan and rewrites the root, if all of these hold:
- neither root's path occurs in any config or slurped file or keyed environment value; no config string or
  environment path leads into a worktree through a symlink;
- every relative config string resolves to the same place from both roots, or to the same place inside each root;
- the old root occurs in the plan only as a whole path (start, '/', ':', '"', '=' boundaries);
- no :scm, project.clj not a symlink, no .lein-env, no checkout inside the project, no file
  inside the project on the classpath, no native libraries, default src/ test/ resources/ present if the sibling had them;
- jars outside the root unchanged.
It then does what lein would have done in a fresh worktree: creates the missing non-default source, test, resource
and compile directories, and writes pom.properties with this worktree's git HEAD.
Why this is lein's answer: with no unaudited code in the configuration, lein's project map is a function of the
config contents, the named files, the environment, ~/.m2 and the root path, and the root enters only by
prefixing relative paths. test_reloc.sh compares moved plans and resulting trees with real lein's: equal.

### Java sources in a new worktree
javac is due there. Its output is reused, not recomputed, only when it is provably lein's: across roots the key holds
the sources by CONTENT (with project.clj, so the javac options, and the JDK, lein, env and plugins), the plan's stamps
check the classpath jars, and the classes were harvested from a lein run in which javac started with an empty compile
directory. Also required: JDK 23+ (no implicit annotation processors), no option starting -proc -processor -A -Xplugin
-sourcepath --module -J @ in any config, and no .java/.class in any other project directory on the classpath (javac
searches them all). The classes are written fresh, so newer than the sources, which is lein's own up-to-date test.
A worktree that was already compiled when the launcher first saw it gives no such run, so the real lein then compiles
once more in the background (nice 19, one at a time): `lein update-in : assoc :compile-path TMP :target-path TMP --
javac`, with TMP in the cache, so lein's own options and classpath and nothing written to the worktree. A failure is
noted in rel/<key>/javac-failed (see javac.log) and not retried for the same inputs.
Java sources may lie inside another classpath folder (src/java in src): everything javac can read there is keyed. Different Java sources: no sibling, lein runs javac.
One leftover of lein is not reproduced: target/<hash>/stale/, a classpath cache its javac step writes for itself.

## Image tool hook (off unless LEINLAUNCH_IMAGE_TOOL or ~/.config/leinlaunch/image-tool names a program)
`TOOL check|start|build PLANFILE IMAGEDIR`, run with the plan's cwd and environment. On a hit: check (exit 0 =
usable, else first stderr line is the reason), then exec start. Otherwise one line "starting from source: reason",
and a detached `nice -n 19 TOOL build` (one per image directory, flock). After a miss the build is started once the
plan is recorded. IMAGEDIR = LEINLAUNCH_IMAGE_HOME (default ~/.cache/leinlaunch-images)/hash(JDK, non -D JVM
options plus clojure.compiler/spec and file.encoding properties, jar paths and identities): no project root.
stand-in.sh is the test double.
