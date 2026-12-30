package clojure.lang;

/** Undecoded metadata of a var. Never leaves Var. */
final class LazyMeta {
  final String blob; final int off; final int flags;
  LazyMeta(String blob, int off, int flags) { this.blob = blob; this.off = off; this.flags = flags; }
  static final LazyMeta BASIC = new LazyMeta(null, 0, 0);

  IPersistentMap decode(Var v) {
    IPersistentMap m = blob == null ? PersistentHashMap.EMPTY : (IPersistentMap) new Lz.In(blob, off).read();
    m = m.assoc(Var.nameKey, v.sym).assoc(Var.nsKey, v.ns);
    if ((flags & Lz.MACRO) != 0) m = m.assoc(Var.macroKey, RT.T);
    return m;
  }
}
