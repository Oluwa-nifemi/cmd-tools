package img.probe;

import java.util.function.BiConsumer;

/** Build only, on the boot class path: what the instrumented JDK entry points call. */
public final class Probe {
  public static volatile BiConsumer<String, Object[]> sink;
  private static final ThreadLocal<Boolean> BUSY = new ThreadLocal<>();

  public static void hit(String kind, Object a) { if (sink != null) send(kind, new Object[] {a}); }
  public static void hit2(String kind, Object a, Object b) { if (sink != null) send(kind, new Object[] {a, b}); }

  private static void send(String kind, Object[] a) {
    BiConsumer<String, Object[]> s = sink;
    if (s == null || BUSY.get() != null) return;      // what the recorder itself reads is not an input
    BUSY.set(Boolean.TRUE);
    try { s.accept(kind, a); } finally { BUSY.remove(); }
  }
}
