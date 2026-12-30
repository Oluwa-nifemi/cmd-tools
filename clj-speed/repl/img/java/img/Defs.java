package img;

import clojure.lang.*;
import java.io.File;
import java.nio.file.Files;
import java.util.*;

/** For edits that Soft.why does not clear: outdates only the dependents whose compilation used a definition that changed.
 *
 *  The edited file may differ only in top-level definitions (def defn defn- defmacro defprotocol defrecord deftype
 *  definterface) and comments. Each changed definition, and each unchanged one that mentions a changed name, is "visible"
 *  (anything that looked it up may differ: macros, signatures, metadata, types, inline, const, added and removed names) or
 *  "value" only (a fn body, a literal: only what ran the fn or read the value may differ). Per unit the build recorded every
 *  var found by name (^), read (=), missed (?), whose metadata a macro read (~), fn that ran, project class mentioned (@)
 *  or missed (#) and namespace enumerated (%). Units come in load order, so what a recompiled dependent defines differently
 *  is known before its own dependents are looked at. A dependent is recompiled alone only if what differs in it are fn and
 *  macro definitions; a type, a load-time form or anything unclear outdates all that depends on it, as before. */
final class Defs {
  private final Soft soft; private final Index ix; private final File[] dirs; private final boolean[] hard, alone, fresh;
  /** qualified names */ private final Set<String> visible = new HashSet<>(), value = new HashSet<>(), macros = new HashSet<>();
  private final Set<String> classes = new HashSet<>(), simple = new HashSet<>(), gone = new HashSet<>();
  /** munged "ns$name" of changed fns and macros -> whether a macro */ private final Map<String, Boolean> fns = new HashMap<>();
  /** units whose namespace has other names or metadata */ private final Set<String> reshaped = new HashSet<>();
  /** those that have new names, and these names */ private final Set<Integer> grown = new HashSet<>(); private final Set<String> added = new HashSet<>();

  Defs(Soft soft, Index ix, File[] dirs, boolean[] hard, boolean[] alone, boolean[] fresh) {
    this.soft = soft; this.ix = ix; this.dirs = dirs; this.hard = hard; this.alone = alone; this.fresh = fresh;
  }

  /** unit -> rule that made it and all that depends on it outdated */ final Map<Integer, String> why = new LinkedHashMap<>();

  /** null if hard, alone and fresh now say what is outdated; else why everything that depends on an edit is */
  String run(List<Integer> edited) throws Exception {
    int n = ix.units.length; boolean[] mine = new boolean[n], done = new boolean[n], below = new boolean[n];
    for (int u : edited) mine[u] = true;
    int stale = 0;
    // parts are compiled with the file that loads them: they are looked at together with it
    Map<Integer, List<Integer>> parts = new HashMap<>();
    for (int u = 0; u < n; u++) if (ix.parent[u] >= 0) {
      parts.computeIfAbsent(ix.parent[u], k -> new ArrayList<>()).add(u);
      if (mine[u]) { why.put(u, "a part of another file changed"); hard[ix.parent[u]] = true; }
    }
    boolean[] broken = hard.clone(); for (int u : edited) if (ix.parent[u] < 0) broken[u] = false;
    for (int u : edited) if (ix.parent[u] >= 0) broken[ix.parent[u]] = true;
    for (int u = 0; u < n; u++) {
      if (ix.parent[u] >= 0) continue;
      boolean under = broken[u];
      for (int d : ix.deps[u]) {
        if (ix.parent[d] >= 0) d = ix.parent[d];
        if (d == u) continue;
        if (d > u && (mine[d] || below[d])) return "cyclic load order";
        below[u] |= below[d] || done[d];
        under |= d < u && hard[d];
      }
      String w = null;
      if (under) hard[u] = true;
      else if (mine[u]) {
        try { w = edit(u); } catch (Throwable t) { w = t.toString(); }
        if (w == null) {
          hard[u] = false; if (!fresh[u]) alone[u] = true; done[u] = true;
          if (below[u]) w = dependent(u);       // what another edited file changes in this one
          for (int p : parts.getOrDefault(u, List.of())) if (w == null) w = part(p);
          if (w != null) hard[u] = true;
        }
      } else if (below[u]) {
        try { w = dependent(u); } catch (Throwable t) { w = t.toString(); }
        if (w != null) hard[u] = true;
        if (hard[u] || alone[u]) stale++;
      } else continue;
      if (w != null) why.put(u, w);
    }
    for (int u = 0; u < n; u++) if (ix.parent[u] >= 0) {
      int p = ix.parent[u];
      if (hard[p]) hard[u] = true; else if (done[p] || alone[p]) alone[u] = true;
    }
    if (stale > 0 && !soft.stateful.isEmpty())
      for (int u = 0; u < n; u++) if (below[u] || done[u]) for (String t : soft.info(u).touched)
        if (t.charAt(0) == '!' && soft.stateful.contains(t.substring(1))) return "a macro that changes state is expanded: " + t.substring(1) + " in " + ix.units[u];
    return null;
  }

  /** a part of a compared file (what it looked up is in that file's record): null if it has nothing to do with what differs */
  private String part(int u) throws Exception {
    if (ix.own[u]) return "its part " + ix.units[u] + " changed";
    Soft.Info i = soft.info(u);
    for (Object f : Soft.forms(i.src, i.src.contains("#?"))) if (!head(f).equals("comment") && overlaps(tokens(f), simple))
      return "its part " + ix.units[u] + " names what differs";
    return null;
  }

  // ---- definitions ----
  static final Set<String> HEADS = Set.of("def", "defn", "defn-", "defmacro", "defprotocol", "defrecord", "deftype", "definterface");
  private static String head(Object f) {
    return f instanceof ISeq && RT.first(f) instanceof Symbol && ((Symbol) RT.first(f)).getNamespace() == null ? ((Symbol) RT.first(f)).getName() : "";
  }
  /** the name a top-level form defines, or null */
  private static String defined(Object f) {
    return HEADS.contains(head(f)) && RT.second(f) instanceof Symbol && ((Symbol) RT.second(f)).getNamespace() == null ? ((Symbol) RT.second(f)).getName() : null;
  }
  private static boolean type(Object f) { String h = head(f); return h.equals("defprotocol") || h.equals("defrecord") || h.equals("deftype") || h.equals("definterface"); }
  private static boolean fn(Object f) { return f instanceof ISeq && (head(f).equals("fn") || head(f).equals("fn*")); }
  /** evaluating it at load has no effect beyond the definition */
  private static boolean inert(Object f) {
    String h = head(f);
    if (h.equals("defn") || h.equals("defn-") || h.equals("defmacro")) return true;
    if (!h.equals("def")) return false;
    if (RT.count(f) < 3) return true;
    Object v = Soft.last(f);
    return Soft.literal(v) || fn(v) || v instanceof Symbol;
  }
  /** the simple names by which a form can refer to something: of symbols, their namespaces and class names */
  private static void tokens(Object f, Set<String> out) {
    if (f instanceof Symbol) {
      Symbol s = (Symbol) f; String n = s.getName();
      out.add(n);
      if (s.getNamespace() != null) token(s.getNamespace(), out);
      token(n, out);
    } else if (f instanceof TaggedLiteral) { tokens(((TaggedLiteral) f).tag, out); tokens(((TaggedLiteral) f).form, out); }
    else if (f instanceof Collection || f instanceof Map) {
      for (ISeq s = RT.seq(f); s != null; s = s.next()) {
        Object x = s.first();
        if (x instanceof Map.Entry) { tokens(((Map.Entry<?, ?>) x).getKey(), out); tokens(((Map.Entry<?, ?>) x).getValue(), out); } else tokens(x, out);
      }
    }
    if (f instanceof IMeta && !(f instanceof Keyword) && ((IMeta) f).meta() != null) tokens(((IMeta) f).meta(), out);
  }
  private static void token(String n, Set<String> out) {
    if (n.length() > 1 && n.endsWith(".")) n = n.substring(0, n.length() - 1);
    out.add(n);
    int i = n.lastIndexOf('.'); if (i > 0 && i < n.length() - 1) out.add(n.substring(i + 1));
  }
  private static Set<String> tokens(Object f) { Set<String> r = new HashSet<>(); tokens(f, r); return r; }
  private static final Set<String> STATE = Set.of("swap!", "swap-vals!", "reset!", "reset-vals!", "compare-and-set!", "alter", "commute", "ref-set",
      "alter-var-root", "var-set", "alter-meta!", "reset-meta!", "intern", "send", "send-off", "add-watch", "vswap!", "vreset!", "set!", "eval",
      "ns-unmap", "create-ns", "in-ns", "require", "refer", "derive", "underive", "remove-method", "prefer-method", ".addMethod", ".put", ".add", ".set", ".reset", ".swap");

  /** without what is quoted (syntax-quote reads as quoted symbols): code a macro returns is not code it runs */
  private static Object unquoted(Object f) {
    if (head(f).equals("quote")) return null;
    if (!(f instanceof ISeq || f instanceof IPersistentVector)) return f;
    List<Object> r = new ArrayList<>();
    for (ISeq s = RT.seq(f); s != null; s = s.next()) r.add(unquoted(s.first()));
    return r;
  }

  private static boolean protocol(Map<String, List<Object>> x, Map<String, List<Object>> y, String n) {
    return x.containsKey(n) && y.containsKey(n) && x.get(n).size() == 1 && y.get(n).size() == 1 && head(x.get(n).get(0)).equals("defprotocol") && head(y.get(n).get(0)).equals("defprotocol");
  }
  private static boolean extends_(Object f, String protocol) {
    return head(f).equals("extend-protocol") && RT.second(f) instanceof Symbol && ((Symbol) RT.second(f)).getNamespace() == null && ((Symbol) RT.second(f)).getName().equals(protocol);
  }

  private static boolean overlaps(Set<String> a, Set<String> b) { for (String s : a) if (b.contains(s)) return true; return false; }

  private static Map<String, List<Object>> defs(List<Object> forms) {
    Map<String, List<Object>> r = new LinkedHashMap<>();
    for (Object f : forms) { String n = defined(f); if (n != null) r.computeIfAbsent(n, k -> new ArrayList<>()).add(f); }
    return r;
  }
  private static boolean sameAll(List<Object> a, List<Object> b) {
    if (a.size() != b.size()) return false;
    for (int i = 0; i < a.size(); i++) if (!Soft.same(a.get(i), b.get(i))) return false;
    return true;
  }

  private void changed(String ns, String name, boolean vis, boolean macro, boolean isFn) {
    String q = ns + "/" + name;
    (vis ? visible : value).add(q);
    if (macro) macros.add(q);
    if (isFn) fns.put(Compiler.munge(ns) + "$" + Compiler.munge(name).replace(".", "_DOT_"), macro);
    simple.add(name);
  }

  /** compares the edited file of unit u with what it was compiled from and records what it now defines differently */
  private String edit(int u) throws Exception {
    int own = -1;
    for (int f : ix.fdeps[u]) if (ix.bad[f]) {
      if (own >= 0 || ix.fdir[f] < 0 || ix.nowDir[f] < 0 || !(ix.files[f].equals(ix.units[u] + ".clj") || ix.files[f].equals(ix.units[u] + ".cljc")))
        return "another input changed";
      own = f;
    }
    if (own < 0) return "no file of its own changed (it always loads from source)";
    if (ix.flags[u] != 0 || ix.parent[u] >= 0) return "a part, or not an ordinary unit";
    if (ix.jarsChanged) return "a jar changed";
    Soft.Info i = soft.info(u);
    String now = Files.readString(new File(dirs[ix.nowDir[own]], ix.files[own]).toPath());
    if (i.src.contains("#=") || now.contains("#=")) return "read-time evaluation";
    boolean cljc = ix.files[own].endsWith(".cljc");
    List<Object> a = Soft.forms(i.src, cljc), b = Soft.forms(now, cljc);
    a.removeIf(f -> head(f).equals("comment")); b.removeIf(f -> head(f).equals("comment"));
    if (a.isEmpty() || b.isEmpty() || !head(a.get(0)).equals("ns") || !Soft.same(a.get(0), b.get(0))) return "ns form changed";
    String ns = ((Symbol) RT.second(a.get(0))).getName();
    if (!Compiler.munge(ns).replace('.', '/').equals(ix.units[u])) return "namespace name does not match the file";
    Map<String, List<Object>> x = defs(a), y = defs(b);
    Set<String> mentioned = tokens(a.get(0));
    for (String k : new String[] {"def", "defn", "defn-", "defmacro", "defprotocol", "defrecord", "deftype", "definterface", "comment", "fn"})
      if (x.containsKey(k) || y.containsKey(k) || mentioned.contains(k)) return "own " + k;
    // the other forms are the same, and all that stays keeps its order
    List<Object> oa = new ArrayList<>(), ob = new ArrayList<>();
    for (Object f : a) { String n = defined(f); if (n == null) oa.add(f); else if (y.containsKey(n)) oa.add(Symbol.intern(n)); }
    for (Object f : b) { String n = defined(f); if (n == null) ob.add(f); else if (x.containsKey(n)) ob.add(Symbol.intern(n)); }
    if (!sameAll(oa, ob)) return "a form that is not a definition changed, or the order did";

    Set<String> names = new LinkedHashSet<>(x.keySet()); names.addAll(y.keySet());
    Map<String, Set<String>> uses = new HashMap<>();
    Set<String> diff = new LinkedHashSet<>(), hot = new HashSet<>();
    for (String n : names) {
      Set<String> t = new HashSet<>();
      for (List<Object> l : Arrays.asList(x.get(n), y.get(n))) if (l != null) for (Object f : l) for (ISeq s = RT.next(RT.next(f)); s != null; s = s.next()) tokens(s.first(), t);
      uses.put(n, t);
      if (x.get(n) == null || y.get(n) == null || !sameAll(x.get(n), y.get(n))) { diff.add(n); hot.add(n); }
    }
    // protocol methods and record factories are names of their own
    Set<String> extra = new HashSet<>();
    for (boolean again = true; again; ) {
      again = false;
      for (String n : names) {
        if (!hot.contains(n) && overlaps(uses.get(n), hot)) { hot.add(n); again = true; }
        // extending a protocol of this file is part of what the protocol is
        for (Object f : b) if (!hot.contains(n) && protocol(x, y, n) && extends_(f, n) && overlaps(tokens(f), hot)) { hot.add(n); again = true; }
        if (hot.contains(n)) for (List<Object> l : Arrays.asList(x.get(n), y.get(n))) if (l != null) for (Object f : l) {
          if (head(f).equals("defrecord") || head(f).equals("deftype")) { extra.add("->" + n); extra.add("map->" + n); }
          if (head(f).equals("defprotocol")) for (ISeq s = RT.next(RT.next(f)); s != null; s = s.next())
            if (s.first() instanceof ISeq && RT.first(s.first()) instanceof Symbol) extra.add(((Symbol) RT.first(s.first())).getName());
        }
      }
      if (hot.addAll(extra)) again = true;
    }
    for (Object f : b) if (defined(f) == null && !head(f).equals("ns") && !head(f).equals("declare") && overlaps(tokens(f), hot)) {
      boolean ofOwn = false;
      for (String n : names) ofOwn |= protocol(x, y, n) && extends_(f, n);
      if (!ofOwn) { Set<String> t = tokens(f); t.retainAll(hot); return "a form that is not a definition, (" + head(f) + " ..), uses what changed: " + t; }
    }
    boolean types = false;
    for (String n : names) if (hot.contains(n)) for (List<Object> l : Arrays.asList(x.get(n), y.get(n))) if (l != null) for (Object f : l) types |= type(f);

    boolean shape = false, grew = false;
    for (String n : names) if (hot.contains(n)) {
      List<Object> l = x.get(n), m = y.get(n);
      if (l != null && l.size() > 1 || m != null && m.size() > 1) return n + " is defined more than once";
      Object p = l == null ? null : l.get(0), q = m == null ? null : m.get(0);
      for (Object f : new Object[] {p, q}) if (f != null) {
        if (!type(f)) {
          Set<String> t = new HashSet<>(); for (ISeq s = RT.next(RT.next(f)); s != null; s = s.next()) tokens(unquoted(s.first()), t);
          for (ISeq s = RT.next(RT.next(f)); s != null; s = s.next()) if (Soft.defines(s.first())) return n + " defines something";
          if ((head(f).equals("defmacro") || i.ran.contains("=" + ns + "/" + n)) && overlaps(t, STATE)) return n + " changes state";
          String r = risky(f, ns, tokens(a.get(0))); if (r != null) return n + " uses the macro " + r + ", which defines, changes state or was never expanded";
        }
        if (head(f).equals("def") && !inert(f)) return n + " is computed when loading";
      }
      boolean vis = true, macro = false, isFn = false;
      if (p != null && q != null && head(p).equals(head(q))) {
        String h = head(p);
        macro = h.equals("defmacro");
        if (h.equals("defn") || h.equals("defn-")) { isFn = true; vis = !Soft.same(p, q) && Soft.body(p, q) != null; }
        else if (h.equals("def")) {
          vis = !Soft.same(RT.second(p), RT.second(q)) || RT.count(p) != RT.count(q) || Soft.risky(RT.meta(RT.second(p)))
              || RT.count(p) > 3 && !Soft.same(RT.third(p), RT.third(q));
          isFn = RT.count(p) > 2 && fn(Soft.last(p));
        }
        if (macro) isFn = true;
      }
      if (p != null && q == null) gone.add(n);
      if (vis) shape = true;
      if (p == null) { grew = true; added.add(n); }
      changed(ns, n, vis, macro, isFn || p != null && (head(p).equals("defn") || head(p).equals("defn-") || head(p).equals("defmacro")));
    }
    for (String n : extra) { changed(ns, n, true, false, false); shape = true; grew = true; added.add(n); }
    // a macro that read a var's metadata may have compiled its line in
    for (String r : i.ran) if (r.startsWith("~" + ns + "/")) {
      String n = r.substring(ns.length() + 2);
      if (!Soft.positions(a, n).equals(Soft.positions(b, n))) { visible.add(ns + "/" + n); simple.add(n); }
    }
    if (types) {
      // loading the file from source redefines all its types
      fresh[u] = true; shape = true;
      for (List<Object> l : x.values()) for (Object f : l) if (type(f)) type(ns, f);
      for (List<Object> l : y.values()) for (Object f : l) if (type(f)) type(ns, f);
    }
    if (shape) reshaped.add(ix.units[u]);
    // did the file itself, while compiling, run or look at what differs? Then what it computed may differ, whatever it mentions
    String ran = null;
    for (String t : i.touched) {
      String q = t.substring(1);
      switch (t.charAt(0)) {
        case '=' -> { if (!macros.contains(q) && !(q.startsWith(ns + "/") && protocol(x, y, q.substring(ns.length() + 1))) && (visible.contains(q) || value.contains(q))) ran = t; }
        case '?' -> { if (!q.startsWith(ns + "/") && (visible.contains(q) || value.contains(q))) ran = t; }      // defining looks first
        case '#' -> { if (classes.contains(q)) ran = t; }
        case '%' -> { if (shape && q.equals(ix.units[u])) ran = t; }
        case '^', '~', '!', '@' -> { }
        default -> { int at = t.indexOf('$', t.indexOf('$') + 1); Boolean m = fns.get(at < 0 ? t : t.substring(0, at)); if (m != null && !m) ran = t; }
      }
    }
    if (ran != null) for (Object f : b) if (!head(f).equals("ns")) {
      String n = defined(f);
      if (n == null || type(f) || !inert(f)) return "it used what differs while compiling (" + ran + ")";
      boolean macro = head(f).equals("defmacro");
      changed(ns, n, macro || Soft.risky(RT.meta(RT.second(f))), macro, macro || !head(f).equals("def") || fn(Soft.last(f)));
    }
    if (grew) grown.add(u);
    Boot.log(ix.units[u] + ": differs in " + hot);
    return null;
  }

  /** a file with parts keeps a value that may come from what differs; and notes its fns that lead there */
  private boolean computes(int d) throws Exception {
    List<Object> forms = new ArrayList<>();
    for (int u = 0; u < ix.units.length; u++) if (u == d || ix.parent[u] == d) { Soft.Info i = soft.info(u); forms.addAll(Soft.forms(i.src, i.src.contains("#?"))); }
    Set<String> hot = new HashSet<>(simple);
    for (boolean again = true; again; ) {
      again = false;
      for (Object f : forms) {
        String n = defined(f);
        if (n == null || hot.contains(n) || !overlaps(tokens(f), hot)) continue;
        if (head(f).equals("def")) return true;
        hot.add(n); simple.add(n); again = true;
      }
    }
    return false;
  }

  private boolean definer(Soft.Info i, Object f) {
    if (!(f instanceof ISeq && RT.first(f) instanceof Symbol && RT.second(f) instanceof Symbol)) return false;
    String m = ((Symbol) RT.first(f)).getName(); if (simple.contains(m)) return false;
    boolean found = false;
    for (String t : i.touched) if (t.charAt(0) == '!' && t.endsWith("/" + m)) { if (!soft.definers.contains(t.substring(1))) return false; found = true; }
    return found;
  }

  private void type(String ns, Object f) {
    String n = ((Symbol) RT.second(f)).getName();
    classes.add(Compiler.munge(ns) + "." + Compiler.munge(n));
    changed(ns, n, true, false, false);
    if (head(f).equals("defrecord") || head(f).equals("deftype")) { changed(ns, "->" + n, true, false, false); changed(ns, "map->" + n, true, false, false); }
    if (head(f).equals("defprotocol")) for (ISeq s = RT.next(RT.next(f)); s != null; s = s.next())
      if (s.first() instanceof ISeq && RT.first(s.first()) instanceof Symbol) changed(ns, ((Symbol) RT.first(s.first())).getName(), true, false, false);
  }

  /** a project macro of the risky list that a symbol of the form can refer to, given the ns form of the file */
  private String risky(Object f, String ns, Set<String> requires) {
    if (f instanceof Symbol) {
      Symbol s = (Symbol) f;
      for (String q : soft.riskyNames) {
        int at = q.indexOf('/'); String in = q.substring(0, at), m = q.substring(at + 1);
        if (!m.equals(s.getName())) continue;
        if (in.equals(ns) || requires.contains(in) && (s.getNamespace() != null || requires.contains(m) || requires.contains("all") || requires.contains("use"))) return q;
      }
    } else if (f instanceof Collection || f instanceof Map) for (ISeq s = RT.seq(f); s != null; s = s.next()) {
      String r = risky(s.first(), ns, requires); if (r != null) return r;
    }
    return null;
  }

  /** marks unit d if its compilation used something that differs; returns why its dependents are outdated too */
  private String dependent(int d) throws Exception {
    if (ix.flags[d] != 0) return "compiled by its library or cannot be compiled";
    Soft.Info i = soft.info(d);
    String textual = null, all = null;
    for (String t : i.touched) {
      char c = t.charAt(0); String q = t.substring(1);
      switch (c) {
        case '^' -> { if (visible.contains(q)) textual = t; }
        case '=' -> { if (macros.contains(q)) textual = t; else if (visible.contains(q) || value.contains(q)) all = t; }
        case '?' -> { if (visible.contains(q) || value.contains(q)) all = t; }
        case '~' -> { if (visible.contains(q)) textual = t; }
        case '!' -> { if (macros.contains(q)) textual = t; }
        case '@' -> { if (classes.contains(q)) textual = t; }
        case '#' -> { if (classes.contains(q)) all = t; }
        case '%' -> { if (reshaped.contains(q)) all = t; }
        default -> {
          int at = t.indexOf('$', t.indexOf('$') + 1);
          Boolean m = fns.get(at < 0 ? t : t.substring(0, at));
          if (m != null) { if (m) textual = t; else all = t; }
        }
      }
    }
    boolean part = ix.parent[d] >= 0 || (i.flags & Soft.PARTS) != 0, library = i.src.isEmpty();
    // all names of a namespace that has more now: only one who has such a name, or looked one up, can see a difference
    boolean more = false; if ((i.flags & Soft.REFER_ALL) != 0) for (int e : ix.deps[d]) more |= grown.contains(e);
    if (more) for (String t : i.touched)
      if ((t.charAt(0) == '^' || t.charAt(0) == '?') && added.contains(t.substring(t.indexOf('/') + 1))) all = "refers to all names of a namespace with a new one it had looked up: " + t.substring(1);
    boolean maybe = false;
    for (String s : simple) if (i.src.contains(s)) { maybe = true; break; }
    if (!maybe && textual == null && all == null) return null;
    if (part || library || i.src.contains("#=")) {
      if (textual == null && all == null && !(part && computes(d))) return null;
      return (library ? "a library used what differs" : "it is split into parts and may differ") + " (" + (all != null ? all : textual) + ")";
    }
    List<Object> forms = Soft.forms(i.src, i.src.contains("#?"));
    forms.removeIf(f -> head(f).equals("comment"));
    if (forms.isEmpty() || !head(forms.get(0)).equals("ns")) return "does not start with ns";
    String ns = ((Symbol) RT.second(forms.get(0))).getName();
    if (overlaps(tokens(forms.get(0)), gone)) { textual = "names what is gone"; if (all == null) return textual; }
    List<Set<String>> uses = new ArrayList<>();
    for (Object f : forms) uses.add(tokens(f));
    if (more) for (Set<String> t : uses.subList(1, uses.size())) for (String n : added) if (t.contains(n)) all = "refers to all names of a namespace with a new one it uses itself: " + n;
    Set<String> hot = new HashSet<>(simple);
    boolean[] differs = new boolean[forms.size()]; boolean explained = false;
    for (boolean again = true; again; ) {
      again = false;
      for (int k = 1; k < forms.size(); k++) if (!differs[k] && !head(forms.get(k)).equals("declare") && overlaps(uses.get(k), hot)) {
        differs[k] = again = explained = true;
        String n = defined(forms.get(k)); if (n != null) hot.add(n);
        if (n == null && definer(i, forms.get(k))) hot.add(((Symbol) RT.second(forms.get(k))).getName());
      }
    }
    if (textual == null && all == null) {
      // same classes; a value it keeps may have been computed from what changed
      for (int k = 1; k < forms.size(); k++) {
        String n = defined(forms.get(k)), h = head(forms.get(k));
        if (differs[k] && n != null && h.equals("def")) changed(ns, n, false, false, false);
        // whoever uses this name may get what differs through it
        if (differs[k] && n != null) simple.add(n);
      }
      return null;
    }
    if (all == null && !explained) all = textual + " without naming it";
    alone[d] = true;
    for (int k = 1; k < forms.size(); k++) {
      Object f = forms.get(k);
      if (all == null && !differs[k] || head(f).equals("declare")) continue;
      String n = defined(f);
      // (some-macro name ..) that only ever made a defn, by a macro that is as it was: a defn
      if (n == null && all == null && definer(i, f)) {
        n = ((Symbol) RT.second(f)).getName(); changed(ns, n, false, false, true); continue;
      }
      if (n == null) return "a form that is not a definition may differ (" + (all != null ? all : textual) + ")";
      if (type(f)) return "its type " + n + " may differ (" + (all != null ? all : textual) + ")";
      if (!inert(f)) return n + " is computed when loading (" + (all != null ? all : textual) + ")";
      boolean macro = head(f).equals("defmacro");
      changed(ns, n, macro || Soft.risky(RT.meta(RT.second(f))), macro, macro || !head(f).equals("def") || fn(Soft.last(f)));
    }
    Boot.log(ix.units[d] + ": outdated, " + (all != null ? all : textual));
    return null;
  }
}
