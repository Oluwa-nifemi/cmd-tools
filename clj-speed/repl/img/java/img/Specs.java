package img;

import clojure.lang.*;
import java.util.ArrayList;

/** The specs of clojure.core's let, if-let, when-let, fn, defn and defn- are checked at every expansion, and spec walks
 *  such a form with a regex interpreter. This recognises the usual shapes directly. It only ever answers "surely valid";
 *  anything else (an error, a shape not listed here, a redefined spec) goes to spec, which gives the result and the
 *  message as always. test/specs.sh compares the two on generated forms. */
public final class Specs {
  private static Var registry, check;
  private static Object checkRoot;
  private static IPersistentMap stock;
  private static final ArrayList<Object> watched = new ArrayList<>();
  private static volatile Object unchanged;     // the last registry value in which the watched specs are the stock ones

  private static final Symbol AMP = Symbol.intern("&");
  private static final Keyword AS = Keyword.intern("as"), KEYS = Keyword.intern("keys"), STRS = Keyword.intern("strs"),
      SYMS = Keyword.intern("syms"), OR = Keyword.intern("or");
  private static final Symbol[] MACROS = {core("let"), core("if-let"), core("when-let"), core("fn"), core("defn"), core("defn-")};

  private static Symbol core(String n) { return Symbol.intern("clojure.core", n); }

  /** The shapes below were written for these files: spec.alpha 0.5.238 and core.specs.alpha 0.4.74 (length, CRC-32).
   *  Any other version of either, or compiled classes that do not come from the same jar as the source, turns this off. */
  private static boolean known(String base, int length, long crc, boolean compiled) throws java.io.IOException {
    java.net.URL clj = RT.baseLoader().getResource(base + ".clj"), cls = RT.baseLoader().getResource(base + "__init.class");
    if (clj == null) return false;
    if (cls != null && !(compiled && cls.toString().equals(clj.toString().replace(".clj", "__init.class")))) return false;
    try (java.io.InputStream in = clj.openStream()) {
      byte[] b = in.readAllBytes();
      java.util.zip.CRC32 c = new java.util.zip.CRC32(); c.update(b);
      return b.length == length && c.getValue() == crc;
    }
  }

  /** Right after clojure.core.specs.alpha was loaded: what is registered now is what the shapes below describe. */
  public static void loaded(Var macroCheck) throws java.io.IOException {
    if (!known("clojure/spec/alpha", 76304, 0xa5d7c56fL, true) || !known("clojure/core/specs/alpha", 7816, 0x655a8e71L, false))
      return;
    Var r = Var.find(Symbol.intern("clojure.spec.alpha", "registry-ref"));
    if (r == null) return;
    IPersistentMap m = (IPersistentMap) ((IDeref) r.deref()).deref();
    for (Object o : m) {
      Object k = ((IMapEntry) o).key();
      if (k instanceof Keyword && "clojure.core.specs.alpha".equals(((Keyword) k).getNamespace())) watched.add(k);
    }
    for (Symbol s : MACROS) watched.add(s);
    registry = r; check = macroCheck; checkRoot = macroCheck.getRawRoot(); stock = m;
  }

  private static boolean stockSpecs() {
    if (stock == null || check.getRawRoot() != checkRoot) return false;
    Object now = ((IDeref) registry.deref()).deref();
    if (now == unchanged) return true;
    IPersistentMap m = (IPersistentMap) now;
    for (Object k : watched) if (RT.get(m, k) != RT.get(stock, k)) return false;
    unchanged = now;
    return true;
  }

  /** True: (macroexpand-check v (next form)) would return without doing anything. */
  public static boolean valid(Var v, ISeq form) {
    Namespace ns = v.ns;
    if (ns == null || !"clojure.core".equals(ns.name.getName())) return false;
    String n = v.sym.getName();
    switch (n) {
      case "let": case "if-let": case "when-let": case "fn": case "defn": case "defn-": break;
      default: return false;
    }
    if (!stockSpecs()) return false;
    ISeq args = form.next();
    // spec walks the whole argument list; a lazy one is realised here too, before the macro runs
    for (ISeq s = args; s != null; s = s.next()) { }
    if (args == null) return false;
    Object a = args.first();
    ISeq more = args.next();
    switch (n) {
      case "let":
        return bindings(a);
      case "when-let":
        return bindings(a) && ((IPersistentVector) a).count() == 2;
      case "if-let": {
        if (!bindings(a) || ((IPersistentVector) a).count() != 2 || more == null) return false;
        return more.next() == null || more.next().next() == null;
      }
      case "fn": {
        if (simple(a)) { if (more == null) return false; a = more.first(); more = more.next(); }
        if (a instanceof IPersistentVector) return params((IPersistentVector) a);
        for (ISeq s = RT.cons(a, more); s != null; s = s.next()) if (!arity(s.first())) return false;
        return true;
      }
      default: {          // defn, defn-
        if (!simple(a) || more == null) return false;
        if (more.first() instanceof String) more = more.next();
        if (more != null && more.first() instanceof IPersistentMap) more = more.next();
        if (more == null) return false;
        if (more.first() instanceof IPersistentVector) return params((IPersistentVector) more.first());
        if (!arity(more.first())) return false;
        for (ISeq s = more.next(); s != null; s = s.next()) {
          if (s.first() instanceof IPersistentMap && s.next() == null) return true;
          if (!arity(s.first())) return false;
        }
        return true;
      }
    }
  }

  private static boolean arity(Object x) {
    if (!(x instanceof ISeq)) return false;
    ISeq s = RT.seq(x);
    if (s == null || !(s.first() instanceof IPersistentVector)) return false;
    IPersistentVector p = (IPersistentVector) s.first();
    for (; s != null; s = s.next()) { }
    return params(p);
  }

  private static boolean simple(Object x) { return x instanceof Symbol && ((Symbol) x).getNamespace() == null; }
  private static boolean local(Object x) { return simple(x) && !AMP.equals(x); }

  private static boolean bindings(Object x) {
    if (!(x instanceof IPersistentVector)) return false;
    IPersistentVector v = (IPersistentVector) x;
    if ((v.count() & 1) != 0) return false;
    for (int i = 0; i < v.count(); i += 2) if (!binding(v.nth(i))) return false;
    return true;
  }

  private static boolean params(IPersistentVector v) {
    for (int i = 0, n = v.count(); i < n; i++) {
      Object e = v.nth(i);
      if (AMP.equals(e)) return i + 2 == n && binding(v.nth(i + 1));
      if (!binding(e)) return false;
    }
    return true;
  }

  private static boolean binding(Object x) {
    if (x instanceof Symbol) return local(x);
    if (x instanceof IPersistentVector) return sequential((IPersistentVector) x);
    if (x instanceof IPersistentMap) return map((IPersistentMap) x);
    return false;
  }

  private static boolean sequential(IPersistentVector v) {
    int i = 0, n = v.count();
    for (; i < n; i++) {
      Object e = v.nth(i);
      if (AMP.equals(e) || AS.equals(e)) break;
      if (!binding(e)) return false;
    }
    if (i < n && AMP.equals(v.nth(i))) {
      if (i + 1 >= n || !binding(v.nth(i + 1))) return false;
      i += 2;
    }
    return i == n || i + 2 == n && AS.equals(v.nth(i)) && local(v.nth(i + 1));
  }

  private static boolean map(IPersistentMap m) {
    if (m.count() > 50) return false;
    for (Object o : m) {
      Object k = ((IMapEntry) o).key(), val = ((IMapEntry) o).val();
      if (k instanceof Keyword) {
        if (KEYS.equals(k) || STRS.equals(k) || SYMS.equals(k)) {
          if (!(val instanceof IPersistentVector)) return false;
          IPersistentVector v = (IPersistentVector) val;
          for (int i = 0; i < v.count(); i++) {
            Object e = v.nth(i);
            if (!(KEYS.equals(k) ? e instanceof Symbol || e instanceof Keyword : STRS.equals(k) ? simple(e) : e instanceof Symbol))
              return false;
          }
        } else if (AS.equals(k)) {
          if (!local(val)) return false;
        } else if (OR.equals(k)) {
          if (!(val instanceof IPersistentMap)) return false;
          for (Object d : (IPersistentMap) val) if (!simple(((IMapEntry) d).key())) return false;
        } else return false;
      } else if (!binding(k)) return false;
    }
    return true;
  }
}
