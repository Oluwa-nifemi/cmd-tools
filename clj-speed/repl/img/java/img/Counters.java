package img;

import clojure.lang.*;
import java.io.*;
import java.nio.file.Files;
import java.util.*;

/** Counters of libraries that number what their macros expand to. Compiled code holds the numbers it got; so that no number is
 *  given twice, the image notes for each unit how far the counter was when the unit was complete, and a start sets it to that. */
public final class Counters {
  /** vars whose value is dereferenced for the number and called with :set and a number (taoensso.encore/Counter) */
  private static final String NAME = "callsite-counter"; private static final String[] NS = {"taoensso.timbre", "taoensso.encore.signals"};
  private static Object counter(String ns) {
    Namespace n = Namespace.find(Symbol.intern(ns)); if (n == null) return null;
    Object v = n.getMappings().valAt(Symbol.intern(NAME));
    Object c = v instanceof Var && ((Var) v).ns == n ? ((Var) v).getRawRoot() : null;
    return c instanceof IDeref && c instanceof IFn ? c : null;
  }
  private static long now(String ns) { Object c = counter(ns); Object x = c == null ? null : ((IDeref) c).deref(); return x instanceof Number ? ((Number) x).longValue() : -1; }
  /** N,N in the order of NS; -1 without one */
  public static String now() { return now(NS[0]) + "," + now(NS[1]); }
  public static void atLeast(String t) {
    String[] ns = t.split(",");
    for (int i = 0; i < NS.length; i++) {
      long n = Long.parseLong(ns[i]);
      if (n > 0 && now(NS[i]) < n) { Object c = counter(NS[i]); if (c != null) ((IFn) c).invoke(Keyword.intern(null, "set"), n); }
    }
  }

  static Map<String, String> read(File f) throws IOException {
    Map<String, String> m = new HashMap<>();
    if (f.exists()) for (String l : Files.readAllLines(f.toPath())) { int i = l.indexOf(' '); m.put(l.substring(i + 1), l.substring(0, i)); }
    return m;
  }
}
