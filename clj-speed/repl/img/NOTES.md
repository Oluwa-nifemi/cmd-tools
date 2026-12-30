# clj-image: interface for the integration

One bash script, `img/bin/clj-image` (bash 3.2, BSD tools; no /proc, taskset or GNU options), plus the sources beside it in `img/`.
The directory `img/` may be copied anywhere as a whole; the script finds the rest relative to itself.
There is nothing to compile beforehand: `build` compiles the tool with the JDK that will run the project.
(`bench/` was written for a Linux sandbox.)

## What the environment must contain
- A full JDK 27 (javac and jar beside java). Which java: --java PATH, else the plan's, else JAVA_HOME, else PATH. A shell shim
  (jenv, asdf) is refused with one line and the start is from source. /usr/bin/java on macOS is resolved with /usr/libexec/java_home.
  Build and start must use the same java and the same JVM options.
- clojure-1.12.7.jar on the class path. Project directories come before all jars, as lein prints them. No wildcards.
- git, optional: with it the image closest to the working tree is chosen, without it the newest.
- stat, cksum, awk, sed, find, mktemp, wc as in macOS. A build needs about 3 GB of memory on the big fixture.
- Variables: CLJ_IMAGE_CACHE (default ~/.cache/clj-image; keep it on a local disk, one per user), CLJ_IMAGE_KEEP (generations kept, 6),
  CLJ_IMAGE_JOBS (simultaneous builds, 2), CLJ_IMAGE_JVM_OPTS (options added to an image start only, not part of the key;
  -Dimg.log=true prints a timeline).

## Build
    cd WORKTREE
    clj-image build --cp-file FILE [--preload nrepl.server,cider.nrepl] [-- JVM-OPTIONS]
    clj-image build --plan PLANFILE            # java, options, class path and directory from the leinlaunch plan
Safe in the background while REPLs run, from several worktrees at once (more than CLJ_IMAGE_JOBS wait). The result is a new directory
CACHE/images/KEY/gen-XXXXXXXX that becomes visible in one step when complete; exit status 0 means published. Units that are unchanged
against the closest image are taken from the machine-wide store, the rest is compiled. Preload defaults to nrepl.server and cider.nrepl
if they are on the class path. Note that building executes the project's top-level forms, like any AOT compilation, and that the
training run starts an nREPL server on a free port for a moment.

## Start
    cd WORKTREE
    clj-image start --cp-file FILE [-- JVM-OPTIONS] -- -i init.clj     # clojure.main arguments after the last --
    clj-image start --plan PLANFILE
    LEINLAUNCH_EXEC=/path/to/img/bin/clj-image                           # called as: clj-image FILE.plan
It execs the JVM (same pid). The project directory is the current directory; .nrepl-port is written by the form as before.
user.clj is loaded, then the preload list, then clojure.main runs with the arguments. It never fails because of the image: without a
usable one it loads from source, with one line on stderr that begins with "clj-image:" and gives the reason.

## As leinlaunch calls an image tool
    clj-image check PLAN CACHE      # exit 0: start would use an image made for these very inputs; else 1, and stderr says why
    clj-image build PLAN CACHE
    clj-image start PLAN CACHE
Plan format 1 (and 2). Records of unknown kinds and additional fields are ignored. With another format number the start uses the lines
it knows and no image, with one line on stderr; a build refuses it. clj-image itself runs bash, system programs and java, no native
program of its own.

## Choosing the image for a worktree
start does it; the caller passes nothing. KEY covers java, tool (content), jars (path, size, mtime, inode), JVM options, preload list, number and relative
position of project directories, language and region of the locale (not its encoding). Worktrees of one project share a KEY, since project directories count only by position.
1. Same KEY, one generation: that one. Several: the one whose recorded git tree state differs from this worktree in the fewest files.
2. None: from source, with this tool's compiler. (With CLJ_IMAGE_PREDICT=1 an image for other jars would be used in part.)
The choice never affects correctness. The JVM compares every input of the build with the image; from the point in the load order at which the
first one that differs was read, everything is loaded from source (DESIGN.md, "The rule").
So: start at once in a new worktree, and run build afterwards in the background when start printed a "clj-image:" line.
Do not wait for a build before the first start.

## After the start
The image is used for the start only. :reload and new project code are read from source. Library files not loaded yet may come from the
image (-Dimg.libs-later=false in CLJ_IMAGE_JVM_OPTS turns that off). java.class.path is set back to project directories plus jars.


## Not tested
The JDK class cache is specific to platform and JDK build, so images cannot be copied between machines.
