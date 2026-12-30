package img;

import clojure.asm.*;
import java.util.*;
import java.util.concurrent.ConcurrentHashMap;

/** Build only: notes which fns of project code run while compiling (see Soft). Only the classes used inside the build process
 *  are changed; the class files written are not. */
public final class Trace {
  /** classes that ran since the current unit began */
  public static volatile Set<String> ran = ConcurrentHashMap.newKeySet();
  public static volatile boolean on;
  /** constant, so that Var pays nothing for it in a normal process */
  public static final boolean BUILD = Boolean.getBoolean("img.build");
  public static void read(clojure.lang.Var v) { if (Flow.on) Flow.read(v); if (!ALONE.isEmpty() && ALONE.contains(v.ns) && compiling()) ran.add("$" + name(v));
    if (v.ns == clojure.lang.RT.CLOJURE_NS && WRITERS.contains(v.sym.getName()) && expanding() && !core()) java(v.sym.getName()); if (Boot.PREDICT) ran.add("=" + v.ns.getName().getName() + "/" + v.sym.getName()); }
  /** namespaces of units that are always loaded from source: what a macro takes from them can be different each time (a gensym) */
  static final Set<clojure.lang.Namespace> ALONE = ConcurrentHashMap.newKeySet();
  public static void alone(clojure.lang.Namespace n) { ALONE.add(n); }
  private static final Set<String> WRITERS = Set.of("conj!", "assoc!", "dissoc!", "disj!", "pop!", "aset", "aset-int", "aset-long", "aset-double", "aset-boolean", "aset-byte", "aset-char", "aset-short", "aset-float");
  /** into, set and the like of Clojure itself fill their own collections */
  private static boolean core() {
    String c = first(n -> n.startsWith("java.") || n.startsWith("img.Trace") || n.startsWith("clojure.lang."));
    return c == null || c.startsWith("clojure.core$") || c.startsWith("clojure.tools.analyzer.");
  }
  /** The class of the innermost frame that skip does not pass over: the frames of getStackTrace (reflective ones too), but
   *  only as deep as the answer. A whole stack trace of the compiler costs far more than what is asked. */
  private static final StackWalker FRAMES = StackWalker.getInstance(StackWalker.Option.SHOW_REFLECT_FRAMES);
  private static String first(java.util.function.Predicate<String> skip) {
    return FRAMES.walk(s -> s.map(StackWalker.StackFrame::getClassName).filter(skip.negate()).findFirst().orElse(null));
  }
  /** The callers, nearest first, read only as far as they are asked for: while files require each other the stack has
   *  thousands of frames, and this runs at every change of state and every file. */
  private static final StackWalker WALK = StackWalker.getInstance();
  static <R> R frames(java.util.function.Function<Iterator<StackWalker.StackFrame>, R> f) { return WALK.walk(st -> f.apply(st.iterator())); }
  public static long millis() { Reads.time(); return System.currentTimeMillis(); }
  public static long nanos() { Reads.time(); return System.nanoTime(); }
  /** true in the build and false when the source is loaded: what a file makes of it cannot come from the image */
  public static void compileFlag() {
    String c = first(n -> n.startsWith("java.") || n.startsWith("img.Trace") || n.equals("clojure.lang.Var"));
    if (c != null && !c.startsWith("clojure.lang.") && !c.startsWith("clojure.core$") && !c.startsWith("img.")) ran.add("$*compile-files*");
  }
  static boolean expanding() { return !EXPANDING.get().isEmpty(); }
  /** a name looked up in a namespace and not found: defining it later could change what a macro expanded to */
  public static void miss(clojure.lang.Namespace n, clojure.lang.Symbol s) { if (Boot.PREDICT) ran.add("?" + n.getName().getName() + "/" + s.getName()); }
  public static void ran(String cls) { ran.add(cls); }
  /** a var found by name: the compiler or a macro may have used anything about it (see Defs) */
  public static void hit(clojure.lang.Var v) { if (Boot.PREDICT && v.ns != null) ran.add("^" + name(v)); }

  // ---- macro expansion: which macros change state, define, or read the metadata of vars ----
  private static final ThreadLocal<ArrayList<String>> EXPANDING = ThreadLocal.withInitial(ArrayList::new);
  private static String name(clojure.lang.Var v) { return v.ns.getName().getName() + "/" + v.sym.getName(); }
  /** The compiler reads, expands and analyses a form of the current file: nothing of this happens again when the compiled code runs.
   *  Not while the form is evaluated, and not in a file that is loaded meanwhile (suspend). */
  public static void compileBegin() { if (BUILD) { main = Thread.currentThread(); EXPANDING.get().add(FORM); depth = EXPANDING.get().size(); } }
  public static void compileEnd() { if (BUILD) { ArrayList<String> s = EXPANDING.get(); s.remove(s.size() - 1); depth = s.size(); if (s.isEmpty()) MADE.get().clear(); } }
  private static final String FORM = "the compiler";
  private static volatile Thread main; private static volatile int depth;
  public static long formBegin() { return Flow.begin(); }
  public static void formEnd(long outer) { Flow.end(outer); }
  static boolean compiling() { return !EXPANDING.get().isEmpty() || depth > 0 && Thread.currentThread() != main; }
  public static void expanding(clojure.lang.Var v) { String n = name(v); if (Boot.PREDICT) ran.add("!" + n); ArrayList<String> s = EXPANDING.get(); s.add(n); if (Thread.currentThread() == main) depth = s.size(); }
  public static void expanded(Object result) {
    ArrayList<String> s = EXPANDING.get(); String m = s.remove(s.size() - 1);
    if (Thread.currentThread() == main) depth = s.size();
    if (s.isEmpty()) MADE.get().clear();
    if (Boot.PREDICT && !m.startsWith("clojure.")) symbols(result, m);
  }
  /** ":macro" when an expansion is just (defn x ..) for the x the form names, ";macro" when it is anything else */
  public static void definer(clojure.lang.Var v, clojure.lang.ISeq form, Object r) {
    if (!Boot.PREDICT) return;
    Object x = clojure.lang.RT.second(form), h = r instanceof clojure.lang.ISeq ? clojure.lang.RT.first(r) : null;
    boolean d = x instanceof clojure.lang.Symbol && h instanceof clojure.lang.Symbol && ((clojure.lang.Symbol) h).getName().startsWith("defn")
        && ((clojure.lang.Symbol) h).getName().length() <= 5 && (((clojure.lang.Symbol) h).getNamespace() == null || "clojure.core".equals(((clojure.lang.Symbol) h).getNamespace()))
        && x.equals(clojure.lang.RT.second(r));
    ran.add((d ? ":" : ";") + name(v));
  }
  /** "+macro name" for every name in an expansion (it may be another macro's); a definition counts as changing state */
  private static void symbols(Object x, String m) {
    if (x instanceof clojure.lang.Symbol) {
      String n = ((clojure.lang.Symbol) x).getName(); ran.add("+" + m + " " + n);
      if (n.startsWith("def") && !n.startsWith("default") || n.equals("intern") || n.equals("declare")) ran.add("&" + m);
    } else if (x instanceof clojure.lang.ISeq || x instanceof clojure.lang.IPersistentCollection) {
      for (clojure.lang.ISeq q = clojure.lang.RT.seq(x); q != null; q = q.next()) symbols(q.first(), m);
    } else if (x instanceof Map.Entry) { symbols(((Map.Entry<?, ?>) x).getKey(), m); symbols(((Map.Entry<?, ?>) x).getValue(), m); }
  }
  /** an Atom, Ref, Var, namespace .. changes: every macro being expanded did it */
  public static void changed() { ArrayList<String> s = EXPANDING.get(); if (!s.isEmpty()) ran.add("*" + s.get(s.size() - 1)); }
  /** the same for one object: one that this expansion made itself is nobody else's state */
  public static void changed(Object o) {
    if (Flow.on) Flow.set(o);
    ArrayList<String> s = EXPANDING.get();
    if (s.isEmpty()) {
      // another thread, while the build's own waits for an expansion or goes on with it
      if (depth > 0 && Thread.currentThread() != main && !quiet()) { ran.add("*another thread"); where(o, "another thread"); }
      return;
    }
    if (MADE.get().containsKey(o)) return;
    // what the compiler itself does to the current namespace and its vars is what the compiled code does again
    boolean own = o == clojure.lang.RT.CURRENT_NS.deref() || o instanceof clojure.lang.Var && ((clojure.lang.Var) o).ns == clojure.lang.RT.CURRENT_NS.deref();
    if (own && s.get(s.size() - 1) == FORM) return;
    if (o instanceof clojure.lang.Ref && o == clojure.lang.RT.var("clojure.core", "*loaded-libs*").deref()) return;   // the load itself is repeated (Img.need)
    // the class that proxy makes, and the var that it interns in the current namespace for it: repeated by Img.proxied
    if (own && s.get(s.size() - 1).equals("clojure.core/proxy")) return;
    if (own && s.get(s.size() - 1).equals("com.rpl.specter/path") && Img.madeBySpecter(o)) return;      // repeated by Img.specter
    if (s.get(s.size() - 1).startsWith("potemkin.types/def") && o == Img.potemkinTypes()) return;                                                  // repeated by Img.potemkin
    if (recomputed(o instanceof clojure.lang.Delay)) return;
    ran.add("*" + s.get(s.size() - 1));
    where(o, s.get(s.size() - 1));
  }
  public static void notRepeated(String macro) { ran.add("*" + macro); }
  /** the build itself, and compliment (completion), which fills a cache of members of classes in a thread that it starts when it loads */
  private static boolean quiet() {
    return frames(it -> {
      while (it.hasNext()) {
        String c = it.next().getClassName();
        if (!c.startsWith("java.") && !c.startsWith("img.Trace") && !c.startsWith("clojure.lang.") && !c.startsWith("clojure.core$swap_") && !c.startsWith("clojure.core$reset_")) return c.startsWith("img.") || c.startsWith("compliment.");
      }
      return false;
    });
  }
  private static void where(Object o, String m) {
    if (WHERE) {
      StringBuilder b = new StringBuilder("@@" + m + " " + (o instanceof String ? o : o.getClass().getSimpleName())); int n = 0;
      for (StackTraceElement e : Thread.currentThread().getStackTrace())
        if (!e.getClassName().startsWith("img.") && !e.getClassName().startsWith("java.") && !e.getClassName().startsWith("clojure.lang.") && n++ < 6) b.append(" < ").append(e.getClassName());
      ran.add(b.toString());
    }
  }
  /** Changes that need no repetition, by who makes them and for whom:
   *  - tools.analyzer (core.async's go) memoizes what reflection says about classes, and timbre whether its patterns match a
   *    namespace name: missing, it is computed again, with the same result as long as the classes and settings are the same, and
   *    units after a change of those are not used;
   *  - timbre numbers its log calls: the image notes how far, and a start goes on from there (Counters);
   *  - telemere does the same with the counter of encore's signals;
   *  - riddley gives each local it registers while it walks a form a number that nothing outside that walk sees;
   *  - clj-otel memoizes whether a class exists: computed again, with the same result for the same class path;
   *  - a spec looks up the specs it is made of when it is first used (checking a macro call) and keeps them in a delay. */
  private static final String[][] REPEATED = {{"clojure.core.memoize", "clojure.tools.analyzer."},
      {"taoensso.encore$fmemoize", "taoensso.timbre$"}, {"taoensso.encore.Counter", "taoensso.timbre$log_BANG_"},
      {"taoensso.encore.Counter", "taoensso.encore.signals$filter_call"}, {"riddley.compiler$", ""}, {"clojure.core$memoize", "steffan_westcott.clj_otel.util$class_exists"}};
  private static boolean recomputed(boolean delay) {
    return frames(it -> {
      String[] by = null;
      while (it.hasNext()) {
        String c = it.next().getClassName();
        if (c.startsWith("clojure.lang.") || c.startsWith("java.") || c.startsWith("img.") || c.startsWith("clojure.core$swap_BANG_") || c.startsWith("clojure.core$reset_BANG_")
            || c.startsWith("clojure.core$deref") || c.startsWith("clojure.core$force")) continue;
        if (by == null) { if (delay && c.startsWith("clojure.spec.alpha$")) return true; for (String[] r : REPEATED) if (c.startsWith(r[0])) by = r; if (by == null) return false; }
        else if (!c.startsWith(by[0])) { for (String[] r : REPEATED) if (r[0].equals(by[0]) && c.startsWith(r[1])) return true; return false; }
      }
      return false;
    });
  }
  /** a namespace gets a name: for the current one the compiled code does it again (Compiler.UnitEmit.needs) */
  public static void mapped(clojure.lang.Namespace n) { if (n != clojure.lang.RT.CURRENT_NS.deref()) changed(n); }
  static final boolean WHERE = Boolean.getBoolean("img.trace-state");
  private static final ThreadLocal<IdentityHashMap<Object, Object>> MADE = ThreadLocal.withInitial(IdentityHashMap::new);
  static boolean isMade(Object o) { return o != null && MADE.get().containsKey(o); }
  public static void made(Object o) { if (!EXPANDING.get().isEmpty()) MADE.get().put(o, o); }
  public static void meta(clojure.lang.Var v) {
    if (!Boot.PREDICT || EXPANDING.get().isEmpty()) return;
    String k = "~" + name(v);
    if (ran.contains(k)) return;
    for (StackTraceElement e : Thread.currentThread().getStackTrace())     // go reads all; it keeps the symbols only
      if (e.getClassName().startsWith("clojure.tools.analyzer.")) return;
    ran.add(k);
  }
  public static Object suspend() {
    Object[] s = {EXPANDING.get(), MADE.get()}; EXPANDING.set(new ArrayList<>()); MADE.set(new IdentityHashMap<>());
    if (Thread.currentThread() == main) depth = 0;
    return s;
  }
  @SuppressWarnings("unchecked") public static void resume(Object s) { EXPANDING.set((ArrayList<String>) ((Object[]) s)[0]); MADE.set((IdentityHashMap<Object, Object>) ((Object[]) s)[1]);
    if (Thread.currentThread() == main) depth = EXPANDING.get().size(); }

  // ---- changes to java objects, which no Clojure reference sees ----
  private static final Set<String> MUTATORS = Set.of("put", "putAll", "putIfAbsent", "compute", "computeIfAbsent", "computeIfPresent", "merge", "replace", "replaceAll",
      "remove", "removeAll", "removeIf", "retainAll", "clear", "add", "addAll", "addFirst", "addLast", "set", "offer", "push", "pop", "poll", "setProperty", "clearProperty",
      "getAndSet", "getAndAdd", "getAndIncrement", "incrementAndGet", "addAndGet", "decrementAndGet", "getAndDecrement", "compareAndSet", "increment", "updateAndGet", "getAndUpdate",
      "accumulateAndGet", "getAndAccumulate", "lazySet");
  /** A call of such a method while something is compiled. Whether the object is the expansion's own is not known: taken as a change. */
  public static void java(String what) { if (!EXPANDING.get().isEmpty() && !recomputed(false)) { String m = EXPANDING.get().get(EXPANDING.get().size() - 1); ran.add("*" + m); where(what, m); } }
  private static final Set<String> TEXT = Set.of("append", "write", "insert", "setLength", "deleteCharAt", "setCharAt", "reverse", "delete", "print", "println");
  private static boolean mutable(Object o) {
    return o instanceof Collection && !(o instanceof clojure.lang.IPersistentCollection) || o instanceof Map && !(o instanceof clojure.lang.IPersistentMap)
        || o != null && o.getClass().getName().startsWith("java.util.concurrent.atomic.");
  }
  private static boolean text(Object o) { return o instanceof Appendable; }
  public static Object invokeInstanceMethod(Object o, String name, Object[] args) {
    if (TEXT.contains(name) && text(o)) java(o.getClass().getName() + "." + name);
    if (MUTATORS.contains(name) && mutable(o)) java(o.getClass().getName() + "." + name);
    return clojure.lang.Reflector.invokeInstanceMethod(o, name, args);
  }
  public static Object invokeStaticMethod(Class<?> c, String name, Object[] args) {
    if (c == clojure.lang.RT.class && name.equals("aset") || c == java.lang.reflect.Array.class && name.startsWith("set")) java(name);
    return clojure.lang.Reflector.invokeStaticMethod(c, name, args);
  }
  public static Object invokeStaticMethod(String c, String name, Object[] args) throws Exception { return invokeStaticMethod(clojure.lang.RT.classForName(c), name, args); }
  public static Object invokeNoArgInstanceMember(Object o, String name, boolean requireField) {
    if (MUTATORS.contains(name) && mutable(o)) java(o.getClass().getName() + "." + name);
    return clojure.lang.Reflector.invokeNoArgInstanceMember(o, name, requireField);
  }
  /** The class as the build process uses it; the class file written is not changed. */
  public static byte[] forBuild(final String cls, byte[] b) {
    if (on) b = instrument(cls, b);
    final boolean[] hit = {false}, type = {false}; final String[] self = {null};
    ClassReader r = new ClassReader(b);
    ClassWriter w = new ClassWriter(r, 0);
    r.accept(new ClassVisitor(Opcodes.ASM6, w) {
      @Override public void visit(int v, int acc, String name, String sig, String sup, String[] itf) {
        self[0] = name; if (itf != null) for (String x : itf) if (x.equals("clojure/lang/IType")) type[0] = true;
        super.visit(v, acc, name, sig, sup, itf);
      }
      @Override public MethodVisitor visitMethod(int acc, String name, String desc, String sig, String[] ex) {
        MethodVisitor m = super.visitMethod(acc, name, desc, sig, ex);
        final boolean ctor = name.equals("<init>");
        return m == null ? null : new MethodVisitor(Opcodes.ASM6, m) {
          @Override public void visitMaxs(int stack, int locals) { super.visitMaxs(stack + 1, locals); }
          @Override public void visitFieldInsn(int op, String owner, String n, String d) {      // set! of a mutable field of a deftype
            if (op == Opcodes.PUTFIELD && (!owner.equals(self[0]) && (owner.indexOf('$') < 0 || owner.startsWith("java")) || type[0] && !ctor && !n.startsWith("__"))) {
              hit[0] = true; super.visitLdcInsn(owner + "." + n);
              super.visitMethodInsn(Opcodes.INVOKESTATIC, "img/Trace", "java", "(Ljava/lang/String;)V", false);
            }
            super.visitFieldInsn(op, owner, n, d);
          }
          @Override public void visitMethodInsn(int op, String owner, String n, String d, boolean itf) {
            if (op == Opcodes.INVOKESTATIC && owner.equals("clojure/lang/Reflector") && (n.equals("invokeInstanceMethod") || n.equals("invokeNoArgInstanceMember") && d.contains("Z)"))) {
              hit[0] = true; owner = "img/Trace";
            } else if (op == Opcodes.INVOKESTATIC && owner.equals("clojure/lang/Reflector") && n.equals("invokeStaticMethod")) {
              hit[0] = true; owner = "img/Trace";
            } else if (op == Opcodes.INVOKESTATIC && owner.equals("java/lang/System") && (n.equals("currentTimeMillis") || n.equals("nanoTime"))) {
              hit[0] = true; owner = "img/Trace"; n = n.equals("nanoTime") ? "nanos" : "millis";
            } else if (owner.startsWith("java/util/") && MUTATORS.contains(n) || op == Opcodes.INVOKESTATIC && owner.equals("clojure/lang/Reflector") && n.startsWith("set") || op == Opcodes.INVOKESTATIC && owner.equals("clojure/lang/RT") && n.equals("aset")
                || TEXT.contains(n) && (owner.startsWith("java/lang/StringBu") || owner.equals("java/lang/Appendable") || owner.startsWith("java/io/") && !owner.endsWith("Reader")) || owner.equals("java/lang/System") && n.endsWith("Property") && !n.startsWith("get")) {
              hit[0] = true; super.visitLdcInsn(owner + "." + n);
              super.visitMethodInsn(Opcodes.INVOKESTATIC, "img/Trace", "java", "(Ljava/lang/String;)V", false);
            }
            super.visitMethodInsn(op, owner, n, d, itf);
          }
        };
      }
    }, 0);
    return hit[0] ? w.toByteArray() : b;
  }

  public static byte[] instrument(final String cls, byte[] b) {
    ClassReader r = new ClassReader(b);
    ClassWriter w = new ClassWriter(r, 0);
    r.accept(new ClassVisitor(Opcodes.ASM6, w) {
      @Override public MethodVisitor visitMethod(int acc, String name, String desc, String sig, String[] ex) {
        MethodVisitor m = super.visitMethod(acc, name, desc, sig, ex);
        if (m == null || name.startsWith("<") || (acc & (Opcodes.ACC_ABSTRACT | Opcodes.ACC_NATIVE)) != 0) return m;
        return new MethodVisitor(Opcodes.ASM6, m) {
          // The compiler's own numbers, not computed again: ASM derives them from the stack map frames when a class is
          // read back, counting a long or double that is on the stack at a frame as one slot instead of two.
          @Override public void visitMaxs(int stack, int locals) { super.visitMaxs(Math.max(stack, 1), locals); }
          @Override public void visitCode() {
            super.visitCode(); super.visitLdcInsn(cls);
            super.visitMethodInsn(Opcodes.INVOKESTATIC, "img/Trace", "ran", "(Ljava/lang/String;)V", false);
          }
        };
      }
    }, 0);
    return w.toByteArray();
  }
}
