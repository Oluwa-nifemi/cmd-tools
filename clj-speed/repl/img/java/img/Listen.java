package img;

import clojure.lang.*;
import java.nio.file.*;

/** -Dimg.up=FILE: written as soon as nREPL listens, by this process itself. (.nrepl-port says it too, but nREPL deletes it when it stops, so
 *  whoever looks from outside can miss a short session.) nrepl.server/start-server is replaced for its first call only. */
final class Listen extends RestFn {
  private final Var var; private final Object original; private final Path note;
  private Listen(Var v, Object o, Path n) { var = v; original = o; note = n; }

  static void install() {
    String f = System.getProperty("img.up");
    Namespace ns = Namespace.find(Symbol.intern("nrepl.server"));
    Var v = f == null || ns == null ? null : ns.findInternedVar(Symbol.intern("start-server"));
    if (v == null || !(v.getRawRoot() instanceof IFn)) return;
    v.bindRoot(new Listen(v, v.getRawRoot(), Path.of(f)));
  }
  public int getRequiredArity() { return 0; }
  protected Object doInvoke(Object args) {
    synchronized (var) { if (var.getRawRoot() == this) var.bindRoot(original); }     // also if the call fails
    Object server = ((IFn) original).applyTo((ISeq) args);
    try { Files.writeString(note, ProcessHandle.current().pid() + "\n"); } catch (java.io.IOException x) { Boot.log("no note: " + x); }
    return server;
  }
}
