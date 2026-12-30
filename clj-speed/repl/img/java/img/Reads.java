package img;

import java.io.File;
import java.lang.reflect.Field;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.security.MessageDigest;
import java.util.*;
import java.util.concurrent.ConcurrentHashMap;
import java.util.function.BiConsumer;

/** What code read, apart from the class path, while it was compiled or loaded by the build: environment variables, system
 *  properties, files and directories. An input is a name "\u0001kind\targument"; its value is computed the same way by the
 *  build and by the check at start, and only a hash of it is stored. "\u0001taint\t.." marks what cannot be checked.
 *
 *  Every read is an input from the moment it happens, also one by code that merely runs: the value can stay in a var and get
 *  into later code from there. */
public final class Reads {
  static final char MARK = '\u0001';
  public static boolean isInput(String name) { return !name.isEmpty() && name.charAt(0) == MARK && name.indexOf('\t') > 1; }
  public static boolean isTaint(String name) { return name.startsWith("\u0001taint\t"); }
  public static boolean isTime(String name) { return name.equals("\u0001taint\ttime"); }

  // ---- values (build and start) ----
  private static final String ROOT = System.getProperty("user.dir");
  private static final Set<String> VOLATILE_ENV = Set.of("PWD", "OLDPWD", "SHLVL", "_", "TERM_SESSION_ID", "WINDOWID", "COLUMNS", "LINES",
      "ITERM_SESSION_ID", "TERM", "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "COLORTERM", "SSH_AUTH_SOCK", "SECURITYSESSIONID", "TMUX", "TMUX_PANE",
      "STARSHIP_SESSION_KEY", "XPC_FLAGS", "XPC_SERVICE_NAME", "__CFBundleIdentifier", "INSIDE_EMACS",
      "CLJ_IMAGE_CACHE", "CLJ_IMAGE_ENV_IGNORE", "CLJ_IMAGE_PREDICT", "CLJ_IMAGE_DELTA", "CLJ_IMAGE_DELTA_MAX", "CLJ_IMAGE_STRICT_PREFIX", "JDK_JAVA_OPTIONS", "JAVA_TOOL_OPTIONS", "JAVA_MAIN_CLASS", "CLJ_IMAGE_KEEP", "CLJ_IMAGE_JOBS", "CLJ_IMAGE_JVM_OPTS", "LEINLAUNCH_EXEC", "LEINLAUNCH_CACHE");

  private static String local(String v) { return v == null ? "absent" : "=" + v.replace(ROOT, "@P"); }
  private static boolean passing(String prop) {       // differs between the build JVM and a started one by itself
    return prop.startsWith("img.") || prop.startsWith("jdk.") || prop.startsWith("sun.") || prop.equals("java.class.path")
        || prop.equals("user.dir") || prop.equals("java.vm.info");
  }

  /** for messages */
  public static String describe(String name) {
    if (!isInput(name)) return name;
    int t = name.indexOf('\t'); String k = name.substring(1, t), a = name.substring(t + 1);
    switch (k) {
      case "env": return "environment variable " + a;
      case "prop": return "system property " + a;
      case "envnames": return "new environment variable" + current(name);
      case "propall": return "the system properties";
      case "zone": return "the time zone";
      case "list": return "the files in " + a;
      default: return a;
    }
  }

  public static String current(String name) {
    int t = name.indexOf('\t');
    String kind = name.substring(1, t), arg = name.substring(t + 1);
    switch (kind) {
      case "env": return local(System.getenv(arg));
      case "prop": return local(System.getProperty(arg));
      case "envnames": {      // those that were not there
        StringBuilder b = new StringBuilder();
        for (String k : new TreeSet<>(System.getenv().keySet())) if (!ignoredEnv(k) && !arg.contains("," + k + ",")) b.append(' ').append(k);
        return b.toString();
      }
      case "propall": {
        StringBuilder b = new StringBuilder();
        for (String k : new TreeSet<>(System.getProperties().stringPropertyNames())) if (!passing(k)) b.append(k).append(local(System.getProperty(k))).append('\0');
        return b.toString();
      }
      case "path": {
        File f = new File(arg);
        if (!f.exists()) return "absent";
        if (f.isDirectory()) return "dir";
        if (arg.endsWith(".jar")) return "jar:" + f.length() + ":" + f.lastModified();     // as for the class path
        try { return "file:" + HexFormat.of().formatHex(sha(Files.readAllBytes(f.toPath()))); }
        catch (Exception e) { return "unreadable"; }
      }
      case "zone": return TimeZone.getDefault().getID();
      case "exec": return "" + new File(arg).canExecute();
      case "list": {
        String[] l = new File(arg).list();
        if (l == null) return "none";
        Arrays.sort(l);
        return String.join("\0", l);
      }
      default: return name;
    }
  }
  private static byte[] sha(byte[] b) {
    try { return MessageDigest.getInstance("SHA-256").digest(b); } catch (Exception e) { throw new RuntimeException(e); }
  }
  public static long hashOf(String value) {
    byte[] d = sha(value.getBytes(StandardCharsets.UTF_8));
    long r = 0; for (int i = 0; i < 8; i++) r = r << 8 | (d[i] & 255);
    return r;
  }

  // ---- recording (build) ----
  /** told of every read when it happens: name, and whether the value can go into the classes being compiled (else the code reads again when it runs) */
  private static volatile BiConsumer<String, Boolean> listener;
  private static Thread main;
  private static final ConcurrentHashMap<String, String> SEEN = new ConcurrentHashMap<>();
  private static final List<String> ignored = new ArrayList<>();
  private static final Set<String> jars = new HashSet<>();

  /** the value the build saw first */
  public static String value(String name) { return SEEN.computeIfAbsent(name, Reads::current); }

  /** Connects to the agent's probes; false if the JVM was started without it. */
  public static boolean install(String[] ignore, BiConsumer<String, Boolean> to) throws Exception {
    Class<?> probe;
    try { probe = Class.forName("img.probe.Probe", true, null); } catch (ClassNotFoundException e) { return false; }
    main = Thread.currentThread(); listener = to;
    for (String s : ignore) ignored.add(new File(s).getAbsolutePath() + "/");
    ignored.add(System.getProperty("java.home") + "/");
    Collections.addAll(ignored, "/proc/", "/sys/", "/dev/", "/etc/localtime", "/usr/share/zoneinfo", "/usr/share/javazi");
    for (String s : Boot.jars()) jars.add(new File(s).getAbsolutePath());
    BiConsumer<String, Object[]> sink = Reads::hit;
    Field f = probe.getField("sink"); f.set(null, sink);
    return true;
  }

  private static final Field DELAY_FN;
  static { try { DELAY_FN = clojure.lang.Delay.class.getDeclaredField("fn"); DELAY_FN.setAccessible(true); } catch (NoSuchFieldException e) { throw new ExceptionInInitializerError(e); } }
  public static void stop() { listener = null; }

  private static final boolean WHO = Boolean.getBoolean("img.trace-reads"); private static final Set<String> SAID = ConcurrentHashMap.newKeySet();
  private static final StackWalker WALK = StackWalker.getInstance(StackWalker.Option.RETAIN_CLASS_REFERENCE);

  private record Caller(Class<?> who, List<StackWalker.StackFrame> stack) {}

  private static void hit(String kind, Object[] a) {
    // what this process wrote is its own output, not an input
    if (kind.equals("write") || kind.equals("open") && writes((Set<?>) a[1])) {
      String w = absolute(a[0]); if (w == null) return;
      Object[] o = a.length > 1 ? new Object[] {a[0], Set.of()} : a;
      if (kind.equals("open") && ((Set<?>) a[1]).contains(StandardOpenOption.READ)) hit("open", o);     // read and changed
      if (Trace.expanding() && !own()) Trace.java("write");
      written.add(w); return;
    }
    if (kind.equals("wprop")) { written.add("\0" + a[0]); return; }
    if (kind.equals("ref")) { Trace.changed(a[0]); return; }
    if (kind.equals("delay")) {
      // the agent sees a new delay only by its function (made): the object is not initialised yet at that point
      if (!((clojure.lang.Delay) a[0]).isRealized()) try { if (!Trace.isMade(DELAY_FN.get(a[0]))) Trace.changed(a[0]); } catch (IllegalAccessException e) { Trace.changed(a[0]); }
      return;
    }
    if (kind.equals("made")) { Trace.made(a[0]); return; }
    BiConsumer<String, Boolean> to = listener;
    if (to == null) return;
    boolean property = kind.startsWith("env") || kind.startsWith("prop");
    ClassLoader platform = ClassLoader.getPlatformClassLoader();
    // one walk, frame by frame: most events are decided by the first few frames, and the compiler's stack is deep
    Caller by = WALK.walk(s -> {
      Iterator<StackWalker.StackFrame> it = s.iterator();
      List<StackWalker.StackFrame> st = new ArrayList<>();
      // who asked: for a variable or property the direct caller, for the file system the first caller outside the JDK
      Class<?> who = null;
      while (it.hasNext()) {
        StackWalker.StackFrame f = it.next(); st.add(f);
        Class<?> c = f.getDeclaringClass();
        String n = c.getName();
        if (c == Reads.class || n.startsWith("img.probe.")) continue;
        if (property && (c == System.class || c == Integer.class || c == Boolean.class || c == Long.class || c == ProcessBuilder.class)) continue;
        boolean jdk = c.getClassLoader() == null || c.getClassLoader() == platform;
        if (!jdk) { who = c; break; }
        if (kind.equals("res")) continue;
        if (property || n.startsWith("jdk.internal.loader.") || c == ClassLoader.class) return null;   // the JDK's own business
      }
      if (who == null) return null;
      String w = who.getName();
      if (w.startsWith("img.") || w.equals("clojure.lang.RT") || w.equals("clojure.lang.DynamicClassLoader")) return null;
      while (it.hasNext()) st.add(it.next());
      return new Caller(who, st);
    });
    if (by == null) return;
    Class<?> who = by.who(); String w = who.getName(); List<StackWalker.StackFrame> st = by.stack();
    if (kind.endsWith("all") && !(clojure.lang.AFn.class.isAssignableFrom(who) || w.startsWith("clojure.lang.") || w.endsWith("__init"))) return;   // a Java library looks for its own settings among all
    if (kind.equals("envall")) {      // each variable for itself, so that a difference has a name
      List<String> l = new ArrayList<>(); StringBuilder names = new StringBuilder();
      for (String k : new TreeSet<>(System.getenv().keySet())) if (!ignoredEnv(k)) { names.append(',').append(k); l.add(MARK + "env\t" + k); }
      l.add(MARK + "envnames\t" + names + ","); for (String s : l) value(s);
      if (Trace.compiling()) for (String s : l) to.accept(s, true); else Flow.hold(l, s -> to.accept(s, false));
      return;
    }
    String name = name(kind, a);
    if (name == null) return;
    // clj-reload looks at all files of the project, to know what changed later on; what it notes reaches no macro
    for (StackWalker.StackFrame f : st) if (f.getClassName().startsWith("clj_reload.")) return;
    boolean compiling = Trace.compiling();
    // background threads of a library look at the clock and the network all the time; a file that runs reads again
    if (isTaint(name) && (Thread.currentThread() != main || !compiling)) return;
    // random numbers are seeded from the names of temporary files
    for (StackWalker.StackFrame f : st) if (f.getClassName().startsWith("sun.security.") || f.getClassName().startsWith("java.security.SecureRandom")) return;
    if (WHO && SAID.add(name)) System.out.println("READ " + name.replace('\u0001', ' ') + " " + st.stream().skip(3).limit(14).map(f -> f.getClassName()).toList());
    if (isInput(name) && !isTaint(name)) value(name);
    to.accept(name, compiling);
  }
  /** names that differ from one terminal to the next; more, with * at the end if wanted, in CLJ_IMAGE_ENV_IGNORE */
  private static boolean ignoredEnv(String k) {
    if (VOLATILE_ENV.contains(k)) return true;
    String more = System.getenv("CLJ_IMAGE_ENV_IGNORE");
    if (more != null) for (String p : more.trim().split("[ ,]+")) if (p.equals(k) || p.endsWith("*") && k.startsWith(p.substring(0, p.length() - 1))) return true;
    return false;
  }

  /** the build itself writes: class files, its own notes */
  private static boolean own() {
    ClassLoader platform = ClassLoader.getPlatformClassLoader();
    return WALK.walk(s -> s.map(StackWalker.StackFrame::getDeclaringClass)
        .filter(c -> !(c == Reads.class || c.getClassLoader() == null || c.getClassLoader() == platform))
        .findFirst().map(c -> c.getName().startsWith("img.") || c.getName().startsWith("clojure.lang.")).orElse(true));
  }
  /** for System/currentTimeMillis and nanoTime, which the agent cannot change (Trace.forBuild) */
  static void time() {
    BiConsumer<String, Boolean> to = listener;
    if (to != null && Thread.currentThread() == main && Trace.compiling()) to.accept(MARK + "taint\ttime", true);
  }

  private static final Set<String> written = ConcurrentHashMap.newKeySet();
  private static boolean writes(Set<?> o) { return o.contains(StandardOpenOption.WRITE) || o.contains(StandardOpenOption.APPEND); }
  private static String absolute(Object f) {
    String p;
    if (f instanceof Path q) { if (q.getFileSystem() != FileSystems.getDefault()) return null; p = q.toString(); }
    else p = ((File) f).getPath();
    return new File(p.isEmpty() ? "." : p).getAbsolutePath();
  }

  private static String name(String kind, Object[] a) {
    switch (kind) {
      case "env": case "prop": {
        String k = (String) a[0];
        return k == null || kind.equals("prop") && (passing(k) || written.contains("\0" + k)) ? null : MARK + kind + "\t" + k;
      }
      case "envall": case "propall": return MARK + kind + "\t";
      case "res": {
        String n = (String) a[0];
        return n == null || n.isEmpty() || n.endsWith(".class") ? null : n;      // a name on the class path, as Overlay reports it
      }
      case "url": {
        String p = ((java.net.URL) a[0]).getProtocol();
        return p.equals("file") || p.equals("jar") || p.equals("jrt") ? null : MARK + "taint\turl";
      }
      case "zone": return MARK + "zone\t";
      case "proc": case "net": case "time": return MARK + "taint\t" + kind;
    }
    String abs = absolute(a[0]);
    if (abs == null || jars.contains(abs) || written.contains(abs)) return null;
    String p;
    for (String i : ignored) if ((abs + "/").startsWith(i)) return null;
    if (abs.equals(ROOT)) p = "."; else if (abs.startsWith(ROOT + "/")) p = abs.substring(ROOT.length() + 1); else p = abs;
    if (kind.equals("mtime")) return MARK + "taint\tmtime";
    if (kind.equals("exec")) return MARK + "exec\t" + p;
    return MARK + (kind.equals("list") ? "list" : "path") + "\t" + p;
  }
}
