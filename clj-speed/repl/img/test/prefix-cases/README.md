# Attacks on "exact or prefix"

`bash prefix_cases.sh PATH/TO/img/bin/clj-image [CASE...]` (bash 3.2, BSD tools, the clojure jars in ~/.m2; all projects invented;
all cases together take more than 5 minutes). Exit status 1 while any case is STALE. "today" is branch d with its own
fix for reload_while_loading and without the prefix rule (per-definition prediction): the rule was not implemented here, so
"repair" is reasoning unless it says "prototype".

## Counterexamples, each with the smallest addition to the rule that repairs it

| case | today | what goes wrong | smallest addition |
|---|---|---|---|
| expansion_effect, expansion_effect_rebuild, expansion_intern | STALE | an image unit is compiled code: what its expansion wrote does not happen. With _rebuild the image is EXACT and still wrong (b compiled after a was run from the store) | such a unit always loads from source, at start and in the build's cached branch, keeping the image's type classes; nothing is cut (below) |
| reload_while_loading (no edit) | ok (fixed) | a second load of an image unit during the start was a no-op | a load that is not the first evaluates the source (Boot.RunHook.load; build.clj cached branch) |
| reload_types (no edit) | STALE | the same, one step on: the reload makes new classes and protocol interfaces, units loaded LATER from the image are linked to the first ones | a non-first load that defines a class (deftype, defrecord, defprotocol, definterface, gen-class) cuts: every later first load is from source, and the build reuses nothing after it |
| file_read, load_file, env_var, listed_dir | STALE | inputs that are not recorded | record them at first read: files opened by path, load-file, environment reads, java.io directory listings |
| java_write, inline_write, reader_write | STALE | a write at compile time that Trace does not see: a Java collection, an :inline fn, a data reader | inline fns and data readers: run them under Trace like a macro. Java collections and fields: none; document it |
| class_appears | STALE (a bug today) | a class file newer than the source appears in a project dir (target/classes); source loads the class, but the Overlay refuses every stale name, the one on disk too | Overlay.loadClass lets a project directory's file of a stale name through |
| lazy_class | STALE (stock AOT too) | a source unit redefines a type of a prefix unit; prefix fns not yet run stay linked to the first class, where source links them on first call | accept, as with stock AOT: nothing earlier can be cut |
| class_probe (no edit) | STALE (stock AOT too) | every image class is visible before its unit is loaded | hide classes of units not yet loaded (a lookup on every class load), or accept what stock AOT does |

## Expansion writes: replay, load that unit from source, or cut

**Which writes are harmful.** A write during a macro expansion to state that was born before the outermost expansion (a
registry atom, a var or namespace that is interned into). Writes to what the expansion itself made are harmless.
Trace.changed() is called by the patched AReference (metadata), Atom, Ref, Volatile, Agent, Var, Namespace and MultiFn, for
project AND library code (it must: see the numbers). It does not see Java collections or fields, system properties or files,
nor anything outside macroexpansion (:inline, data readers). It does not know the target's age today: that takes a
born() call in the constructors (done only in a throwaway measurement copy).

**Big fixture** (2026 units in load order; instrumented full build). After dropping the tool's own recording atoms and
riddley's local counters (29,304 of 29,669 recorded writes), units with a write to earlier state:

| what | units | project units | first at position | verdict |
|---|---|---|---|---|
| clojure.core.memoize caches (core.async go) | 54 | 50 | 39 | a cache: exempt by stack frame (heuristic) |
| proxy interns its class-name var | 29 | 0 | 7 | compiler bookkeeping: exempt |
| require / import inside expansion | 4 + 1 | 0 | 39 | already replayed by the tool |
| potemkin type-bodies registry (deftype+) | 17 | 0 | 11 | harmful in general |
| specter interns a helper var | 2 | 0 | 171 | harmful in general |

(categories overlap; compile-if class checks are another cache.) Harmful: **18 units, all libraries** (manifold, aleph,
specter, ubergraph, clj-http), the first at position 11.

- **Replay the write**: no. The written values and functions exist only while expanding.
- **Cut at the first such unit**: no. Position 11 of 2026 leaves no image. Even after a smarter filter it is one library away from that.
- **That unit always from source**: yes. Its expansion runs again, and what it writes is a function of what was loaded
  before, which the rule keeps equal. Verified with a prototype (IMG_SOURCE_UNITS marks units soft-stale without spreading):
  expansion_effect gives [:a]; source_unit_types (deftype, defrecord, defprotocol, extend of that unit used by a later image
  unit) is right; the big fixture with the 18 units from source gives the same output as the image on a manifold, ubergraph,
  clj-http probe. Cost there: 16 and 21 s instead of 12 s (two runs each, 2 cores): not small, not tuned.

What it needs, found by trying to break it:
1. **Type classes must stay the image's.** Later image units are linked to them. That is Img.keep (DynamicClassLoader.defineClass,
   filled by Index.staleClasses for soft units). If the soft path goes away, keep has to survive it.
2. **A type name that differs per process** (gensym_type: a gensym'd deftype) is not in keep: the prototype answers false where
   source says true. Repair: after such a unit has loaded from source, compare the type names it defined with the image's for that
   unit; on any difference, cut there.
3. In the build the cached classes are in Overlay.pending, not in Img.appLoader, where keep looks them up now (read, not run).
4. Later image units may call its fns directly (direct linking) and run the image's copy: same source, same behaviour (reasoned).
5. A memoize exemption is wrong if a later source unit gets a cache miss where the build had a hit and the state read
   has changed in between (reasoned).

## Right only if

| case | today | what it has to do |
|---|---|---|
| nested_child | STALE | "after" = every unit whose load ENDS after the changed unit's load STARTS; build.clj's order is finish order, so start events must be recorded |
| thread_load | STALE | the same with one clock for all threads (not the loading thread's stack) |
| stale_class | STALE | classes of units loaded from source cannot be found by the application loader or the AOT cache |
| thread_binding | STALE | as nested_child: a unit loaded by another thread sees a binding the changed unit made (it ends first) |
| listed_resource_dir | ok | a source-only unit counts as changed (cut), since no dependency edges remain to carry it |

## Right as stated

enclosing, user_tail (the enclosing unit ends after the changed one starts; user.clj the same); memo_resource (an input counts
at its first read); registry, hidden_refer, count_refers (cut at the changed unit); cljc_shadowed, resource_appears, file_deleted
(negative lookups stay recorded, at their first time); lazy_after_suffix (lazy defs keep the var they were compiled against).
The STALE ones of these today are what the rule fixes.
Also right, and ok today: readers_changed, readers_added, readers_jar (data_readers.clj/.cljc changed, added, in a jar);
jar_shadowed, dir_shadowed (a new project file shadows a namespace); suffix_extends (a source unit extends a protocol, adds a
method, alters a root, implements an interface and repeats a proxy of the prefix); suffix_spec; lazy_values (delay, lazy-seq,
memoize, fn bodies first forced after the suffix ran). thread_parallel (two threads loading at once) is STALE today and right
under the rule.

No case for gen-class: under plain source (gen-class) makes nothing, so there is no source behaviour to compare a subclass with.

## Reasoned about, no runnable case
- Same prefix, different state: time, random UUIDs, load order from unsorted directory listings (File.list differs between file
  systems and worktrees) or from which thread wins.
- Code that branches on `*compile-files*` differs between build and source (as with stock AOT).
- A background build while files change: build.clj marks a unit whose recorded inputs moved (`moved?`); the unrecorded inputs
  above are not covered.
- An image built in another worktree: paths baked into classes are detected (`holds-path?`, the unit becomes source-only, see
  listed_resource_dir); what was read from that worktree by path is not.

Values of the whole environment (img/java/img/Flow.java): env_delay (realised by one form, taken out by the next) and env_javamap
(a java.util map filled by interop) were stale; a form that reads a var with a delay or Java object of the project now counts as
one that read the environment. env_promise (through a closure) was right already.
