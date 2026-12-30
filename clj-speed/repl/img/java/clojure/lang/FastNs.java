package clojure.lang;

import java.util.*;

/** clojure.core/refer and require for compiled namespaces. The compiler emits a call here, with the value of the var and
 *  the evaluated arguments, where stock code would apply that value. Only if the value (and that of every var the stock
 *  fn would call through its var) is the original one, and the arguments have a shape whose behaviour is reproduced
 *  here exactly, is the work done in Java; anything else is applied as before, and nothing has been changed by then.
 *
 *  refer: stock builds (ns-publics lib), a filtered copy of all mappings, and then refers one var at a time. Here the
 *  publics are taken from the mappings in the same iteration order and added with one compare-and-set.
 *  require: for a lib that is already loaded, :as and :refer are all that load-lib does. */
public final class FastNs {
  private static Var REFER, REQUIRE, LOAD_LIB, LOAD_LIBS, VERBOSE, LOADED_LIBS;
  private static Object refer0, require0, loadLib0, loadLibs0;

  static final Keyword AS = kw("as"), REFER_K = kw("refer"), ONLY = kw("only"), EXCLUDE = kw("exclude"),
      RENAME = kw("rename"), ALL = kw("all");
  private static Keyword kw(String s) { return Keyword.intern(null, s); }
  private static Var core(String s) { return Var.intern(RT.CLOJURE_NS, Symbol.intern(s)); }

  /** Called by RT right after clojure.core is loaded, before any user code can have touched the vars. */
  static void init() {
    REFER = core("refer"); REQUIRE = core("require"); LOAD_LIB = core("load-lib"); LOAD_LIBS = core("load-libs");
    VERBOSE = core("*loading-verbosely*"); LOADED_LIBS = core("*loaded-libs*");
    refer0 = REFER.getRawRoot(); require0 = REQUIRE.getRawRoot();
    loadLib0 = LOAD_LIB.getRawRoot(); loadLibs0 = LOAD_LIBS.getRawRoot();
  }

  // ---- refer ----
  public static Object refer(Object f, Object[] args) {
    if (f != refer0 || args.length == 0 || !(args[0] instanceof Symbol) || !doRefer((Symbol) args[0], args, 1))
      return ((IFn) f).applyTo(RT.seq(args));
    return null;
  }

  private static boolean simple(Object s) { return s instanceof Symbol && ((Symbol) s).ns == null; }

  private static Var publicVar(Namespace ns, Object o) {
    if (o instanceof Var && ((Var) o).ns == ns && ((Var) o).isPublic()) return (Var) o;
    return null;
  }

  /** false, with nothing changed, if stock refer has to do it */
  private static boolean doRefer(Symbol nsSym, Object[] args, int from) {
    Namespace lib = Namespace.find(nsSym);
    if (lib == null || (args.length - from) % 2 != 0) return false;
    Object refer = null, only = null, exclude = null, rename = null;
    for (int i = from; i < args.length; i += 2) {
      Object k = args[i];
      if (k == REFER_K) refer = args[i + 1];
      else if (k == ONLY) only = args[i + 1];
      else if (k == EXCLUDE) exclude = args[i + 1];
      else if (k == RENAME) rename = args[i + 1];
      else return false;
    }
    if (exclude != null && !(exclude instanceof IPersistentCollection)) return false;
    if (rename == Boolean.FALSE) rename = null;
    if (rename != null) {
      if (!(rename instanceof IPersistentMap)) return false;
      for (Object o : (IPersistentMap) rename) if (!simple(((Map.Entry<?, ?>) o).getValue())) return false;
    }
    Object todo = null;
    if (!ALL.equals(refer)) {
      todo = RT.booleanCast(refer) ? refer : RT.booleanCast(only) ? only : null;
      if (todo != null && !(todo instanceof Sequential)) return false;
    }
    IPersistentSet ex = PersistentHashSet.EMPTY;
    for (ISeq s = RT.seq(exclude); s != null; s = s.next()) ex = (IPersistentSet) ex.cons(s.first());

    Namespace into = (Namespace) RT.CURRENT_NS.deref();
    IPersistentMap have = into.getMappings();
    if (todo == null && rename == null && lib == RT.CLOJURE_NS && have == RT.DEFAULT_IMPORTS) {
      Core c = core();
      IPersistentMap m = c.result;
      for (ISeq s = RT.seq(exclude); s != null; s = s.next()) {
        Object sym = s.first();
        if (c.publics.containsKey(sym) && !have.containsKey(sym)) m = m.without(sym);
      }
      if (c.clean && into.swapMappings(have, m)) return true;
    }

    // [name, var] in the order stock refers them
    ArrayList<Object> names = new ArrayList<>(); ArrayList<Var> vars = new ArrayList<>();
    IPersistentMap libMap = lib.getMappings();
    if (todo == null) {
      for (Object o : libMap) {
        Map.Entry<?, ?> e = (Map.Entry<?, ?>) o;
        Var v = publicVar(lib, e.getValue());
        if (v == null || ex.contains(e.getKey())) continue;
        names.add(rename(rename, e.getKey())); vars.add(v);
      }
    } else {
      for (ISeq s = RT.seq(todo); s != null; s = s.next()) {
        Object sym = s.first();
        if (ex.contains(sym)) continue;
        Var v = publicVar(lib, libMap.valAt(sym));
        if (v == null) return false;                       // stock reports it, after referring the ones before
        names.add(rename(rename, sym)); vars.add(v);
      }
    }
    for (Object n : names) if (!simple(n)) return false;
    addAll(into, names, vars);
    return true;
  }

  private static Object rename(Object rename, Object sym) {
    Object r = rename == null ? null : ((IPersistentMap) rename).valAt(sym);
    return RT.booleanCast(r) ? r : sym;
  }

  /** the new mappings, or null if some name is taken (stock then warns, rejects or replaces) */
  private static IPersistentMap merge(IPersistentMap have, List<Object> names, List<Var> vars) {
    ITransientMap t = (ITransientMap) ((IEditableCollection) have).asTransient();
    for (int i = 0; i < names.size(); i++) {
      Object o = t.valAt(names.get(i));
      if (o == null) t = t.assoc(names.get(i), vars.get(i));
      else if (o != vars.get(i)) return null;
    }
    return (IPersistentMap) t.persistent();
  }

  private static void addAll(Namespace into, List<Object> names, List<Var> vars) {
    if (names.isEmpty()) return;
    IPersistentMap have = into.getMappings();
    if (have instanceof IEditableCollection) {
      IPersistentMap m = merge(have, names, vars);
      if (m != null && into.swapMappings(have, m)) return;
    }
    for (int i = 0; i < names.size(); i++) into.refer((Symbol) names.get(i), vars.get(i));
  }

  /** What (refer 'clojure.core) makes of a new namespace, built once. Valid while clojure.core has the same mappings
   *  and none of its vars has had its metadata replaced (which is how one becomes private or public). */
  private static final class Core {
    IPersistentMap source, result, publics; Var[] vars; IPersistentMap[] metas; boolean clean;
    boolean valid() {
      if (source != RT.CLOJURE_NS.getMappings()) return false;
      for (int i = 0; i < vars.length; i++) if (vars[i].meta() != metas[i]) return false;
      return true;
    }
  }
  private static volatile Core cache;

  private static Core core() {
    Core c = cache;
    if (c != null && c.valid()) return c;
    c = new Core();
    c.source = RT.CLOJURE_NS.getMappings();
    ArrayList<Var> interned = new ArrayList<>(), vars = new ArrayList<>();
    ArrayList<IPersistentMap> metas = new ArrayList<>();
    ArrayList<Object> names = new ArrayList<>();
    IPersistentMap publics = PersistentHashMap.EMPTY;
    for (Object o : c.source) {
      Map.Entry<?, ?> e = (Map.Entry<?, ?>) o;
      if (!(e.getValue() instanceof Var) || ((Var) e.getValue()).ns != RT.CLOJURE_NS) continue;
      Var v = (Var) e.getValue();
      interned.add(v); metas.add(v.meta());
      if (v.isPublic()) { names.add(e.getKey()); vars.add(v); publics = publics.assoc(e.getKey(), v); }
    }
    c.vars = interned.toArray(new Var[0]); c.metas = metas.toArray(new IPersistentMap[0]); c.publics = publics;
    c.result = merge(RT.DEFAULT_IMPORTS, names, vars);
    c.clean = c.result != null;
    cache = c;
    return c;
  }

  // ---- require ----
  public static Object require(Object f, Object[] args) {
    if (f != require0 || args.length == 0) return ((IFn) f).applyTo(RT.seq(args));
    for (Object a : args) if (a instanceof Keyword) return ((IFn) f).applyTo(RT.seq(args));   // flags apply to all
    for (Object a : args)
      // load-libs goes through the libspecs one by one, so each can be done either way
      if (REQUIRE.getRawRoot() != require0 || !loaded(a)) ((IFn) f).invoke(a);
    return null;
  }

  /** does what load-lib would do for this libspec of a loaded lib; false, with nothing changed, otherwise */
  private static boolean loaded(Object spec) {
    if (LOAD_LIB.getRawRoot() != loadLib0 || LOAD_LIBS.getRawRoot() != loadLibs0 || REFER.getRawRoot() != refer0
        || RT.booleanCast(VERBOSE.deref())) return false;
    Object lib = spec, as = null, refer = null;
    if (spec instanceof IPersistentVector) {
      IPersistentVector v = (IPersistentVector) spec;
      if (v.count() % 2 != 1) return false;
      lib = v.nth(0);
      for (int i = 1; i < v.count(); i += 2) {
        Object k = v.nth(i), x = v.nth(i + 1);
        if (k == AS && as == null && simple(x)) as = x;
        else if (k == REFER_K && refer == null && (ALL.equals(x) || x instanceof Sequential)) refer = x;
        else return false;
      }
    }
    if (!(lib instanceof Symbol)) return false;
    Object libs = ((IDeref) LOADED_LIBS.deref()).deref();
    if (!RT.booleanCast(RT.contains(libs, lib))) return false;
    Namespace n = Namespace.find((Symbol) lib);
    if (n == null && (as != null || refer != null)) return false;
    if (refer != null) {
      if (!ALL.equals(refer)) {                                // an unknown name: leave the whole spec to stock
        IPersistentMap m = n.getMappings();
        for (ISeq s = RT.seq(refer); s != null; s = s.next()) if (publicVar(n, m.valAt(s.first())) == null) return false;
      }
    }
    if (as != null) ((Namespace) RT.CURRENT_NS.deref()).addAlias((Symbol) as, n);
    if (refer != null && !doRefer((Symbol) lib, new Object[]{REFER_K, refer}, 0))
      ((IFn) refer0).invoke(lib, REFER_K, refer);
    return true;
  }
}
