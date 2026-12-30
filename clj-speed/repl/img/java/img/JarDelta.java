package img;

import java.io.*;
import java.nio.file.Files;
import java.util.*;
import java.util.zip.*;

/** A class path whose jars differ from the image's: which units are still valid.
 *  image.jix holds, per jar, the Java packages in it and whether it has data readers, and per unit the jar of its source, the
 *  resources it looked up with the jars that had them, and every package its compiled classes mention (with the packages of all supertypes of the classes
 *  mentioned). A unit is outdated if its own jar was replaced, if a changed jar has one of those packages or holds a file for the
 *  same unit, or has or had a resource it looked up. Jars that moved relative to the others count as changed. */
public final class JarDelta {
  /** build */
  public static void write(File out, String[][] jarPkgs, boolean[] readers, int[] jarOf, String[] resNames, int[][] resJars, int[][] unitRes, String[][] unitPkgs) throws IOException {
    LinkedHashMap<String, Integer> ids = new LinkedHashMap<>();
    for (String[][] a : new String[][][]{jarPkgs, unitPkgs}) for (String[] b : a) for (String s : b) ids.putIfAbsent(s, ids.size());
    try (DataOutputStream o = new DataOutputStream(new BufferedOutputStream(new FileOutputStream(out)))) {
      o.writeInt(ids.size()); for (String s : ids.keySet()) o.writeUTF(s);
      o.writeInt(jarPkgs.length);
      for (int j = 0; j < jarPkgs.length; j++) { o.writeBoolean(readers[j]); o.writeInt(jarPkgs[j].length); for (String s : jarPkgs[j]) o.writeInt(ids.get(s)); }
      o.writeInt(resNames.length);
      for (int r = 0; r < resNames.length; r++) { o.writeUTF(resNames[r]); o.writeInt(resJars[r].length); for (int j : resJars[r]) o.writeInt(j); }
      o.writeInt(jarOf.length);
      for (int u = 0; u < jarOf.length; u++) { o.writeInt(jarOf[u]); o.writeInt(unitRes[u].length); for (int r : unitRes[u]) o.writeInt(r); o.writeInt(unitPkgs[u].length); for (String s : unitPkgs[u]) o.writeInt(ids.get(s)); }
    }
  }

  /** names of the entries, packages with classes */
  public static Set<String> packages(File jar, Set<String> files) throws IOException {
    Set<String> r = new TreeSet<>();
    if (jar.isFile()) try (ZipFile z = new ZipFile(jar)) {
      for (Enumeration<? extends ZipEntry> e = z.entries(); e.hasMoreElements(); ) {
        String n = e.nextElement().getName(); if (files != null) files.add(n);
        if (n.endsWith(".class") && !n.startsWith("META-INF/")) r.add(n.substring(0, Math.max(0, n.lastIndexOf('/'))));
      }
    }
    return r;
  }
  public static boolean readers(Set<String> files) { return files.contains("data_readers.clj") || files.contains("data_readers.cljc"); }

  /** Marks outdated units in ix.own; returns the reason if nothing can be kept. */
  static String apply(Index ix, File jix, String[] now) throws IOException {
    if (!jix.exists()) return "class path changed";
    int n = ix.jars.length, m = now.length;
    boolean[] same = new boolean[n];
    for (int j = 0; j < n; j++) { File f = new File(ix.jars[j]); same[j] = f.length() == ix.jarSize[j] && f.lastModified() == ix.jarTime[j]; }
    // longest common subsequence of unchanged jars; class paths are nearly equal, so strip the ends first
    int a = 0, b = 0;
    while (a < n && a < m && same[a] && ix.jars[a].equals(now[a])) a++;
    while (b < n - a && b < m - a && same[n - 1 - b] && ix.jars[n - 1 - b].equals(now[m - 1 - b])) b++;
    int p = n - a - b, q = m - a - b; int[][] l = new int[p + 1][q + 1];
    for (int i = p - 1; i >= 0; i--) for (int k = q - 1; k >= 0; k--)
      l[i][k] = same[a + i] && ix.jars[a + i].equals(now[a + k]) ? l[i + 1][k + 1] + 1 : Math.max(l[i + 1][k], l[i][k + 1]);
    boolean[] gone = new boolean[n]; List<String> added = new ArrayList<>();
    for (int i = 0, k = 0; i < p || k < q; ) {
      if (i < p && k < q && same[a + i] && ix.jars[a + i].equals(now[a + k])) { i++; k++; }
      else if (k == q || i < p && l[i + 1][k] >= l[i][k + 1]) gone[a + i++] = true;
      else added.add(now[a + k++]);
    }
    DataInputStream in = new DataInputStream(new ByteArrayInputStream(Files.readAllBytes(jix.toPath())));
    String[] pk = new String[in.readInt()]; for (int i = 0; i < pk.length; i++) pk[i] = in.readUTF();
    BitSet hit = new BitSet(pk.length);
    int nj = in.readInt();
    for (int j = 0; j < nj; j++) {
      boolean r = in.readBoolean(); int c = in.readInt();
      if (gone[j] && r) return "data readers in " + ix.jars[j];
      if (gone[j] && ix.jars[j].contains("/org/clojure/clojure/")) return "another Clojure";
      for (; c > 0; c--) { int x = in.readInt(); if (gone[j]) hit.set(x); }
    }
    Map<String, Integer> ids = new HashMap<>(); for (int i = 0; i < pk.length; i++) ids.put(pk[i], i);
    Set<String> files = new HashSet<>();
    for (String s : added) {
      if (s.contains("/org/clojure/clojure/")) return "another Clojure";
      if (!s.endsWith(".jar")) return "class path changed";
      for (String x : packages(new File(s), files)) { Integer i = ids.get(x); if (i != null) hit.set(i); }
    }
    if (readers(files)) return "data readers in a new jar";
    boolean[] resHit = new boolean[in.readInt()];
    for (int r = 0; r < resHit.length; r++) { resHit[r] = files.contains(in.readUTF()); for (int c = in.readInt(); c > 0; c--) resHit[r] |= gone[in.readInt()]; }
    int nu = in.readInt(); int k = 0; ix.jarHit = new boolean[nu];
    for (int u = 0; u < nu; u++) {
      int j = in.readInt(); boolean bad = j >= 0 && gone[j];
      for (int c = in.readInt(); c > 0; c--) bad |= resHit[in.readInt()];
      for (int c = in.readInt(); c > 0; c--) bad |= hit.get(in.readInt());
      String s = ix.units[u];
      bad |= files.contains(s + ".clj") || files.contains(s + ".cljc") || files.contains(s + "__init.class");
      if (bad) { ix.own[u] = ix.jarHit[u] = true; k++; }
    }
    ix.jarsChanged = true;
    int g = 0; for (boolean x : gone) if (x) g++;
    ix.jarNote = "jars: " + g + " replaced or removed, " + added.size() + " new; " + k + " units use them";
    return null;
  }

  // ---- build: what a class file mentions ----
  public static void mentioned(byte[] c, Set<String> out) throws IOException {
    DataInputStream d = new DataInputStream(new ByteArrayInputStream(c)); d.readInt(); d.readInt();
    int n = d.readUnsignedShort(); String[] utf = new String[n]; int[] cls = new int[n];
    for (int i = 1; i < n; i++) switch (d.readUnsignedByte()) {
      case 1: utf[i] = d.readUTF(); break;
      case 7: cls[i] = d.readUnsignedShort(); break;
      case 8: case 16: case 19: case 20: d.skipBytes(2); break;
      case 15: d.skipBytes(3); break;
      case 5: case 6: d.skipBytes(8); i++; break;
      default: d.skipBytes(4);
    }
    for (int x : cls) if (x > 0) { String s = utf[x]; if (s.charAt(0) == '[') desc(s, out); else out.add(s); }
    for (String s : utf) if (s != null && s.length() > 2 && (s.charAt(0) == '(' || s.charAt(0) == 'L' && s.endsWith(";") || s.charAt(0) == '[')) desc(s, out);
  }
  private static void desc(String s, Set<String> out) {
    for (int i = 0; (i = s.indexOf('L', i)) >= 0; ) { int e = s.indexOf(';', i); if (e < 0) return; String t = s.substring(i + 1, e); if (!t.isEmpty() && t.indexOf('\u0001') < 0 && t.indexOf(' ') < 0) out.add(t); i = e; }
  }
  private static final Map<String, Set<String>> MEMO = new HashMap<>();
  /** packages of the class and of everything it inherits from */
  public static Set<String> hierarchy(String name, ClassLoader l) {
    Set<String> r = MEMO.get(name);
    if (r != null) return r;
    r = new HashSet<>(); r.add(name.substring(0, Math.max(0, name.lastIndexOf('/')))); MEMO.put(name, r);
    if (name.startsWith("java/") || name.startsWith("clojure/lang/")) return r;
    try {
      Class<?> c = Class.forName(name.replace('/', '.'), false, l);
      if (c.getSuperclass() != null) r.addAll(hierarchy(c.getSuperclass().getName().replace('.', '/'), l));
      for (Class<?> i : c.getInterfaces()) r.addAll(hierarchy(i.getName().replace('.', '/'), l));
    } catch (Throwable t) { }
    return r;
  }
}
