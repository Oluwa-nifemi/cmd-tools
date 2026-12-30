# clj-image: design

Goal: a cold JVM that has every namespace of a large Clojure project loaded as fast as possible, and never runs stale code.

## The rule: exact, or the part before the change
A build loads the project once and numbers what happens: a source is read, its ns form is done, a load is complete, an input
(resource, file, directory listing, environment variable, system property, a class or resource that was looked for and is not there)
is read for the first time. At a start every input is compared by content.
- Nothing differs: everything comes from the image ("exact"). The tool prints nothing.
- Something differs: let t be the first number at which a differing input was read. A unit comes from the image only if its load was
  complete before t. All others are loaded from source, in the usual order. Whatever the changed input can have influenced
  (macro expansions, state, types) happened after t, so nothing has to be predicted.
  A source whose text is the same up to the end of its ns form counts from the end of its ns form: what the ns form loads is before it.
- A build reuses compiled units of an earlier image by exactly the same rule; compiled units have no other name by which they
  could be found (Boot.freshUnits). Inputs that a reused unit read are repeated at the same place in the order.
Another class path, Java, tool version or JVM options: another image; none there: everything from source.

Units that never come from the image, nor what depends on them: one that did not compile; whose class would hold the path of the
worktree; for which a macro looked at the time, the network, a process, or *compile-files*; that was loaded twice; whose file does not
start with ns. Units that come from source alone: a macro changed state while it was expanded (that change is not in the compiled code).
What a macro of another unit takes from such a unit while compiling comes from source too.

CLJ_IMAGE_PREDICT=1 (off by default) adds the older prediction per definition. It can be wrong.

## Pieces
- patched/clojure/lang/*.java: modified copies of classes of Clojure 1.12.7. Only these shadow the ones in clojure.jar.
- java/clojure/lang/{Lz,LzUnit,LazyRoot,LazyMeta}.java: defs as data; the fn instance and the metadata map of a var are made on first
  access inside Var, so no code can see the difference.
- Compiler.UnitEmit: emits the ns__init class. Constants (vars!) are created just before the form that first uses them, in source order.
- java/img/Img.java: hook points. RT.load(path) asks Img.hook first.
- java/img/Index.java: image.idx and the one staleness check. Boot.java: main class for build and start.
- java/img/Reads.java with java/probe (a -javaagent of the build JVM only): notes what is read besides the class path.
- java/img/Trace.java: notes changes of state while something is compiled. The exemptions, with reasons, are at Trace.REPEATED.
- java/img/Flow.java: a read of the whole environment counts from when code run by the compiler can have seen it.
- java/img/Counters.java: a logging library numbers its call sites from a counter; a start goes on where the image ends.
- java/img/Form.java, Img.potemkin, Img.specter: potemkin's deftype+ remembers the body of each type, specter's path interns a var with a cell. The compiled
  unit does both again at the same place, so such units come from the image (test/library_state.sh compares with a load from source).
- clj/img/build.clj: compiles each unit into store/units/, writes image.jar, image.idx. Everything becomes visible by one rename at the end,
  so a build can be killed at any moment (test/kill_build.sh).
- The JDK AOT cache (app.aot) is recorded over img.jar:image.jar:jars, so nearly all classes are pre-loaded and pre-linked.
