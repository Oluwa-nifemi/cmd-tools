package img;

import clojure.lang.*;
import java.util.*;

/** A form of code, with all its metadata, as text and back. Not Clojure's printer: libraries change what that prints. */
final class Form {
  /** null if the form holds a value of another kind than those that code is written with (trace-state says which) */
  static String text(Object form) {
    StringBuilder b = new StringBuilder();
    boolean w = write(form, b);
    if (w) return b.toString();
    if (Trace.WHERE) System.out.println("no text of a form: " + why);
    return null;
  }
  private static String why;
  private static void string(String s, StringBuilder b) { b.append(s.length()).append(':').append(s); }
  private static boolean named(char kind, Named n, StringBuilder b) {
    b.append(kind).append(n.getNamespace() == null ? '-' : '+');
    if (n.getNamespace() != null) string(n.getNamespace(), b);
    string(n.getName(), b); return true;
  }
  private static boolean all(char kind, Object x, StringBuilder b) {
    int n = 0, at; StringBuilder in = new StringBuilder();
    for (ISeq s = RT.seq(x); s != null; s = s.next(), n++) {
      if (in.length() > 2000000) { why = "too long"; return false; }
      if (kind == '{') { IMapEntry e = (IMapEntry) s.first(); if (!write(e.key(), in) || !write(e.val(), in)) return false; }
      else if (!write(s.first(), in)) return false;
    }
    b.append(kind).append(n).append(':').append(in); return true;
  }
  private static boolean write(Object x, StringBuilder b) {
    if (x instanceof IObj && !(x instanceof IFn && !(x instanceof IPersistentCollection) && !(x instanceof Symbol))) {
      IPersistentMap m = ((IObj) x).meta();
      if (m != null) { b.append('^'); if (!all('{', m, b)) return false; }
    }
    if (x == null) { b.append('n'); return true; }
    if (x instanceof Boolean) { b.append((Boolean) x ? 't' : 'f'); return true; }
    if (x instanceof Character) { b.append('c').append(((Character) x).charValue()); return true; }
    if (x instanceof String) { b.append('s'); string((String) x, b); return true; }
    if (x instanceof Symbol) return named('y', (Symbol) x, b);
    if (x instanceof Keyword) return named('k', (Keyword) x, b);
    if (x instanceof Long) { b.append('l').append(x).append(':'); return true; }
    if (x instanceof Integer) { b.append('i').append(x).append(':'); return true; }
    if (x instanceof Double) { b.append('d').append(Double.doubleToRawLongBits((Double) x)).append(':'); return true; }
    if (x instanceof Class) { b.append('C'); string(((Class<?>) x).getName(), b); return !((Class<?>) x).isPrimitive(); }
    if (x instanceof Namespace) { b.append('N'); string(((Namespace) x).getName().getName(), b); return true; }
    if (x instanceof Var && ((Var) x).ns != null) { b.append('v'); string(((Var) x).ns.getName().getName(), b); string(((Var) x).sym.getName(), b); return true; }
    if (x instanceof IRecord || x instanceof IType) return false;
    if (x instanceof IPersistentMap) return all('{', x, b);
    if (x instanceof IPersistentSet) return all('#', x, b);
    if (x instanceof IPersistentVector) return all('[', x, b);
    if (x instanceof ISeq) return all('(', x, b);
    why = x.getClass() + " " + x; return false;
  }

  private final String s; private int i;
  Form(String s) { this.s = s; }
  private long number() { int e = s.indexOf(':', i); long n = Long.parseLong(s, i, e, 10); i = e + 1; return n; }
  private String string() { int n = (int) number(); i += n; return s.substring(i - n, i); }
  private String namespace() { return s.charAt(i++) == '+' ? string() : null; }
  private Object[] items(int n) { Object[] a = new Object[n]; for (int k = 0; k < n; k++) a[k] = read(); return a; }
  Object read() {
    char c = s.charAt(i++);
    switch (c) {
      case '^': IPersistentMap m = (IPersistentMap) read(); return ((IObj) read()).withMeta(m);
      case 'n': return null;
      case 't': return true;
      case 'f': return false;
      case 'c': return s.charAt(i++);
      case 's': return string();
      case 'y': { String ns = namespace(); return Symbol.intern(ns, string()); }
      case 'k': { String ns = namespace(); return Keyword.intern(ns, string()); }
      case 'l': return number();
      case 'i': return (int) number();
      case 'd': return Double.longBitsToDouble(number());
      case 'C': return RT.classForName(string());
      case 'N': return Namespace.findOrCreate(Symbol.intern(string()));
      case 'v': { Namespace n = Namespace.findOrCreate(Symbol.intern(string())); return Var.intern(n, Symbol.intern(string())); }
      case '{': return RT.map(items(2 * (int) number()));
      case '#': return PersistentHashSet.create(items((int) number()));
      case '[': return LazilyPersistentVector.createOwning(items((int) number()));
      case '(': return PersistentList.create(Arrays.asList(items((int) number())));
      default: throw new IllegalStateException("not a form: " + s);
    }
  }
}
