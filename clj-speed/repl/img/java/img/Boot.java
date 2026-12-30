package img;

import clojure.lang.*;
import java.io.File;
import java.lang.reflect.*;
import java.net.*;
import java.util.*;

/** java [flags] -cp img.jar:image.jar:JARS img.Boot run|build ARGS...
 *  -Dimg.dirs=project directories in class path order, -Dimg.idx=index, -Dimg.preload=ns,ns (after user). */
public final class Boot {
  static final String SEP = File.pathSeparator;
  static long T0;
  /** Off. On: units after the first change are used too when the traces of the build say that the change cannot have reached
   *  them (Soft, Defs, JarDelta). Faster after edits, and wrong when something influences a unit that the build cannot see. */
  public static final boolean PREDICT = Boolean.getBoolean("img.predict");
  static final boolean LOG = Boolean.getBoolean("img.log");
  static void log(String s) { if (LOG) System.err.println("[img " + (System.currentTimeMillis() - T0) + " ms] " + s); }
  /** also part of the build log */
  static void say(String s) { if (LOG) log(s); else if (Trace.BUILD) System.out.println("clj-image: " + s); }

  /** ns marks a lib as loaded before its body runs, and require removes the namespace when the body throws: a second
   *  require would then do nothing. After a failed preload the libs without a namespace count as not loaded again. */
  public static void forgetFailed() throws Exception {
    Ref libs = (Ref) RT.var("clojure.core", "*loaded-libs*").deref();
    LockingTransaction.runInTransaction(() -> {
      IPersistentSet s = (IPersistentSet) libs.deref(), r = s;
      for (ISeq q = RT.seq(s); q != null; q = q.next()) if (Namespace.find((Symbol) q.first()) == null) r = r.disjoin(q.first());
      if (r != s) libs.set(r);
      return null;
    });
  }
  /** The vars clojure.main binds around everything it runs; (set! *assert* false) in a file needs them. */
  public static IPersistentMap replBindings() {
    Var explain = Var.find(Symbol.intern("clojure.spec.alpha", "*explain-out*"));
    Object[] a = new Object[2 * REPL_VARS.length + (explain == null ? 6 : 8)]; int n = 0;
    if (explain != null) { a[n++] = explain; a[n++] = explain.deref(); }
    for (String s : REPL_VARS) { Var v = RT.var("clojure.core", s); a[n++] = v; a[n++] = s.equals("*print-namespace-maps*") ? Boolean.TRUE : v.deref(); }
    for (String s : new String[]{"*1", "*2", "*3"}) { a[n++] = RT.var("clojure.core", s); a[n++] = null; }
    return RT.mapUniqueKeys(a);
  }
  static final String[] REPL_VARS = {"*ns*", "*warn-on-reflection*", "*math-context*", "*print-meta*", "*print-length*", "*print-level*",
    "*print-namespace-maps*", "*data-readers*", "*default-data-reader-fn*", "*compile-path*", "*command-line-args*", "*unchecked-math*", "*assert*", "*e"};

  /** Puts the project directories in front of the application loader's search path, without opening any jar. */
  static void prepend(String[] dirs) throws Exception {
    ClassLoader app = Boot.class.getClassLoader();
    Field f = app.getClass().getSuperclass().getDeclaredField("ucp");
    f.setAccessible(true);
    Object ucp = f.get(app);
    Field lf = ucp.getClass().getDeclaredField("loaders");
    lf.setAccessible(true);
    Method gl = ucp.getClass().getDeclaredMethod("getLoader", URL.class);
    gl.setAccessible(true);
    @SuppressWarnings("unchecked") ArrayList<Object> loaders = (ArrayList<Object>) lf.get(ucp);
    List<Object> added = new ArrayList<>();
    for (String d : dirs) added.add(gl.invoke(ucp, dirUrl(d)));
    synchronized (ucp) { loaders.addAll(0, added); }
  }

  /** URL with a trailing slash, also when the directory does not exist (yet). */
  public static URL dirUrl(String d) throws Exception {
    String u = new File(d).getAbsoluteFile().toURI().toString();
    return URI.create(u.endsWith("/") ? u : u + "/").toURL();
  }

  public static String env() {
    TreeMap<String, String> m = new TreeMap<>();
    for (String k : System.getProperties().stringPropertyNames())
      if (k.startsWith("clojure.compiler.") || k.equals("clojure.spec.skip-macros")) m.put(k, System.getProperty(k));
    return System.getProperty("java.runtime.version") + "|" + System.getProperty("java.vm.name") + "|" + m;
  }

  public static String[] jars() {
    List<String> r = new ArrayList<>();
    for (String e : System.getProperty("java.class.path").split(SEP))
      if (!e.endsWith("/img.jar") && !e.endsWith("/image.jar")) r.add(e);
    return r.toArray(new String[0]);
  }
  public static String[] dirs() {
    String d = System.getProperty("img.dirs", "");
    return d.isEmpty() ? new String[0] : d.split(SEP);
  }

  static void refine(Index ix, File idx) {
    if (!PREDICT || ix.nstale == 0 || !ix.softPossible || "false".equals(System.getProperty("img.soft"))) return;
    String[] ds = dirs(); File[] fs = new File[ds.length]; for (int i = 0; i < fs.length; i++) fs[i] = new File(ds[i]);
    Soft.refine(ix, new File(idx.getPath().replace(".idx", ".src")), fs, RT.booleanCast(Compiler.getCompilerOption(Compiler.directLinkingKey)));
    log("refined");
  }

  /** build: units of an existing image that are valid for the project directories as they are now */
  public static List<String> freshUnits(File idx) {
    Checked c = check(idx); List<String> r = new ArrayList<>();
    if (c.err != null || c.reject != null) return r;
    refine(c.ix, idx);
    for (int u = 0; u < c.ix.units.length; u++) if (!c.ix.stale[u]) r.add(c.ix.units[u]);
    return r;
  }

  static final class Checked { Index ix; boolean[] stale; Map<String, Integer> byPath; Throwable err; String reject; Edits edits; }

  static Checked nothing() {
    Checked c = new Checked(); c.reject = "no image"; c.ix = new Index(); c.byPath = new HashMap<>(); c.ix.stale = new boolean[0]; c.ix.jarOnly = new boolean[0];
    return c;
  }

  static Checked check(File idx) {
    Checked c = new Checked();
    try {
      Index ix = c.ix = Index.read(idx);
      c.edits = new Edits(ix, dirs());        // before the contents are read: a later edit is reported
      String[] ds = dirs(); File[] fs = new File[ds.length];
      for (int i = 0; i < fs.length; i++) fs[i] = new File(ds[i]);
      c.reject = ix.rejectReason(env(), jars(), ds.length);
      if (c.reject == null) {
        ix.check(fs, Math.max(2, Math.min(8, Runtime.getRuntime().availableProcessors())));
        if (!PREDICT) {
          if (ix.jarProblem != null) c.reject = "changed since the build: " + ix.jarProblem;
          else if (!Arrays.equals(ix.jars, jars())) c.reject = "built for another class path";
        } else if (ix.jarProblem != null || !Arrays.equals(ix.jars, jars())) {
          c.reject = JarDelta.apply(ix, new File(idx.getPath().replace(".idx", ".jix")), jars());
          ix.propagate(ix.own.clone(), new boolean[ix.units.length]);
        }
      }
      c.byPath = new HashMap<>(ix.units.length * 2);
      for (int i = 0; i < ix.units.length; i++) c.byPath.put(ix.units[i], i);
    } catch (Throwable t) { c.err = t; }
    log("checked");
    return c;
  }

  static final boolean LIBS_LATER = !"false".equals(System.getProperty("img.libs-later"));

  /** -Dimg.times=FILE: self time of every unit, in load order (microseconds) */
  static final String TIMES = System.getProperty("img.times");
  static final StringBuilder TB = new StringBuilder(); static long child;
  static boolean timed(Img.Hook h, String base, boolean first) throws Exception {
    long c0 = child, t = System.nanoTime(); child = 0;
    try { boolean r = h.load(base, first); if (!r) { RT.loadStock(base, true); } return true; }
    finally { long d = System.nanoTime() - t; TB.append((d - child) / 1000).append(' ').append(base).append('\n'); child = c0 + d; }
  }

  /** RT.init read data_readers.clj before the project directories were on the path: read them again. */
  static void projectDataReaders() {
    RT.var("clojure.core", "load-data-readers").invoke();
  }

  /** loads the units' __init classes: the application loader, for a delta image the overlay */
  static ClassLoader unitLoader = Img.appLoader;

  static final class RunHook implements Img.Hook {
    final Checked c; volatile boolean boot = true, cut; int fromImage, fromSource; Map<String, String> counters;
    RunHook(Checked c) { this.c = c; }
    public boolean load(String base, boolean first) throws Exception {
      Integer u = c.byPath.get(base);
      if (u == null || (c.ix.flags[u] & Index.STOCK) != 0) {
        log("stock " + base);
        if (!boot) forceFor(base, first);
        return false;
      }
      if (boot && first && !cut && !c.ix.stale[u]) { fromImage++; Img.init(base, unitLoader);
        if (counters != null) { String n = counters.get(base); if (n != null) Counters.atLeast(n); }
        if (base.equals("clj_reload/parse")) CljReload.install(new File(System.getProperty("img.idx").replace(".idx", ".par")), c.ix, dirs());
        return true; }
      // A library file that this process has not loaded yet: same bytes as the jar, which cannot have been edited.
      // Everything it was compiled against is library code too. A second load (:reload) reads the source. Only while nothing
      // is different from what the build saw: the build loaded all other units before it.
      if (!boot && first && c.ix.exact && !cut && c.ix.jarOnly[u] && LIBS_LATER) { log("image " + base); Img.init(base, unitLoader); return true; }
      if (boot) {
        fromSource++;
        // Loaded again, or loaded from source only for what its macros do: later units of the image are linked to the types that
        // the image has. If this load makes others, nothing of the image fits any more.
        if (!cut && (!first || c.ix.soft[u])) {
          boolean before = Img.newType; Img.newType = false;
          try { if (!Img.loadSource(base)) throw Img.notFound(base); }
          finally { if (Img.newType) { cut = true; log("new types in " + base + ": everything later from source"); } Img.newType |= before; }
          return true;
        }
      }
      else log("source " + base);
      if (!boot) forceFor(base, first);
      // a project class file of this name: RT decides between it and the source by their times, as without an image
      for (String d : dirs()) if (new File(d, base + "__init.class").isFile()) return false;
      if (!Img.loadSource(base)) throw Img.notFound(base);
      return true;
    }

    /** Completes the pending lazy defs before a load after start that can redefine something: a reload, or project
     *  code. A library loaded for the first time only adds, and a path that is nowhere loads nothing (libraries probe
     *  for optional namespaces while answering the first request). */
    private static void forceFor(String base, boolean first) {
      for (String ext : new String[] {".clj", ".cljc", "__init.class"}) {
        URL r = RT.baseLoader().getResource(base + ext);
        if (r != null && !(first && "jar".equals(r.getProtocol()))) { Img.beforeLoad(); return; }
      }
    }
  }

  public static void main(String[] args) throws Throwable {
    T0 = java.lang.management.ManagementFactory.getRuntimeMXBean().getStartTime();
    log("main");
    String[] rest = Arrays.copyOfRange(args, 1, args.length);
    if (args[0].equals("build")) {
      // before Var is initialised: without it reads of defs are not recorded, and Soft would trust edits it must not
      System.setProperty("img.build", "true");
      RT.init();
      prepend(dirs());
      Thread.currentThread().setContextClassLoader(new Overlay(Boot.class.getClassLoader()));
      projectDataReaders();
      RT.var("clojure.core", "require").invoke(Symbol.intern("img.build"));
      RT.var("img.build", "main").applyTo(RT.seq(rest));
      return;
    }
    Jars.openAhead(jars());
    // -Dimg.noimage=true: only this program's compiler, every unit from its source
    boolean none = Boolean.getBoolean("img.noimage");
    File idx = new File(System.getProperty("img.idx", "none.idx"));
    Checked[] box = new Checked[1];
    Thread ck = new Thread(() -> box[0] = none ? nothing() : check(idx), "img-check0"); ck.start();
    RT.init();
    log("clojure");
    ck.join();
    Checked c = box[0];
    if (c.err != null || c.reject != null) {     // the start script normally avoids this; correct in any case
      if (!none) System.err.println("clj-image: not used (" + (c.reject != null ? c.reject : c.err) + "); loading from source");
      c.ix = c.ix == null ? new Index() : c.ix; if (c.byPath == null) c.byPath = new HashMap<>();
      if (c.ix.stale == null) { c.ix.stale = new boolean[c.byPath.size()]; c.ix.jarOnly = new boolean[c.byPath.size()]; }
      if (c.ix.soft == null) c.ix.soft = new boolean[c.byPath.size()];
      Arrays.fill(c.ix.jarOnly, false);
      Arrays.fill(c.ix.stale, true);
      c.ix.nstale = Math.max(1, c.ix.stale.length);
    }
    else refine(c.ix, idx);
    if (Boolean.getBoolean("img.all-source")) {   // for measurements: every unit loads from its source
      Arrays.fill(c.ix.jarOnly, false); Arrays.fill(c.ix.stale, true); c.ix.nstale = c.ix.stale.length; c.ix.exact = false; Arrays.fill(c.ix.soft, false);
    }
    prepend(dirs());
    System.setProperty("java.class.path", String.join(SEP, dirs()) + SEP + String.join(SEP, jars()));
    String delta = System.getProperty("img.delta");       // the delta image's directory
    if (c.ix.nstale > 0 || delta != null) {
      Overlay o = new Overlay(Boot.class.getClassLoader());
      if (delta != null) {
        o.delta(new File(delta));
        unitLoader = o;
        Img.deltaLoader = o;
      }
      File cls = new File(idx.getPath().replace(".idx", ".cls"));
      if (cls.exists() && c.ix.units != null) { Set<String> keep = new HashSet<>(); o.stale = Index.staleClasses(cls, c.ix.stale, c.ix.soft, keep); if (!keep.isEmpty()) Img.keep = keep; }
      Thread.currentThread().setContextClassLoader(o); Img.hiding = o;
      if (!none && c.ix.nstale > 0 && (PREDICT || !c.ix.exact)) System.err.println("clj-image: " + c.ix.changedFiles + " changed file(s)" + (PREDICT || c.ix.exact ? "" : c.ix.depGraph ? " (dep graph)" : ", from " + c.ix.cause + " on in load order") + "; " + (c.ix.jarNote == null ? "" : c.ix.jarNote + "; ") + c.ix.nstale + " of " + c.ix.stale.length + " load units from source" + (!PREDICT || c.ix.cause == null ? "" : " (" + c.ix.cause + ")"));
    }
    projectDataReaders();
    RunHook h = new RunHook(c);
    h.counters = Counters.read(new File(idx.getPath().replace(".idx", ".cnt")));
    Img.hook = TIMES == null ? h : (b, f) -> timed(h, b, f);
    Var ns = RT.CURRENT_NS;
    Var.pushThreadBindings(RT.mapUniqueKeys(ns, ns.deref(), Img.WARN, Img.WARN.deref(), Img.UNCHECKED, Img.UNCHECKED.deref()));
    try {
      RT.var("clojure.core", "in-ns").invoke(Symbol.intern("user"));
      try { RT.load("user", false); } catch (java.io.FileNotFoundException e) { if (!e.getMessage().contains(" user.clj ")) throw e; }
      log("user");
      IFn require = RT.var("clojure.core", "require");
      for (String p : System.getProperty("img.preload", "").split(",")) // Only what the image has: the form that follows requires the rest
        if (!p.isEmpty() && (none || c.byPath.containsKey(p.replace('-', '_').replace('.', '/')))) {
        Var.pushThreadBindings(replBindings());
        try { require.invoke(Symbol.intern(p)); }
        // a preload is only for speed: whoever needs the namespace requires it again and sees the error
        catch (Throwable t) { Throwable r = t; while (r.getCause() != null) r = r.getCause(); System.err.println("clj-image: " + p + " could not be loaded ahead: " + String.valueOf(r).replace('\n', ' ')); forgetFailed(); }
        finally { Var.popThreadBindings(); }
      }
    } finally { Var.popThreadBindings(); }
    h.boot = false; Img.keep = null; CljReload.uninstall();
    Img.started = true;
    String report = System.getProperty("img.report");      // for the start script: load units not taken from the image, of all
    if (report != null) try { java.nio.file.Files.writeString(java.nio.file.Path.of(report), h.fromSource + " " + (h.fromSource + h.fromImage) + "\n"); } catch (java.io.IOException x) { log("no report: " + x); }
    if (c.edits != null) c.edits.report();
    Img.runLater();
    if (TIMES != null) { java.nio.file.Files.writeString(java.nio.file.Path.of(TIMES), TB.toString()); Img.hook = h; }
    log("preloaded; units from image " + h.fromImage + ", from source " + h.fromSource);
    Listen.install();
    clojure.main.main(rest);
  }
}
