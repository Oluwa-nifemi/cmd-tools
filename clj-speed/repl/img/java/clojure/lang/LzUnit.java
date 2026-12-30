package clojure.lang;

/** Superclass of the loader classes (ns__init) our compiler emits. */
public abstract class LzUnit {
  /** a new instance of the i-th top-level fn of the unit */
  public abstract Object mk(int i);
  /** Runs the forms of the file. Not in the class initialiser, as stock Clojure does it: mk is called by whichever thread
   *  first uses a def, and would wait for the class initialisation, that is for the end of the file. */
  public void boot() { }

  private static final ThreadLocal<Object[]> LOADING = new ThreadLocal<>();
  /** The class initialiser of a loader class calls this and nothing else. */
  public static void ready(LzUnit u) {
    Object[] l = LOADING.get();
    if (l != null && l[0].equals(u.getClass().getName())) l[1] = u;
    else u.boot();                       // someone else initialises the class: as stock
  }
  /** Loads the file whose loader class this is; stock classes run it in their initialiser. */
  public static void load(String cls, ClassLoader l) throws ClassNotFoundException {
    Object[] mine = {cls, null}, outer = LOADING.get();
    LOADING.set(mine);
    try { Class.forName(cls, true, l); }
    finally { LOADING.set(outer); }
    if (mine[1] == null) return;
    try { ((LzUnit) mine[1]).boot(); }
    catch (Compiler.CompilerException e) { throw e; }
    catch (Throwable e) {                // the exception that Compiler.load throws
      String base = cls.substring(0, cls.length() - RT.LOADER_SUFFIX.length()).replace('.', '/');
      throw new Compiler.CompilerException(base + (l.getResource(base + ".clj") != null ? ".clj" : ".cljc"),
          ((Number) Compiler.LINE.deref()).intValue(), ((Number) Compiler.COLUMN.deref()).intValue(), null,
          Compiler.CompilerException.PHASE_EXECUTION, e);
    }
  }
}
