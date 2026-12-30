package img;

import clojure.lang.*;
import java.io.*;
import java.nio.ByteBuffer;
import java.nio.channels.FileChannel;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.util.*;

/** Decides whether an edited project file can be reloaded alone, keeping the compiled classes of its dependents.
 *
 *  Compiled dependents contain nothing of a plain fn's body: they call through the var. A body can still have reached them if it ran
 *  while they were compiled (a macro calling it, or a call at load time that left something behind for a macro). The build therefore
 *  records every fn of project code that ran at all, and an edit is harmless only if
 *  - every top-level form is unchanged except bodies of (defn ..) / (defn- ..) with the same name, metadata, docstring and argument
 *    vectors, of which no code ran during the build, and except (comment ..) forms; or
 *  - a (defn ..) with a new name was added, no unit refers to all names of the file, and no macro enumerated its namespace;
 *  - a literal value of a (def ..) that nothing read during the build changed;
 *  - and the file has no in-ns parts, and is an ordinary ns file in which
 *    def, defn and comment are clojure.core's.
 *  A changed or added body must not mention a macro of the project whose expansion changes state (Atom, Ref, Volatile, Agent,
 *  Var, namespace, multimethod, metadata) or defines, or that was never expanded while building; and a var whose metadata a
 *  macro read must stay on its line. Not seen: a macro that changes a mutable Java object (a java.util map, a field) which
 *  another macro reads, and macros of libraries with such effects.
 *  Types, records and protocols of such a file are unchanged; while it loads from source they keep the image's classes (Img.keep),
 *  because the compiled dependents are linked to those.
 *  Everything else, and any doubt, invalidates all dependents. */
public final class Soft {
  static final int PARTS = 2, REFER_ALL = 4, ENUMERATED = 8;

  /** build: file with, per unit, flags, names of the defs that ran, and the source it was compiled from */
  public static void write(File out, String[] risky, String[] stateful, String[] definers, int[] flags, String[][] ran, byte[][] src, String[][] touched) throws IOException {
    ByteArrayOutputStream body = new ByteArrayOutputStream(); int n = flags.length; int[] off = new int[n];
    for (int u = 0; u < n; u++) {
      off[u] = body.size(); DataOutputStream o = new DataOutputStream(body);
      o.writeInt(flags[u]); o.writeInt(ran[u].length); for (String s : ran[u]) o.writeUTF(s);
      o.writeInt(src[u].length); o.write(src[u]);
      o.writeInt(touched[u].length); for (String s : touched[u]) o.writeUTF(s);
    }
    try (DataOutputStream o = new DataOutputStream(new BufferedOutputStream(new FileOutputStream(out)))) {
      o.writeInt(n); for (int x : off) o.writeInt(x); body.writeTo(o);
      // at the end, then its offset
      int at = o.size(); o.writeInt(risky.length); for (String s : risky) o.writeUTF(s);
      o.writeInt(stateful.length); for (String s : stateful) o.writeUTF(s);
      o.writeInt(definers.length); for (String s : definers) o.writeUTF(s);
      o.writeInt(at);
    }
  }

  /** ran: what any unit touched of this unit's file; touched: what this unit's compilation touched */
  static final class Info { int flags; Set<String> ran = new HashSet<>(); String src; String[] touched; }
  private final FileChannel ch; private final int n; private final ByteBuffer off; private final Map<Integer, Info> cache = new HashMap<>();
  private final Set<String> risky = new HashSet<>(); private final long end;
  /** the same as "ns/name" */ final List<String> riskyNames = new ArrayList<>();
  /** project macros ("ns/name") whose expansion changes state */ final Set<String> stateful = new HashSet<>();
  /** project macros that expanded to nothing but a defn of their first argument */ final Set<String> definers = new HashSet<>();
  private Soft(File f) throws IOException {
    ch = FileChannel.open(f.toPath(), StandardOpenOption.READ);
    ByteBuffer h = ByteBuffer.allocate(4); ch.read(h, 0); n = h.getInt(0);
    off = ByteBuffer.allocate(4 * n); ch.read(off, 4);
    ByteBuffer t = ByteBuffer.allocate(4); ch.read(t, ch.size() - 4); end = t.getInt(0);
    byte[] r = new byte[(int) (ch.size() - 4 - end)]; ByteBuffer rb = ByteBuffer.wrap(r); while (rb.hasRemaining() && ch.read(rb, end + rb.position()) > 0) { }
    DataInputStream d = new DataInputStream(new ByteArrayInputStream(r));
    for (int k = d.readInt(); k > 0; k--) { String q = d.readUTF(); riskyNames.add(q); risky.add(q.substring(q.indexOf('/') + 1)); }
    for (int k = d.readInt(); k > 0; k--) stateful.add(d.readUTF());
    for (int k = d.readInt(); k > 0; k--) definers.add(d.readUTF());
  }
  Info info(int u) throws IOException {
    Info i = cache.get(u);
    if (i == null) {
      i = new Info(); long p = 4L + 4L * n + off.getInt(4 * u), e = u + 1 < n ? 4L + 4L * n + off.getInt(4 * u + 4) : end;
      byte[] b = new byte[(int) (e - p)]; ByteBuffer bb = ByteBuffer.wrap(b); while (bb.hasRemaining() && ch.read(bb, p + bb.position()) > 0) { }
      DataInputStream d = new DataInputStream(new ByteArrayInputStream(b));
      i.flags = d.readInt(); for (int k = d.readInt(); k > 0; k--) i.ran.add(d.readUTF());
      i.src = new String(d.readNBytes(d.readInt()), StandardCharsets.UTF_8);
      i.touched = new String[d.readInt()]; for (int k = 0; k < i.touched.length; k++) i.touched[k] = d.readUTF(); cache.put(u, i);
    }
    return i;
  }

  /** Refines ix.stale after ix.check found changed files. Needs an initialised Clojure runtime. */
  static void refine(Index ix, File src, File[] dirs, boolean directLinking) {
    if (!src.exists() || directLinking || ix.changedFiles > 400) return;
    int n = ix.units.length; boolean[] hard = new boolean[n], soft = new boolean[n];
    boolean[] fresh = new boolean[n]; boolean any = false;
    Map<Integer, String> rules = new LinkedHashMap<>();
    try {
      Soft s = new Soft(src);
      List<Integer> edited = new ArrayList<>();
      for (int u = 0; u < n; u++) if (ix.own[u]) {
        String why;
        try { why = s.why(ix, u, dirs); } catch (Throwable t) { why = t.toString(); }
        if (why == null) { soft[u] = true; any = true; Boot.say("changed " + ix.units[u] + ": dependents kept"); }
        else { hard[u] = true; edited.add(u); rules.put(u, why); }
      }
      if (ix.changedFiles > 0 && !edited.isEmpty() && !"false".equals(System.getProperty("img.defs"))) {
        boolean[] h = hard.clone(), f = soft.clone(), r = fresh.clone();
        try {
          Defs d = new Defs(s, ix, dirs, h, f, r);
          String why = d.run(edited);
          if (why == null) { hard = h; soft = f; fresh = r; any = true; rules = d.why; } else for (int u : edited) rules.put(u, why);
        } catch (Throwable t) { for (int u : edited) rules.put(u, t.toString()); }
      }
      s.ch.close();
    } catch (IOException e) { return; }
    if (any) { ix.fresh = fresh; ix.propagate(hard, soft); }
    report(ix, rules);
  }

  /** one line for every file that outdates its dependents: the rule, and how many units go with it */
  private static void report(Index ix, Map<Integer, String> rules) {
    int n = ix.units.length, most = -1;
    for (Map.Entry<Integer, String> e : rules.entrySet()) {
      boolean[] with = new boolean[n]; with[e.getKey()] = true; int count = 0;
      for (boolean again = true; again; ) {
        again = false;
        for (int u = 0; u < n; u++) if (!with[u]) {
          boolean w = ix.parent[u] >= 0 && with[ix.parent[u]];
          for (int d : ix.deps[u]) w |= with[d];
          if (w) { with[u] = again = true; count++; }
        }
      }
      String line = ix.units[e.getKey()] + " outdates " + count + " units: " + e.getValue();
      Boot.say(line);
      if (count > most) { most = count; ix.cause = line; }
    }
  }

  private String why(Index ix, int u, File[] dirs) throws Exception {
    int own = -1;
    for (int f : ix.fdeps[u]) if (ix.bad[f]) {
      if (own >= 0 || ix.fdir[f] < 0 || ix.nowDir[f] < 0 || !(ix.files[f].equals(ix.units[u] + ".clj") || ix.files[f].equals(ix.units[u] + ".cljc")))
        return "another input changed";
      own = f;
    }
    if (ix.jarsChanged && own < 0) return "a jar it uses changed";
    if (own < 0 || (ix.flags[u] != 0)) return "not an ordinary unit";
    if (ix.jarHit != null && ix.jarHit[u]) return "a jar it uses changed";
    Info i = info(u);
    if ((i.flags & (PARTS | REFER_ALL)) != 0 || ix.parent[u] >= 0) return "has parts or refers to all names of a lib";
    String now = Files.readString(new File(dirs[ix.nowDir[own]], ix.files[own]).toPath());
    if (i.src.contains("#=") || now.contains("#=")) return "read-time evaluation";
    boolean cljc = ix.files[own].endsWith(".cljc");
    List<Object> a = forms(i.src, cljc), b = forms(now, cljc);
    if (a.isEmpty() || b.isEmpty() || !head(a.get(0), "ns") || !same(a.get(0), b.get(0))) return "ns form changed";
    if (mentions(a.get(0), "defn") || mentions(a.get(0), "defn-") || mentions(a.get(0), "comment")) return "own defn";
    String nsName = ((Symbol) RT.second(a.get(0))).getName(), ns = Compiler.munge(nsName);
    // the fns that ran are recorded by file, and found here by namespace
    if (!ns.replace('.', '/').equals(ix.units[u])) return "namespace name does not match the file";
    Set<String> names = new HashSet<>();
    for (Object o : a) if (RT.count(o) > 1 && o instanceof ISeq && RT.second(o) instanceof Symbol) names.add(((Symbol) RT.second(o)).getName());
    if (names.contains("defn") || names.contains("def") || names.contains("defn-") || names.contains("comment")) return "own defn";
    if (!risky.isEmpty() && mentionsKeyword(a.get(0), "rename")) return "renames what it refers, and some macro is risky";
    int j = 0; List<String> added = new ArrayList<>();
    for (int k = 0; k < a.size(); k++) {
      Object x = a.get(k);
      if (head(x, "comment")) continue;
      for (; ; j++) {
        if (j == b.size()) return "a form was removed";
        Object y = b.get(j);
        if (head(y, "comment")) continue;
        if (same(x, y)) break;
        if (defn(x) && defn(y) && ((Symbol) RT.second(x)).getName().equals(((Symbol) RT.second(y)).getName())) {
          String w = body(x, y); if (w != null) return w;
          String c = ns + "$" + Compiler.munge(((Symbol) RT.second(x)).getName()).replace(".", "_DOT_");
          for (String r : i.ran) if (r.equals(c) || r.startsWith(c + "$")) return RT.second(x) + " ran while compiling";
          String m = risky(x); if (m == null) m = risky(y); if (m != null) return RT.second(x) + " uses " + m;
          break;
        }
        if (head(x, "def") && head(y, "def") && RT.count(x) >= 3 && RT.count(x) == RT.count(y) && same(RT.second(x), RT.second(y))
            && RT.second(x) instanceof Symbol && !risky(RT.meta(RT.second(x))) && (RT.count(x) == 3 || same(RT.third(x), RT.third(y)))
            && literal(last(x)) && literal(last(y))) {
          if (i.ran.contains("=" + ((Symbol) RT.second(a.get(0))).getName() + "/" + ((Symbol) RT.second(x)).getName())) return RT.second(x) + " was read while compiling";
          break;
        }
        if (defn(y) && names.add(((Symbol) RT.second(y)).getName())) { String m = risky(y); if (m != null) return "a new fn uses " + m;
          added.add(((Symbol) RT.second(y)).getName()); continue; }
        return "a form other than a defn body changed";
      }
      j++;
    }
    for (; j < b.size(); j++) {
      Object y = b.get(j);
      if (head(y, "comment")) continue;
      if (!defn(y) || !names.add(((Symbol) RT.second(y)).getName())) return "a form was added";
      String m = risky(y); if (m != null) return "a new fn uses " + m;
      added.add(((Symbol) RT.second(y)).getName());
    }
    // a macro that read a var's metadata may have compiled its line in
    for (String r : i.ran) if (r.startsWith("~" + nsName + "/")) {
      String name = r.substring(nsName.length() + 2);
      if (!positions(a, name).equals(positions(b, name))) return "the line of " + name + " changed, its metadata was read while compiling";
    }
    for (String name : added) {
      // may replace a var the old file made some other way (declare, a protocol method, a macro, defrecord's factories)
      if (name.startsWith("->") || name.startsWith("map->")) return name + " may be a factory";
      for (Object o : a) if (!head(o, "comment") && mentions(o, name)) return name + " was already used in the file";
      if (i.ran.contains("?" + nsName + "/" + name)) return name + " was looked up while compiling";
    }
    if (!added.isEmpty()) {
      if ((i.flags & ENUMERATED) != 0) return "a macro enumerates the namespace";
      for (int d = 0; d < ix.units.length; d++) for (int e : ix.deps[d]) if (e == u && (ix.flags[d] == 0 ? (info(d).flags & REFER_ALL) != 0 : true)) return "a name was added and a dependent refers to all names";
    }
    return null;
  }

  /** a macro (see risky-macros in build.clj) that a form mentions, or null */
  String risky(Object f) {
    if (f instanceof Symbol) return risky.contains(((Symbol) f).getName()) ? ((Symbol) f).getName() : null;
    if (f instanceof Collection || f instanceof Map) for (ISeq s = RT.seq(f); s != null; s = s.next()) { String m = risky(s.first()); if (m != null) return m; }
    return null;
  }
  /** line and column of the top-level forms that define name; if none does so by name, of all forms that are not defns */
  static List<Object> positions(List<Object> forms, String name) {
    List<Object> r = new ArrayList<>(), other = new ArrayList<>();
    for (Object f : forms) {
      if (head(f, "comment")) continue;
      Object at = RT.vector(RT.get(RT.meta(f), POS[0]), RT.get(RT.meta(f), POS[1]));
      if (f instanceof ISeq && RT.second(f) instanceof Symbol && ((Symbol) RT.second(f)).getName().equals(name)) r.add(at);
      if (!defn(f)) other.add(at);
    }
    return r.isEmpty() ? other : r;
  }

  static boolean head(Object f, String s) { return f instanceof ISeq && RT.first(f) instanceof Symbol && ((Symbol) RT.first(f)).getNamespace() == null && ((Symbol) RT.first(f)).getName().equals(s); }
  static boolean defn(Object f) { return (head(f, "defn") || head(f, "defn-")) && RT.second(f) instanceof Symbol && ((Symbol) RT.second(f)).getNamespace() == null; }
  static boolean mentions(Object f, String name) {
    if (f instanceof Symbol) return ((Symbol) f).getName().equals(name);
    if (f instanceof Collection || f instanceof Map) for (ISeq s = RT.seq(f); s != null; s = s.next()) if (mentions(s.first(), name)) return true;
    return false;
  }
  static boolean mentionsKeyword(Object f, String name) {
    if (f instanceof Keyword) return ((Keyword) f).getName().equals(name);
    if (f instanceof Collection || f instanceof Map) for (ISeq s = RT.seq(f); s != null; s = s.next()) if (mentionsKeyword(s.first(), name)) return true;
    return false;
  }
  /** a def, or anything that may define, inside a body */
  static boolean defines(Object f) {
    if (f instanceof ISeq && RT.first(f) instanceof Symbol) {
      String h = ((Symbol) RT.first(f)).getName();
      if (h.startsWith("def") || h.equals("intern") || h.equals("declare") || h.equals("in-ns") || h.equals("extend-type") || h.equals("extend-protocol")) return true;
    }
    if (f instanceof Collection || f instanceof Map) for (ISeq s = RT.seq(f); s != null; s = s.next()) if (defines(s.first())) return true;
    return false;
  }

  /** null if the two defns differ in bodies only */
  static String body(Object x, Object y) {
    if (!same(RT.first(x), RT.first(y)) || !same(RT.second(x), RT.second(y))) return "name or metadata of a defn changed";
    IPersistentMap m = RT.meta(RT.second(x));
    ISeq p = RT.next(RT.next(x)), q = RT.next(RT.next(y));
    while (p != null && q != null && (p.first() instanceof String || p.first() instanceof IPersistentMap)) {
      if (!same(p.first(), q.first())) return "docstring or metadata of a defn changed";
      if (p.first() instanceof IPersistentMap && risky((IPersistentMap) p.first())) return "inline or const";
      p = p.next(); q = q.next();
    }
    if (m != null && risky(m)) return "inline or const";
    if (p == null || q == null) return "not a defn";
    if (p.first() instanceof IPersistentVector) {
      if (!same(p.first(), q.first())) return "arguments of " + RT.second(x) + " changed";
    } else {
      if (RT.count(p) != RT.count(q)) return "arities of " + RT.second(x) + " changed";
      for (ISeq s = p, t = q; s != null; s = s.next(), t = t.next()) {
        if (!(s.first() instanceof ISeq) || !(t.first() instanceof ISeq)) return "not a plain defn";
        if (!same(RT.first(s.first()), RT.first(t.first()))) return "arguments of " + RT.second(x) + " changed";
      }
    }
    return defines(p) || defines(q) ? "definitions inside a body" : null;
  }
  static Object last(Object f) { Object r = null; for (ISeq s = RT.seq(f); s != null; s = s.next()) r = s.first(); return r; }
  /** data without code: no lists and no symbols */
  static boolean literal(Object f) {
    if (f instanceof ISeq || f instanceof Symbol || f instanceof TaggedLiteral) return false;
    if (f instanceof IMeta && ((IMeta) f).meta() != null && !(f instanceof Keyword)) { if (!literal(((IMeta) f).meta())) return false; }
    if (f instanceof Collection || f instanceof Map) for (ISeq s = RT.seq(f); s != null; s = s.next()) if (!literal(s.first())) return false;
    return true;
  }
  static boolean risky(IPersistentMap m) {
    if (m == null) return false;
    for (String k : new String[]{"inline", "inline-arities", "const", "macro", "dynamic"}) if (m.containsKey(Keyword.intern(null, k))) return true;
    return false;
  }

  static final class Resolver implements LispReader.Resolver {
    public Symbol currentNS() { return Symbol.intern("user"); }
    public Symbol resolveClass(Symbol s) { return s; }
    public Symbol resolveAlias(Symbol s) { return Symbol.intern(":" + s); }
    public Symbol resolveVar(Symbol s) { return s; }
  }
  static List<Object> forms(String text, boolean cljc) {
    Object eof = new Object(); List<Object> r = new ArrayList<>();
    IPersistentMap opts = cljc ? RT.map(Keyword.intern(null, "read-cond"), Keyword.intern(null, "allow"), LispReader.OPT_EOF, eof) : RT.map(LispReader.OPT_EOF, eof);
    Var.pushThreadBindings(RT.map(RT.var("clojure.core", "*read-eval*"), Boolean.FALSE, RT.var("clojure.core", "*suppress-read*"), Boolean.TRUE,
        RT.var("clojure.core", "*reader-resolver*"), new Resolver()));
    try {
      PushbackReader in = new LineNumberingPushbackReader(new StringReader(text));      // lines in the forms' metadata
      for (Object o; (o = LispReader.read(in, opts)) != eof; ) r.add(o);
    } finally { Var.popThreadBindings(); }
    return r;
  }

  private static final java.util.regex.Pattern GEN = java.util.regex.Pattern.compile("__\\d+(#|__auto__)");
  /** equal as code, metadata included, positions and generated numbers excluded */
  static boolean same(Object a, Object b) {
    if (a == b) return true;
    if (a == null || b == null) return false;
    if (a instanceof Symbol) {
      if (!(b instanceof Symbol)) return false;
      Symbol x = (Symbol) a, y = (Symbol) b;
      return Objects.equals(x.getNamespace(), y.getNamespace()) && (x.getName().equals(y.getName()) || GEN.matcher(x.getName()).replaceAll("$1").equals(GEN.matcher(y.getName()).replaceAll("$1")) && GEN.matcher(x.getName()).find())
          && meta(a, b);
    }
    if (a instanceof IPersistentMap) {
      if (!(b instanceof IPersistentMap) || RT.count(a) != RT.count(b)) return false;
      ISeq s = RT.seq(a), t = RT.seq(b);        // same text, same order
      for (; s != null && t != null; s = s.next(), t = t.next()) {
        IMapEntry e = (IMapEntry) s.first(), f = (IMapEntry) t.first();
        if (!same(e.key(), f.key()) || !same(e.val(), f.val())) return false;
      }
      return meta(a, b);
    }
    if (a instanceof IPersistentSet || a instanceof IPersistentVector || a instanceof ISeq) {
      if (a instanceof IPersistentSet != b instanceof IPersistentSet || a instanceof IPersistentVector != b instanceof IPersistentVector
          || !(b instanceof IPersistentCollection) || RT.count(a) != RT.count(b)) return false;
      ISeq s = RT.seq(a), t = RT.seq(b);
      for (; s != null && t != null; s = s.next(), t = t.next()) if (!same(s.first(), t.first())) return false;
      return s == null && t == null && meta(a, b);
    }
    if (a instanceof java.util.regex.Pattern) return b instanceof java.util.regex.Pattern && a.toString().equals(b.toString());
    if (a instanceof TaggedLiteral) return b instanceof TaggedLiteral && same(((TaggedLiteral) a).tag, ((TaggedLiteral) b).tag) && same(((TaggedLiteral) a).form, ((TaggedLiteral) b).form);
    return a.getClass() == b.getClass() && a.equals(b);
  }
  private static final Keyword[] POS = {Keyword.intern(null, "line"), Keyword.intern(null, "column")};
  private static boolean meta(Object a, Object b) {
    IPersistentMap m = a instanceof IMeta ? ((IMeta) a).meta() : null, n = b instanceof IMeta ? ((IMeta) b).meta() : null;
    for (Keyword k : POS) { if (m != null) m = m.without(k); if (n != null) n = n.without(k); }
    if (RT.count(m) == 0 && RT.count(n) == 0) return true;
    return m != null && n != null && same(m, n);
  }
}
