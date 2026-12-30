package img;

import clojure.lang.*;
import java.io.*;
import java.util.*;

/** Hook points that the patched clojure.lang classes call. */
public final class Img {
  public interface Hook { /** true if the path was loaded here */ boolean load(String base, boolean first) throws Exception; }
  /** Build only: what the compiler resolved while compiling the current unit. */
  public interface Rec { void var(Var v); void cls(String c); void resource(String name); void nsRead(Namespace n); void noClass(String name); /** a top-level form of the file is done */ void form(String path); }

  public static volatile Hook hook;
  public static volatile Rec rec;
  /** loader that defines the image classes (the application loader) */
  public static ClassLoader appLoader = Img.class.getClassLoader();

  /** start of a delta image: the loader that defines the delta's classes; else null */
  public static ClassLoader deltaLoader;

  /** build: *compile-path* values whose classes are kept here (by class name) instead of being written one file each */
  public static final Map<String, Map<String, byte[]>> sinks = new java.util.concurrent.ConcurrentHashMap<>();

  /** set once the start-up load is complete */
  public static volatile boolean started;

  /** To be called before code is loaded after start (RT.load from source; also meant for Compiler.load): completes the
   *  pending lazy defs, so that none is created against namespaces or classes that the load replaces. */
  public static void beforeLoad() {
    if (started) Lz.forceAll();
  }

  /** Every path given to RT.load so far. */
  public static final Set<String> LOADED = java.util.concurrent.ConcurrentHashMap.newKeySet();
  /** Build only: paths of libs required while the current top-level form is macroexpanded and analysed. */
  public static ArrayList<String> expansion;

  /** The macros of the next form required this lib when it was compiled; a load from source would do so too. */
  public static void need(String base) throws IOException, ClassNotFoundException {
    if (!LOADED.contains(base)) RT.load(base, true);
  }

  /** Replay of what the macros of the next form did to the namespace when it was compiled (Compiler.UnitEmit.needs). */
  public static void alias(String alias, String lib) {
    ((Namespace) CURRENT_NS.deref()).addAlias(Symbol.intern(alias), Namespace.find(Symbol.intern(lib)));
  }
  public static void refer(String sym, String lib, String name) {
    Namespace l = Namespace.find(Symbol.intern(lib));
    Var v = l == null ? null : l.findInternedVar(Symbol.intern(name));
    if (v != null) ((Namespace) CURRENT_NS.deref()).refer(Symbol.intern(sym), v);
  }
  public static void proxied(String cls) throws ClassNotFoundException {
    Var.intern((Namespace) CURRENT_NS.deref(), Symbol.intern(null, cls), RT.classForNameNonLoading(cls));   // as proxy does: no static initialiser runs
  }
  /** specter's macro path interns a var for the form's compiled path, with an empty cell, in the current namespace. */
  static boolean madeBySpecter(Object o) {
    if (o instanceof Namespace) return true;        // the new name itself; needs() sees which
    Object r = o instanceof Var && ((Var) o).sym.getName().startsWith("pathcache") ? ((Var) o).getRawRoot() : null;
    return r != null && (r instanceof Var.Unbound || isCell(r));
  }
  public static boolean isCell(Object r) { return r != null && r.getClass().getName().equals("com.rpl.specter.MutableCell"); }
  public static void specter(String name) {
    Object cell = ((IFn) RT.var("com.rpl.specter.impl", "mutable-cell").deref()).invoke();
    IPersistentMap m = RT.map(Keyword.intern("cljs.analyzer", "no-resolve"), true, Keyword.intern(null, "no-doc"), true, Keyword.intern(null, "private"), true);
    RT.var("clojure.core", "intern").invoke(CURRENT_NS.deref(), Symbol.intern(null, name).withMeta(m), cell);
  }
  /** potemkin's deftype+ and defrecord+ remember the body of each type, and make the type again only if it changed. null without potemkin */
  static Object potemkinTypes() {
    Namespace n = Namespace.find(POTEMKIN); Object v = n == null ? null : n.getMappings().valAt(BODIES);
    return v instanceof Var && ((Var) v).ns == n && ((Var) v).getRawRoot() instanceof Atom ? ((Var) v).getRawRoot() : null;
  }
  private static final Symbol POTEMKIN = Symbol.intern("potemkin.types"), BODIES = Symbol.intern("type-bodies");
  public static IPersistentMap potemkinBodies() { Object a = potemkinTypes(); Object m = a == null ? null : ((Atom) a).deref(); return m instanceof IPersistentMap ? (IPersistentMap) m : null; }
  public static String formText(Object form) { return Form.text(form); }
  private static StringBuilder parts = new StringBuilder();
  /** a string constant of a class is at most 65535 bytes long */
  public static synchronized void part(String s) { parts.append(s); }
  public static synchronized void potemkin(String type, String typeMeta, String body) {
    final String text = parts.append(body).toString(); parts = new StringBuilder();
    Object form = new LazySeq(new AFn() { @Override public Object invoke() { return RT.seq(new Form(text).read()); } });      // read when the type is defined again
    Symbol k = (Symbol) new Form(typeMeta).read();
    ((Atom) potemkinTypes()).swap((IFn) RT.var("clojure.core", "assoc").deref(), k, form);
  }

  /** A record, type, protocol or interface was made that is not the one in the image: whatever was compiled against that is not
   *  linked to it. Looked at after a unit was loaded a second time or for what its macros do. */
  static volatile boolean newType;
  public static void defined(String name) {
    // a fn that is still pending may name the type of the image; made later, it would find this one
    if (started && Lz.pending() && Index.typeName(name)) try { Class.forName(name, false, appLoader); Lz.forceAll(); } catch (ClassNotFoundException | LinkageError e) { }
    if (!newType && Index.typeName(name) && !name.startsWith("compile__stub")) newType = true;
  }

  /** Set when some classes of the image are outdated: the loader that hides them. */
  static volatile ClassLoader hiding;
  /** (Class/forName name) in compiled code */
  public static Class<?> forName(String name) throws ClassNotFoundException {
    ClassLoader h = hiding;
    Class<?> c = Lz.inMemory(name);                       // made in this process, the newest
    if (c != null) return Class.forName(name, true, c.getClassLoader());
    ClassLoader l = h != null ? h : rec != null ? RT.baseLoader() : appLoader;
    if (!started && rec == null) made(Class.forName(name, false, l));
    return Class.forName(name, true, l);
  }
  /** throws if the image has the class, but the file that makes it is not loaded yet */
  private static void made(Class<?> c) throws ClassNotFoundException {
    java.security.ProtectionDomain p = c.getProtectionDomain(); java.security.CodeSource s = p == null ? null : p.getCodeSource();
    String name = c.getName(); int dot = name.lastIndexOf('.');
    boolean image = s != null && s.getLocation() != null && s.getLocation().getPath().endsWith("/image.jar")
        || deltaLoader != null && c.getClassLoader() == deltaLoader && ((Overlay) deltaLoader).fromDelta(name);
    if (image && dot > 0 && !LOADED.contains(name.substring(0, dot).replace('.', '/')))
      throw new ClassNotFoundException(name);
  }
  /** The loader to ask in place of l: the one of the image also finds classes that an edit has outdated, and never those that were made
   *  in this process, which a class loaded from source would find through its own loader. */
  public static ClassLoader visible(ClassLoader l) { ClassLoader h = hiding; return h != null && l == appLoader ? h : l; }
  /** (Class/forName name init loader) and (.loadClass loader name) in compiled code: a loader got from a fn of the image or from a thread of the JDK's
   *  common pool is that of the image */
  public static Class<?> forName(String name, boolean init, ClassLoader l) throws ClassNotFoundException {
    // hiding: the context loader of a start with outdated classes or of a delta image is the image's loader as well
    if (l == null || l != appLoader && l != hiding || rec != null) return Class.forName(name, init, l);
    if (name != null && name.startsWith("[")) return Class.forName(name, init, new DynamicClassLoader(visible(l)));
    Class<?> c = name == null ? null : Lz.inMemory(name);
    if (c == null && !started && name != null) made(Class.forName(name, false, visible(l)));
    return Class.forName(name, init, c != null ? c.getClassLoader() : visible(l));
  }
  public static Class<?> loadClass(ClassLoader l, String name) throws ClassNotFoundException {
    if (l == null || l != appLoader && l != hiding || rec != null) return l.loadClass(name);
    Class<?> c = Lz.inMemory(name);
    if (c == null) { c = visible(l).loadClass(name); if (!started) made(c); }
    return c;
  }
  private static final Set<String> PRIMITIVE = Set.of("boolean", "byte", "char", "short", "int", "long", "float", "double", "void");
  /** (java.io.ObjectInputStream. in) in compiled code. The JDK's asks the loader of the class whose method reads. */
  public static ObjectInputStream objects(InputStream in) throws IOException {
    if (rec != null) return new ObjectInputStream(in);
    return new ObjectInputStream(in) {
      @Override protected Class<?> resolveClass(ObjectStreamClass d) throws IOException, ClassNotFoundException {
        return PRIMITIVE.contains(d.getName()) ? super.resolveClass(d) : forName(d.getName(), false, appLoader);
      }
    };
  }
  /** Before each form that runs: the compiler's position while the source is loaded. Code that a macro leaves to eval at load
   *  time gives its vars this line. Only sets what init() has bound. */
  public static void at(int line, int column) {
    if (Compiler.LINE.getThreadBinding() != null) Compiler.LINE.set(line);
    if (Compiler.COLUMN.getThreadBinding() != null) Compiler.COLUMN.set(column);
  }
  public static void imported(String sym, String cls) throws ClassNotFoundException {
    ((Namespace) CURRENT_NS.deref()).importClass(Symbol.intern(sym), RT.classForNameNonLoading(cls));
  }

  /** Start only: type classes of files that are loaded from source although their type definitions are those of the image. */
  public static Set<String> keep;

  /** Build only: replaces a top-level form before it is compiled: (f source-path form). */
  public static IFn rewrite;
  private static final List<IFn> LATER = new ArrayList<>();
  /** Work without effect on program state (cache warming) that a library does while loading: done in the background after start. */
  public static synchronized Object later(IFn f) { if (rec == null) LATER.add(f); return null; }
  /** Once, when the start-up load is complete: a background thread makes the pending lazy defs and then runs the
   *  deferred work. Anything that loads code before that completes the defs itself (beforeLoad). */
  static synchronized void runLater() {
    List<IFn> l = new ArrayList<>(LATER); LATER.clear();
    long delay = Long.getLong("img.force-delay-ms", 300);
    Thread t = new Thread(() -> {
      try {
        Thread.sleep(delay);
        long s = System.nanoTime();
        Lz.forceAll();
        Boot.log("forced all lazy defs in " + (System.nanoTime() - s) / 1000000 + " ms");
        for (IFn f : l) f.invoke();
      } catch (Throwable e) { }
    }, "clj-image-later");
    t.setDaemon(true); t.setPriority(Thread.MIN_PRIORITY); t.start();
  }

  public static boolean load(String base) throws IOException, ClassNotFoundException {
    boolean first = LOADED.add(base);
    Hook h = hook;
    if (h == null) return false;
    // a load that a macro causes is replayed at run time (need); what the file does is not the macro's doing
    Object outer = Trace.BUILD ? Trace.suspend() : null; long form = Trace.BUILD ? Flow.begin() : 0;
    try { return h.load(base, first); }
    catch (Throwable t) { throw Util.sneakyThrow(t); }
    finally { if (Trace.BUILD) { Trace.resume(outer); Flow.end(form); } }
  }

  static final Var CURRENT_NS = RT.CURRENT_NS;
  static final Var WARN = RT.var("clojure.core", "*warn-on-reflection*");
  static final Var UNCHECKED = RT.var("clojure.core", "*unchecked-math*");
  static final Var DATA_READERS = RT.var("clojure.core", "*data-readers*");

  /** Runs path__init from the image, with the bindings that a load from source would have (Compiler.load also binds
   *  *data-readers*: a file may set! it). */
  public static void init(String base, ClassLoader l) throws ClassNotFoundException {
    Var.pushThreadBindings(RT.mapUniqueKeys(CURRENT_NS, CURRENT_NS.deref(), WARN, WARN.deref(), UNCHECKED, UNCHECKED.deref(),
        DATA_READERS, DATA_READERS.deref(), Compiler.LINE, Compiler.LINE.deref(), Compiler.COLUMN, Compiler.COLUMN.deref()));
    try { LzUnit.load(base.replace('/', '.') + "__init", l); }
    finally { Var.popThreadBindings(); }
  }

  /** Loads the source found on the class path, whatever compiled classes exist. */
  public static boolean loadSource(String base) throws Exception {
    ClassLoader l = RT.baseLoader();
    String f = base + ".clj";
    InputStream in = RT.resourceAsStream(l, f);
    if (in == null) { f = base + ".cljc"; in = RT.resourceAsStream(l, f); }
    if (in == null) return false;
    try (Reader r = new InputStreamReader(in, java.nio.charset.StandardCharsets.UTF_8)) {
      String name = f.substring(1 + f.lastIndexOf('/'));
      if (RT.booleanCast(Compiler.COMPILE_FILES.deref())) Compiler.compile(r, f, name);
      else Compiler.load(r, f, name);
    }
    return true;
  }

  public static FileNotFoundException notFound(String base) {
    return new FileNotFoundException(String.format("Could not locate %s__init.class, %s.clj or %s.cljc on classpath.%s", base, base, base,
        base.contains("_") ? " Please check that namespaces with dashes use underscores in the Clojure file name." : ""));
  }
}
