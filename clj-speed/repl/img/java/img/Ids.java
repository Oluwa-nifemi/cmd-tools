package img;

import java.util.*;

/** Numbers in generated names (fn__N, auto-gensyms). Stock takes them from one counter, so an edit renames every class
 *  compiled after it. Here each unit compiled by a build gets ranges of its own, found from its path alone: the same unit
 *  gets the same names in every build unless another unit was there first. Everything else (run time, units compiled from
 *  source at start) numbers from RUNTIME, above all ranges, so no name compiled into an image is made again. */
public final class Ids {
  public static final int BASE = 1 << 20, SIZE = 1 << 16, SLOTS = 1 << 14, RUNTIME = BASE + SLOTS * SIZE;
  private static final BitSet used = new BitSet(SLOTS);
  private static List<Integer> current;       // the slots of the unit being compiled

  private static int take(int from) {
    int s = used.nextClearBit(from & (SLOTS - 1));
    if (s >= SLOTS) s = used.nextClearBit(0);
    if (s >= SLOTS) throw new IllegalStateException("clj-image: no free range of generated names");
    used.set(s);
    return s;
  }
  private static int start(int slot) { return BASE + slot * SIZE; }

  /** true if no unit of this build has any of these ranges: its classes can be used beside theirs */
  public static synchronized boolean free(Iterable<?> slots) {
    if (slots != null) for (Object s : slots) if (used.get(((Number) s).intValue())) return false;
    return true;
  }
  public static synchronized void claim(Iterable<?> slots) { if (slots != null) for (Object s : slots) used.set(((Number) s).intValue()); }

  private static final class Outer { List<Integer> slots; long counter; }
  /** numbers from a range of this unit until leave */
  public static synchronized Object enter(String unit) {
    Outer o = new Outer(); o.slots = current;
    int s = take(unit.hashCode()); current = new ArrayList<>(); current.add(s);
    o.counter = clojure.lang.RT.ids(start(s), start(s) + SIZE);
    return o;
  }
  /** back to the range before; returns the slots the unit took */
  public static synchronized List<Integer> leave(Object outer) {
    Outer o = (Outer) outer; List<Integer> r = current; current = o.slots;
    clojure.lang.RT.ids((int) (o.counter >>> 32), (int) o.counter);
    return r;
  }
  /** more ids than one range holds: another free one, never a neighbour's */
  public static synchronized int overflow(int i) {
    if (current == null || i < clojure.lang.RT.idLimit()) return clojure.lang.RT.nextID();
    int s = take(current.get(current.size() - 1) + 1); current.add(s);
    clojure.lang.RT.ids(start(s) + 1, start(s) + SIZE);
    return start(s);
  }
}
