package clojure.lang;

import java.util.*;

/** Top-level (def name fn-or-constant) forms as data. A run of consecutive simple defs of a unit is one string that
 *  defs() walks; the fn instance and the metadata map of a var are made when something first looks at them.
 *  Only forms whose evaluation has no effect beyond the var itself are encoded; the compiler emits normal code for others. */
public final class Lz {
  static final int PRIVATE = 1, DYNAMIC = 2, MACRO = 4, FN = 8, CONST = 16, CLASSES = 32;

  /** The next RT.nextID is at least n (see img.Ids). */
  public static Object rawRoot(Var v) { return v.root; }
  public static boolean isLazy(Object r) { return r instanceof LazyRoot || r instanceof Var.Unbound; }
  public static Class<?> inMemory(String name) { return DynamicClassLoader.findInMemoryClass(name); }
  public static void atLeastID(int n) { RT.id.updateAndGet(x -> Math.max(x, n)); }

  // ---- encoding (compiler) ----
  static void putInt(StringBuilder b, int x) {
    if (x >= 0 && x < 0x7FFF) b.append((char) x);
    else b.append((char) 0x7FFF).append((char) (x >>> 16)).append((char) x);
  }
  static void putStr(StringBuilder b, String s) { putInt(b, s.length()); b.append(s); }

  static final class Out {
    final StringBuilder b = new StringBuilder(); boolean classes; int limit = 20000;
    /** The value is one that a load from source would use as it is (a form evaluated without being compiled). Constants of
     *  compiled code pass through emitValue from source too, and change their type there as they do here without this. */
    boolean exact = true;
    /** Mirrors Compiler.ObjExpr.emitValue, so a decoded value equals the one normal compiled code creates. */
    boolean put(Object v) {
      if (v instanceof IObj && !(v instanceof IType) && !(v instanceof IRecord) && RT.count(((IObj) v).meta()) > 0) {
        Object m = Compiler.elideMeta(((IObj) v).meta());
        b.append('^'); if (!put0(m)) return false;
      }
      return put0(v);
    }
    private boolean seq(char tag, ISeq s) {
      b.append(tag); putInt(b, RT.count(s));
      for (; s != null; s = s.next()) if (!put(s.first())) return false;
      return true;
    }
    private boolean put0(Object v) {
      if (v == null) b.append('n');
      else if (v instanceof Boolean) b.append((Boolean) v ? 't' : 'f');
      else if (v instanceof String) { b.append('s'); putStr(b, (String) v); }
      else if (v instanceof Integer) { b.append('i'); putInt(b, (Integer) v); }
      else if (v instanceof Long) {
        long l = (Long) v;
        if (l >= 0 && l < 0x7FFF) b.append('l').append((char) l); else { b.append('q'); putInt(b, (int) (l >>> 32)); putInt(b, (int) l); }
      }
      else if (v instanceof Double) { long l = Double.doubleToRawLongBits((Double) v); b.append('d'); putInt(b, (int) (l >>> 32)); putInt(b, (int) l); }
      else if (v instanceof Character) b.append('c').append((char) (Character) v);
      else if (v instanceof Class) {
        Class c = (Class) v; if (c.isPrimitive()) return false;
        classes = true; b.append('C'); putStr(b, Compiler.destubClassName(c.getName()));
      }
      else if (v instanceof Symbol) { Symbol s = (Symbol) v; if (s.ns == null) b.append('y'); else { b.append('Y'); putStr(b, s.ns); } putStr(b, s.name); }
      else if (v instanceof Keyword) { Symbol s = ((Keyword) v).sym; if (s.ns == null) b.append('k'); else { b.append('K'); putStr(b, s.ns); } putStr(b, s.name); }
      else if (v instanceof IType || v instanceof IRecord || v instanceof Var) return false;
      else if (exact && kind(v) != 0) {    // a type that the generic cases below would change
        char k = kind(v); if (k == '!') return false;
        Object[] a = elements(v); b.append(k); putInt(b, a.length);
        for (Object x : a) if (!put(x)) return false;
      }
      else if (v instanceof IPersistentMap) {
        b.append('m'); putInt(b, ((IPersistentMap) v).count());
        for (Object o : ((Map) v).entrySet()) { Map.Entry e = (Map.Entry) o; if (!put(e.getKey()) || !put(e.getValue())) return false; }
      }
      else if (v instanceof IPersistentVector) return seq('v', RT.seq(v));
      else if (v instanceof PersistentHashSet) return seq('e', RT.seq(v));
      else if (v instanceof ISeq || v instanceof IPersistentList) return seq('L', RT.seq(v));
      else return false;
      return b.length() < limit;
    }
  }

  /** Collections whose type decides how they behave and that stock compiled code turns into others: sorted map T, sorted set U,
   *  map entry E, queue Q, array map too large for RT.map A. 0: not one of them. '!': has a comparator, which is not a constant. */
  static char kind(Object v) {
    if (v instanceof PersistentTreeMap) return ((PersistentTreeMap) v).comp == RT.DEFAULT_COMPARATOR ? 'T' : '!';
    if (v instanceof PersistentTreeSet) return ((PersistentTreeSet) v).comparator() == RT.DEFAULT_COMPARATOR ? 'U' : '!';
    if (v instanceof MapEntry) return 'E';
    if (v instanceof PersistentQueue) return 'Q';
    if (v instanceof PersistentArrayMap && ((PersistentArrayMap) v).count() > 8) return 'A';
    return 0;
  }
  static Object[] elements(Object v) {
    ArrayList<Object> l = new ArrayList<>();
    if (v instanceof IPersistentMap) for (Object o : (IPersistentMap) v) { l.add(((Map.Entry) o).getKey()); l.add(((Map.Entry) o).getValue()); }
    else for (Object o : (Iterable) v) l.add(o);
    return l.toArray();
  }
  public static Object make(Object[] a, char kind) {
    switch (kind) {
      case 'T': return PersistentTreeMap.create(ArraySeq.create(a));
      case 'U': return PersistentTreeSet.create(ArraySeq.create(a));
      case 'E': return MapEntry.create(a[0], a[1]);
      case 'A': return new PersistentArrayMap(a);
      default: PersistentQueue q = PersistentQueue.EMPTY; for (Object x : a) q = q.cons(x); return q;
    }
  }

  // ---- decoding ----
  static final class In {
    final String b; int p;
    In(String b, int p) { this.b = b; this.p = p; }
    int i() { int c = b.charAt(p++); if (c != 0x7FFF) return c; int h = b.charAt(p++); return h << 16 | b.charAt(p++); }
    String s() { int n = i(); String r = b.substring(p, p + n); p += n; return r; }
    long l() { long h = i(); return h << 32 | (i() & 0xFFFFFFFFL); }
    private Object[] a(int n) { Object[] r = new Object[n]; for (int k = 0; k < n; k++) r[k] = read(); return r; }
    Object read() {
      switch (b.charAt(p++)) {
        case 'n': return null;
        case 't': return Boolean.TRUE;
        case 'f': return Boolean.FALSE;
        // strings and symbol names are interned, as the ldc constants of stock class files are (libraries use identical?)
        case 's': return s().intern();
        case 'i': return Integer.valueOf(i());
        case 'l': return Long.valueOf(b.charAt(p++));
        case 'q': return Long.valueOf(l());
        case 'd': return Double.valueOf(Double.longBitsToDouble(l()));
        case 'c': return Character.valueOf(b.charAt(p++));
        case 'C': return RT.classForName(s());
        case 'y': return Symbol.intern(null, s().intern());
        case 'Y': { String n = s().intern(); return Symbol.intern(n, s().intern()); }
        case 'k': return RT.keyword(null, s());
        case 'K': { String n = s(); return RT.keyword(n, s()); }
        case 'm': return RT.map(a(2 * i()));
        case 'v': { int n = i(); Object[] a = a(n);
          switch (n) {   // as Compiler does
            case 0: return Tuple.create(); case 1: return Tuple.create(a[0]); case 2: return Tuple.create(a[0], a[1]);
            case 3: return Tuple.create(a[0], a[1], a[2]); case 4: return Tuple.create(a[0], a[1], a[2], a[3]);
            case 5: return Tuple.create(a[0], a[1], a[2], a[3], a[4]); case 6: return Tuple.create(a[0], a[1], a[2], a[3], a[4], a[5]);
            default: return RT.vector(a);
          } }
        case 'e': { int n = i(); return n == 0 ? PersistentHashSet.EMPTY : PersistentHashSet.create(a(n)); }
        case 'L': return PersistentList.create(Arrays.asList(a(i())));
        case '^': { IPersistentMap m = (IPersistentMap) read(); return ((IObj) read()).withMeta(m); }
        case 'T': case 'U': case 'E': case 'Q': case 'A': { char k = b.charAt(p - 1); return make(a(i()), k); }
        default: throw new IllegalStateException("bad image data at " + (p - 1));
      }
    }
  }

  /** A collection constant of compiled code. */
  public static Object value(String b) { return new In(b, 0).read(); }
  public static Object value(String[] parts) { return value(String.join("", parts)); }

  /** the parts of the encoded form, or null if it has to be emitted as code */
  public static String[] encode(Object v, boolean exact) {
    Out o = new Out(); o.limit = 50_000_000; o.exact = exact;
    if (!o.put(v)) return null;
    int n = (o.b.length() + 19999) / 20000; String[] r = new String[n];
    for (int i = 0; i < n; i++) r[i] = o.b.substring(i * 20000, Math.min(o.b.length(), (i + 1) * 20000));
    return r;
  }

  // ---- running ----
  private static ArrayList<Var> pending = new ArrayList<>();
  private static volatile boolean any;

  /** flags name metaLength meta [constant | fn index] ... */
  public static void defs(LzUnit u, String ns, String blob) {
    Namespace n = Namespace.findOrCreate(Symbol.intern(null, ns));
    In in = new In(blob, 0);
    int end = blob.length();
    ArrayList<Var> made = null;
    while (in.p < end) {
      int f = in.i();
      Var v = n.intern(Symbol.intern(null, in.s()));
      int ml = in.i(), mo = in.p; in.p += ml;
      if ((f & DYNAMIC) != 0) v.setDynamic(true);
      LazyMeta m = new LazyMeta(blob, mo, f);
      if ((f & (FN | CONST)) == 0) { v.setLazyMeta(m); continue; }
      Object root = (f & FN) != 0 ? new LazyRoot(u, in.i()) : in.read();
      if (v.isPlain()) {
        v.setLazyMeta(m); v.setLazyRoot(root);
        if (root instanceof LazyRoot) { if (made == null) made = new ArrayList<>(); made.add(v); }
        else if ((f & CLASSES) != 0) { if (made == null) made = new ArrayList<>(); made.add(v); }
      } else {                                   // watched or validated: the normal sequence
        v.setMeta((IPersistentMap) new In(blob, mo).read());
        v.bindRoot(root instanceof LazyRoot ? u.mk(((LazyRoot) root).i) : root);
        if ((f & MACRO) != 0) v.setMacro();
      }
    }
    if (made != null) synchronized (Lz.class) { pending.addAll(made); any = true; }
  }

  /** Late fns and metadata get their classes from the loader of their unit, as when the unit was loaded, not from the one of the form that
   *  happens to be compiled: the JVM would remember that loader as one that has looked the name up, and then refuses to let the
   *  form define a type of that name (LinkageError, duplicate class definition). */
  private static boolean unitLoader(ClassLoader l) {
    if (l == null || !Compiler.LOADER.isBound() || Compiler.LOADER.deref() == l) return false;
    Var.pushThreadBindings(RT.map(Compiler.LOADER, l)); return true;
  }
  static Object mk(LazyRoot r) {
    boolean bound = unitLoader(r.unit.getClass().getClassLoader());
    try { return r.unit.mk(r.i); } finally { if (bound) Var.popThreadBindings(); }
  }
  static IPersistentMap meta(LazyMeta m, Var v) {
    boolean bound = (m.flags & CLASSES) != 0 && unitLoader(img.Img.appLoader);
    try { return m.decode(v); } finally { if (bound) Var.popThreadBindings(); }
  }

  public static boolean pending() { return any; }
  /** Makes everything that is still pending. Called in the background after start, and before anything that could make
   *  late creation observable (loading code after start, removing a namespace, unmapping a name). */
  public static void forceAll() {
    while (any) {
      ArrayList<Var> l;
      synchronized (Lz.class) { l = pending; }
      for (int i = 0; ; i++) {
        Var v;
        synchronized (Lz.class) { if (i >= l.size()) { if (pending == l) { pending = new ArrayList<>(); any = false; } break; } v = l.get(i); }
        v.force();
      }
    }
  }
  /** A fn that is still pending in any namespace may refer to the var that is about to go: made later, it would
   *  intern a new one of that name. */
  static void beforeUnmap(Namespace n) {
    if (!any) return;
    long t = System.nanoTime(); forceAll();
    if (Boolean.getBoolean("img.log")) System.err.println("beforeUnmap " + n + " " + (System.nanoTime() - t) / 1000 + " us");
  }
}
