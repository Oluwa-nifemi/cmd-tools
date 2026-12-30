package img;

import clojure.lang.*;
import java.lang.reflect.*;
import java.util.*;

/** Build only. A file that puts the whole environment into a var when it loads: (def env (into {} (System/getenv))). The file does that
 *  again at every start, so its own state is right; the values matter to compiled code only if a macro, reader or inline function sees
 *  something that comes from them. Counting them as an input at once would make every new terminal a change. So they count from
 *  the moment when code that runs in the compiler looks at a var that can hold anything of them.
 *  What can: vars and references (atoms ..) set or changed by a top-level form during which the environment was read, or a var or
 *  through a function a var that already can; and values whose change nobody reports (Java objects, functions that close over
 *  something, delays). Not: plain functions (what they look at is seen when they run), protocols, other immutable data.
 *  Functions with a closure and Java objects in libraries are not looked at: a library does not know the project's vars, and what the
 *  project sets in a library's vars or references is seen. */
final class Flow {
  static volatile boolean on;
  private static final List<String> waiting = new ArrayList<>();
  private static java.util.function.Consumer<String> to;
  private static volatile long clock, tainted = -1, form;       // tainted: when something was last looked at that can hold it; form: start of the top-level form that runs
  static long begin() { long f = form; form = ++clock; return f; }
  static void end(long outer) { form = outer; }
  /** vars and references that can hold it */ private static final Map<Object, String> set = Collections.synchronizedMap(new IdentityHashMap<>());
  private static volatile String from = "";
  private static final Map<String, Boolean> library = new java.util.concurrent.ConcurrentHashMap<>();
  private static boolean library(String ns) { return library.computeIfAbsent(ns, n -> { java.net.URL u = source(n); return u != null && "jar".equals(u.getProtocol()); }); }

  static synchronized void hold(List<String> names, java.util.function.Consumer<String> then) {
    tainted = ++clock; to = then; waiting.addAll(names); on = true;
  }
  private static java.net.URL source(String ns) {
    String p = clojure.lang.Compiler.munge(ns).replace('.', '/'); ClassLoader l = Thread.currentThread().getContextClassLoader();
    for (String e : new String[] {".clj", ".cljc"}) { java.net.URL u = l instanceof Overlay ? ((Overlay) l).quiet(p + e) : l.getResource(p + e); if (u != null) return u; }
    return null;
  }
  private static final Keyword BUILDERS = Keyword.intern(null, "method-builders");
  static void set(Object o) { if (on && tainted >= form && (o instanceof Var || o instanceof IRef)) set.putIfAbsent(o, from.length() > 400 ? from.substring(0, 400) + " .." : from); }

  static void read(Var v) {
    if (v.ns == null) return;
    String n = v.ns.getName().getName();
    if (n.startsWith("clojure.") || n.startsWith("img.")) return;
    boolean t = set.containsKey(v);
    Object r = Lz.rawRoot(v);
    if (!t && r instanceof IRef) t = set.containsKey(r);
    if (t) { tainted = ++clock; from = v + " < " + (set.get(v) != null ? set.get(v) : set.get(r)); }
    // A delay or Java object may hold something of it that was put there where nothing is reported (realised, or filled by a
    // method, by an earlier form): what this form makes of it counts as made of the environment. Only the value itself is looked
    // at, a collection could be large and read often.
    else if (!(r instanceof IPersistentCollection || r instanceof AFunction || r instanceof MultiFn) && r != null && open(r, n, 0)) {
      tainted = ++clock; from = v + ", whose value can change unseen";
    }
    if (!Trace.compiling()) return;
    if (v.isMacro() && !t) return;
    if (r instanceof IPersistentMap && ((IPersistentMap) r).containsKey(BUILDERS)) return;
    if (r == null || !(t ? !plainFn(r) : open(r, n, 0))) return;
    release(t ? from : v + ", whose value can change unseen");
  }
  private static synchronized void release(String why) {
    if (!on) return;
    on = false; List<String> l = new ArrayList<>(waiting); waiting.clear(); set.clear();
    System.out.println("the environment counts from here: the compiler runs code that looks at " + why);
    for (String s : l) to.accept(s);
  }
  private static boolean plainFn(Object r) { return Lz.isLazy(r) || r instanceof AFunction && !CLOSES.get(r.getClass()); }
  /** the value can become another one while the var stays as it is */
  private static boolean open(Object r, String ns, int depth) {
    if (Lz.isLazy(r) || r == null || r instanceof String || r instanceof Number || r instanceof Boolean || r instanceof Character || r instanceof Keyword || r instanceof Symbol
        || r instanceof IRef && !(r instanceof MultiFn) || r instanceof Class || r instanceof Namespace || r instanceof Var || r instanceof java.util.regex.Pattern || r instanceof Enum || r instanceof UUID) return false;
    if (r instanceof AFunction) return CLOSES.get(r.getClass()) && !library(ns);
    if (r instanceof MultiFn) return false;
    if (depth > 6) return true;
    if (r instanceof IPersistentMap && !(r instanceof IRecord)) {
      for (ISeq s = RT.seq(r); s != null; s = s.next()) { Map.Entry<?, ?> e = (Map.Entry<?, ?>) s.first(); if (open(e.getKey(), ns, depth + 1) || open(e.getValue(), ns, depth + 1)) return true; }
      return false;
    }
    if (r instanceof IPersistentVector || r instanceof IPersistentSet || r instanceof IPersistentList) {
      for (ISeq s = RT.seq(r); s != null; s = s.next()) if (open(s.first(), ns, depth + 1)) return true;
      return false;
    }
    return !library(ns);
  }
  private static final ClassValue<Boolean> CLOSES = new ClassValue<>() {
    @Override protected Boolean computeValue(Class<?> c) {
      for (Field f : c.getDeclaredFields()) if (!Modifier.isStatic(f.getModifiers()) && !f.getName().startsWith("__")) return true;
      return false;
    }
  };
}
