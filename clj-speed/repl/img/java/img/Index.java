package img;

import java.io.*;
import java.nio.file.*;
import java.nio.file.attribute.BasicFileAttributes;
import java.util.*;
import java.util.concurrent.*;
import java.util.concurrent.atomic.*;
import java.util.zip.*;

/** What the image was built from, and the single pass that decides at start what is still valid.
 *  Project files are compared by content (size + CRC32 + CRC32C) on every start; no project timestamp is trusted.
 *  Jars are compared by size and mtime, as the JVM does for the AOT cache. */
public final class Index {
  static final int MAGIC = 0x494d4736;
  public static final int STOCK = 1;   // jar that ships its own AOT classes: loaded the normal way

  public static final int SOURCE = 2;  // cannot be compiled to a class file: it and its dependents always load from source

  public String env;                   // java runtime, clojure version, compiler options ...
  public String[] jars; public long[] jarSize, jarTime;
  public int ndirs;
  public String[] files;               // paths relative to a project directory: sources, resources read by macros, classes
  /** Its macros change state while they expand: always loaded from source, but with the types of the image, so that what is linked
   *  to them stays valid. */
  public static final int ALONE = 4;
  /** fsize of a directory that was looked up as a resource; the hash is that of its names */ public static final int DIR = -3;
  static final int INPUT = -2;         // fdir of what is not on the class path: an environment variable, a file read by its path .. (see Reads)
  public int[] fdir;                   // directory (position on the class path) that held it; -1: not in any project dir
  public long[] fsize, fhash;
  public String[] units;               // in load order: dependencies come first
  public int[] flags;
  public int[] parent;                 // unit this one is a part of (in-ns file), or -1
  public int[][] deps;                 // units
  public int[][] fdeps;                // files: own source (.clj and .cljc names), resources
  public String[][] classes;           // only in the .cls file
  // The order of events while the image was built, as numbers that only grow. A start repeats the same events until the first
  // one that reads something else than the build did; everything that was complete by then is what it would be from source.
  public int[] start, nsEnd, end;      // per unit: its source was read; its ns form was done (0: none); it was loaded
  public int[] src, nsLen; public long[] nsHash;   // per unit: file that is its source (-1: in no project directory), and that file's text up to the end of the ns form
  public int[] first;                  // per file: first read as something else than a unit's own source; NEVER: no load read it
  public static final int NEVER = Integer.MAX_VALUE;

  // ---- writing ----
  public void write(File idx, File cls) throws IOException {
    try (DataOutputStream o = new DataOutputStream(new BufferedOutputStream(new FileOutputStream(idx)))) {
      o.writeInt(MAGIC); o.writeUTF(env);
      o.writeInt(jars.length);
      for (int i = 0; i < jars.length; i++) { o.writeUTF(jars[i]); o.writeLong(jarSize[i]); o.writeLong(jarTime[i]); }
      o.writeInt(ndirs);
      o.writeInt(files.length);
      for (int i = 0; i < files.length; i++) { o.writeUTF(files[i]); o.writeInt(fdir[i]); o.writeLong(fsize[i]); o.writeLong(fhash[i]); o.writeInt(first[i]); }
      o.writeInt(units.length);
      for (int i = 0; i < units.length; i++) {
        o.writeUTF(units[i]); o.writeInt(flags[i]); o.writeInt(parent[i]); ints(o, deps[i]); ints(o, fdeps[i]);
        o.writeInt(start[i]); o.writeInt(nsEnd[i]); o.writeInt(end[i]); o.writeInt(src[i]); o.writeInt(nsLen[i]); o.writeLong(nsHash[i]);
      }
      o.writeInt(MAGIC);
    }
    try (DataOutputStream o = new DataOutputStream(new BufferedOutputStream(new FileOutputStream(cls)))) {
      o.writeInt(units.length);
      for (String[] cs : classes) { o.writeInt(cs.length); for (String c : cs) o.writeUTF(c); }
    }
  }
  private static void ints(DataOutputStream o, int[] a) throws IOException { o.writeInt(a.length); for (int x : a) o.writeInt(x); }
  private static int[] ints(DataInputStream i) throws IOException { int[] a = new int[i.readInt()]; for (int k = 0; k < a.length; k++) a[k] = i.readInt(); return a; }

  public static Index read(File idx) throws IOException {
    DataInputStream i = new DataInputStream(new ByteArrayInputStream(Files.readAllBytes(idx.toPath())));
    Index x = new Index();
    if (i.readInt() != MAGIC) throw new IOException("bad index");
    x.env = i.readUTF();
    int n = i.readInt(); x.jars = new String[n]; x.jarSize = new long[n]; x.jarTime = new long[n];
    for (int k = 0; k < n; k++) { x.jars[k] = i.readUTF(); x.jarSize[k] = i.readLong(); x.jarTime[k] = i.readLong(); }
    x.ndirs = i.readInt();
    n = i.readInt(); x.files = new String[n]; x.fdir = new int[n]; x.fsize = new long[n]; x.fhash = new long[n]; x.first = new int[n];
    for (int k = 0; k < n; k++) { x.files[k] = i.readUTF(); x.fdir[k] = i.readInt(); x.fsize[k] = i.readLong(); x.fhash[k] = i.readLong(); x.first[k] = i.readInt(); }
    n = i.readInt(); x.units = new String[n]; x.flags = new int[n]; x.parent = new int[n]; x.deps = new int[n][]; x.fdeps = new int[n][];
    x.start = new int[n]; x.nsEnd = new int[n]; x.end = new int[n]; x.src = new int[n]; x.nsLen = new int[n]; x.nsHash = new long[n];
    for (int k = 0; k < n; k++) { x.units[k] = i.readUTF(); x.flags[k] = i.readInt(); x.parent[k] = i.readInt(); x.deps[k] = ints(i); x.fdeps[k] = ints(i);
      x.start[k] = i.readInt(); x.nsEnd[k] = i.readInt(); x.end[k] = i.readInt(); x.src[k] = i.readInt(); x.nsLen[k] = i.readInt(); x.nsHash[k] = i.readLong(); }
    if (i.readInt() != MAGIC) throw new IOException("truncated index");
    return x;
  }

  public static boolean typeName(String c) { String s = c.substring(c.lastIndexOf('.') + 1); return s.indexOf('$') < 0 && !s.startsWith("compile__stub") && !s.endsWith("__init"); }

  /** softTypes: receives the type classes of units that are outdated alone */
  public static Set<String> staleClasses(File cls, boolean[] stale, boolean[] soft, Set<String> softTypes) throws IOException {
    Set<String> r = ConcurrentHashMap.newKeySet();
    DataInputStream i = new DataInputStream(new ByteArrayInputStream(Files.readAllBytes(cls.toPath())));
    int n = i.readInt();
    for (int u = 0; u < n; u++) { int m = i.readInt(); for (int k = 0; k < m; k++) { String c = i.readUTF(); if (stale[u]) (soft != null && soft[u] && typeName(c) ? softTypes : r).add(c); } }
    return r;
  }

  // ---- checking ----
  public static long hash(byte[] b) { return hash(b, b.length); }
  public static long hash(byte[] b, int n) {
    CRC32 a = new CRC32(); a.update(b, 0, n);
    CRC32C c = new CRC32C(); c.update(b, 0, n);
    return a.getValue() << 32 | c.getValue();
  }

  static final class Node { final Map<String, Node> kids = new HashMap<>(); final Map<String, Integer> files = new HashMap<>(); }

  /** Reason the whole image is unusable, or null. */
  public String rejectReason(String envNow, String[] jarsNow, int ndirsNow) {
    if (!env.equals(envNow)) return "Java, Clojure or compiler options changed";
    if (ndirs != ndirsNow) return "number of project directories changed";
    return null;
  }

  /** Files that differ from the recorded state. */ public boolean[] bad;
  /** project directory that has the file now, or -1 */ public int[] nowDir;
  /** when the pass began, and the modification time each compared file had just before it was read */ public long checkedAt; public long[] mtime;
  /** True if the file still is what the pass compared: an edit after the pass gives it a time not before
   *  checkedAt (less 20 ms: file systems stamp with a clock that ticks every few ms). */
  boolean untouched(int f, File now) { long t = now.lastModified(); return mtime[f] != 0 && t == mtime[f] && t < checkedAt - 20 && now.length() == fsize[f]; }
  /** Result of the pass: which units cannot be used. */
  public boolean[] stale; /** neither the unit nor anything it was compiled against is a project file */ public boolean[] jarOnly; public int nstale, changedFiles; public String jarProblem;

  /** One pass over all inputs. Finds, for every recorded file name, the first project directory that has it now,
   *  walking only directories that can hold a recorded name, then compares the content. */
  public void check(File[] dirs, int threads) throws Exception {
    final int[] unitOf = new int[files.length]; Arrays.fill(unitOf, -1);
    for (int u = 0; u < units.length; u++) if (src[u] >= 0) unitOf[src[u]] = u;
    final boolean[] sameNs = new boolean[files.length];
    Node root = new Node();
    for (int f = 0; f < files.length; f++) if (fdir[f] != INPUT) {
      Node n = root; String p = files[f]; int s = 0, e;
      while ((e = p.indexOf('/', s)) >= 0) { n = n.kids.computeIfAbsent(p.substring(s, e), k -> new Node()); s = e + 1; }
      n.files.put(p.substring(s), f);
    }
    final int[] nowDir = this.nowDir = new int[files.length]; Arrays.fill(nowDir, -1);
    File[] nowFile = new File[files.length]; final boolean[] more = new boolean[files.length];
    for (int d = dirs.length - 1; d >= 0; d--) walk(root, dirs[d], d, nowDir, nowFile, more);
    for (int f = 0; f < files.length; f++) if (fdir[f] != INPUT && odd(files[f]))
      for (int d = dirs.length - 1; d >= 0; d--) { File x = new File(dirs[d], files[f]); if (x.exists()) { nowDir[f] = d; more[f] = true; nowFile[f] = x; } }
    final boolean[] bad = this.bad = new boolean[files.length]; checkedAt = System.currentTimeMillis(); mtime = new long[files.length];
    AtomicInteger next = new AtomicInteger(); int total = files.length + jars.length;
    AtomicReference<Throwable> err = new AtomicReference<>();
    Runnable work = () -> {
      try {
        for (int b; (b = next.getAndAdd(16)) < total; )
          for (int k = b; k < Math.min(total, b + 16); k++)
            if (k < files.length) {
              if (fdir[k] == INPUT) bad[k] = Reads.hashOf(Reads.current(files[k])) != fhash[k];
              else if (nowDir[k] < 0 || fdir[k] < 0) bad[k] = nowDir[k] >= 0 || fdir[k] >= 0;   // appeared or gone
              else {
                byte[] c; mtime[k] = nowFile[k].lastModified();      // before the content is read
                if (nowFile[k].isDirectory() || fsize[k] == DIR) { bad[k] = !nowFile[k].isDirectory() || fsize[k] != DIR || names(nowFile[k]) != fhash[k]; continue; }
                try (FileInputStream in = new FileInputStream(nowFile[k])) { c = in.readAllBytes(); }
                bad[k] = c.length != fsize[k] || copies(hash(c), dirs, files[k], nowDir[k], more[k]) != fhash[k];
                int u = unitOf[k];
                if (bad[k] && u >= 0 && fsize[k] >= 0 && nsLen[u] > 0 && c.length >= nsLen[u]) sameNs[k] = hash(c, nsLen[u]) == nsHash[u];
              }
            } else {
              int j = k - files.length; File f = new File(jars[j]);
              if (f.length() != jarSize[j] || f.lastModified() != jarTime[j]) jarProblem = jars[j];
            }
      } catch (Throwable t) { err.set(t); }
    };
    Thread[] ts = new Thread[threads - 1];
    for (int t = 0; t < ts.length; t++) { ts[t] = new Thread(work, "img-check"); ts[t].setDaemon(true); ts[t].start(); }
    work.run();
    for (Thread t : ts) t.join();
    if (err.get() != null) throw new IOException(err.get());

    boolean classChanged = false;
    for (int f = 0; f < files.length; f++) if (bad[f] && cls(f)) classChanged = true;
    int n = units.length; own = new boolean[n];
    if (Boot.PREDICT) {
      for (int f = 0; f < files.length; f++) if (bad[f]) changedFiles++;
      for (int u = 0; u < n; u++) {
        boolean s = (flags[u] & SOURCE) != 0;
        for (int f : fdeps[u]) { s |= bad[f]; if (classChanged && fdir[f] >= 0) s = true; }
        own[u] = s;
      }
      softPossible = !classChanged;
      exact = changedFiles == 0;
      propagate(own.clone(), new boolean[n]);
      return;
    }
    // when the first input that is different now was read
    int[] t = first.clone();
    Map<String, Integer> byName = new HashMap<>();
    for (int f = 0; f < files.length; f++) if (bad[f]) byName.put(files[f], f);
    if (!byName.isEmpty())
      for (int u = 0; u < n; u++)
        for (String e : EXTS) {
          Integer f = byName.get(units[u] + e);
          if (f != null) t[f] = Math.min(t[f], sameNs[f] && src[u] == f && nsEnd[u] > 0 ? nsEnd[u] : start[u]);
        }
    limit = NEVER;
    for (int f = 0; f < files.length; f++) if (bad[f]) {
      if (cls(f)) t[f] = 0;                 // may be anything's class
      if (t[f] == NEVER) continue;                               // no load reads it (tests)
      changedFiles++;
      if (cause == null || t[f] < limit) { limit = t[f]; cause = Reads.describe(files[f]); }
    }
    exact = limit == NEVER;
    boolean[] alone = new boolean[n];
    for (int u = 0; u < n; u++) alone[u] = (flags[u] & ALONE) != 0;
    boolean safeDepGraph = !exact && !Boolean.getBoolean("img.strict-prefix");
    if (safeDepGraph) {
      for (int f = 0; f < files.length; f++) if (bad[f] && t[f] != NEVER) {
        int u = unitOf[f];
        if (fdir[f] < 0 || nowDir[f] < 0 || cls(f) || fsize[f] == DIR || u < 0
            || first[f] != NEVER || (flags[u] & (SOURCE | ALONE)) != 0 || parent[u] >= 0 || units[u].equals("user")) {
          safeDepGraph = false;
          break;
        }
      }
    }
    depGraph = safeDepGraph;
    if (depGraph) {
      for (int u = 0; u < n; u++) own[u] = (flags[u] & SOURCE) != 0 || (src[u] >= 0 && bad[src[u]]);
    } else {
      for (int u = 0; u < n; u++) own[u] = (flags[u] & SOURCE) != 0 || end[u] > limit;
    }
    propagate(own.clone(), alone);
  }
  private boolean cls(int f) { return fdir[f] != INPUT && files[f].endsWith(".class"); }
  private static final String[] EXTS = {".clj", ".cljc", "__init.class"};
  /** Units whose load was complete at this time are valid. */ public int limit = NEVER;
  /** Nothing that the image was built from is different. */ public boolean exact;
  /** Used dependency-graph invalidation instead of the linear load-order cutoff. */ public boolean depGraph;

  /** units with a changed input of their own */ public boolean[] own;
  /** units that are outdated but whose dependents are not */ public boolean[] soft;
  public boolean softPossible;
  /** units that are outdated alone and whose types are redefined too: everything linked to them is outdated by itself */ boolean[] fresh;
  /** the first changed file; when predicting, the file that outdates the most units, and why (see Soft) */ String cause;
  /** the class path has other jars than the image was built with; the remaining units are valid, the AOT cache is not */ public boolean jarsChanged; /** units that use a changed jar */ public boolean[] jarHit; public String jarNote;

  /** hard: outdated together with everything that depends on it. soft: only the unit itself is outdated. */
  void propagate(boolean[] hard, boolean[] soft) {
    int n = units.length;
    for (boolean again = true; again; ) {           // one round, unless parts come after their parent
      again = false;
      for (int u = 0; u < n; u++) {
        if (hard[u] && parent[u] >= 0 && !hard[parent[u]]) { hard[parent[u]] = true; again = true; }
        if (!hard[u]) {
          boolean s = parent[u] >= 0 && hard[parent[u]];
          for (int d : deps[u]) if (hard[d]) { s = true; break; }
          if (s) { hard[u] = true; again = true; }
        }
      }
    }
    for (int u = 0; u < n; u++) soft[u] &= !hard[u];
    this.soft = soft;
    stale = new boolean[n]; nstale = 0;
    for (int u = 0; u < n; u++) if (stale[u] = hard[u] || soft[u] || fresh != null && fresh[u]) nstale++;
    jarOnly = new boolean[n];
    for (int u = 0; u < n; u++) jarOnly[u] = !stale[u];
    for (boolean again = true; again; ) {
      again = false;
      for (int u = 0; u < n; u++) if (jarOnly[u]) {
        boolean ok = parent[u] < 0 || jarOnly[parent[u]];
        for (int f : fdeps[u]) ok &= fdir[f] < 0;
        for (int d : deps[u]) ok &= jarOnly[d];
        if (!ok) { jarOnly[u] = false; again = true; }
      }
    }
  }

  /** getResources and data_readers.clj see also the copies in later project directories */
  public static long copies(long h, File[] dirs, String name, int first, boolean more) throws IOException {
    if (more) for (int d = first + 1; d < dirs.length; d++) { File f = new File(dirs[d], name); if (f.isFile()) h = h * 31 + hash(Files.readAllBytes(f.toPath())); }
    return h;
  }
  public static long names(File dir) {
    String[] l = dir.list(); if (l == null) l = new String[0]; Arrays.sort(l);
    return hash(String.join("\0", l).getBytes(java.nio.charset.StandardCharsets.UTF_8));
  }
  /** a name that the walk over the directories does not meet as it is written */
  private static boolean odd(String n) { return n.startsWith("/") || n.endsWith("/") || n.contains("//") || ("/" + n + "/").contains("/./") || ("/" + n + "/").contains("/../"); }

  private static void walk(Node n, File dir, int d, int[] nowDir, File[] nowFile, boolean[] more) {
    String[] names = dir.list();
    if (names == null) return;
    for (String s : names) {
      Integer f = n.files.get(s);
      if (f != null) { File x = new File(dir, s); if (x.exists()) { more[f] = nowDir[f] >= 0; nowDir[f] = d; nowFile[f] = x; } }
      Node k = n.kids.get(s);
      if (k != null) walk(k, new File(dir, s), d, nowDir, nowFile, more);
    }
  }
}
