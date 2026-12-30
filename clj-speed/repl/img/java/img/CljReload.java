package img;

import clojure.lang.*;
import java.io.*;
import java.nio.file.Files;
import java.util.*;

/** clj-reload reads every project file completely when it is loaded, to learn its ns form and what to keep.
 *  clj-reload.parse/read-file is a function of the file's content alone (it reads with a fixed resolver, *read-eval* false),
 *  so the image keeps its results, computed by clj-reload's own code at build time. An entry is used only during start, and
 *  only for a file whose content the start check has just compared; every other call goes to the original function. */
public final class CljReload {
  static final Keyword NS_FILES = Keyword.intern(null, "ns-files"), IN_NS_FILES = Keyword.intern(null, "in-ns-files");

  /** build: results by file name; results[i] = clj-reload's map for files[i], or null */
  public static void write(File out, int[] files, Object[] results) throws IOException {
    try (DataOutputStream o = new DataOutputStream(new BufferedOutputStream(new FileOutputStream(out)))) {
      ArrayList<Object> keep = new ArrayList<>();
      for (int i = 0; i < files.length; i++) {
        String[] e = results[i] instanceof IPersistentMap ? Lz.encode(strip((IPersistentMap) results[i]), true) : null;
        if (e != null) { keep.add(files[i]); keep.add(String.join("", e)); }
      }
      o.writeInt(keep.size() / 2);
      for (int i = 0; i < keep.size(); i += 2) {
        String s = (String) keep.get(i + 1);
        o.writeInt((Integer) keep.get(i)); o.writeInt(s.length()); o.writeChars(s);
      }
    }
  }
  /** {ns m} to [[ns m] ...] with the file sets replaced by true */
  private static Object strip(IPersistentMap nses) {
    IPersistentVector r = PersistentVector.EMPTY;
    for (ISeq s = nses.seq(); s != null; s = s.next()) {
      IMapEntry e = (IMapEntry) s.first();
      IPersistentMap m = (IPersistentMap) e.val();
      for (Keyword k : new Keyword[]{NS_FILES, IN_NS_FILES}) if (m.containsKey(k)) m = m.assoc(k, Boolean.TRUE);
      r = r.cons(PersistentVector.create(e.key(), m));
    }
    return r;
  }

  static final class ReadFile extends RestFn {
    final IFn original; final Map<String, String> data; final Map<String, Integer> file; final Index ix; volatile boolean on = true; int used;
    ReadFile(IFn original, Map<String, String> data, Map<String, Integer> file, Index ix) {
      this.original = original; this.data = data; this.file = file; this.ix = ix;
    }
    public int getRequiredArity() { return 0; }
    protected Object doInvoke(Object args) {
      ISeq s = (ISeq) args;
      if (on && RT.count(s) == 1 && s.first() instanceof File) {
        File f = (File) s.first(); String p = f.getAbsolutePath(), d = data.get(p);
        if (d != null && ix.untouched(file.get(p), f)) {   // not edited since the check
          IPersistentMap r = PersistentArrayMap.EMPTY; IPersistentSet fs = PersistentHashSet.create(f);
          for (ISeq q = RT.seq(Lz.value(d)); q != null; q = q.next()) {
            IPersistentVector e = (IPersistentVector) q.first(); IPersistentMap m = (IPersistentMap) e.nth(1);
            for (Keyword k : new Keyword[]{NS_FILES, IN_NS_FILES}) if (m.containsKey(k)) m = m.assoc(k, fs);
            r = r.assoc(e.nth(0), m);
          }
          used++;
          return r;
        }
      }
      return original.applyTo(s);
    }
  }

  static ReadFile installed; static Var var; static Object old;

  /** after clj_reload/parse was loaded from the image during start */
  static void install(File data, Index ix, String[] dirs) throws IOException {
    if (!data.exists()) return;
    Map<String, String> m = new HashMap<>(); Map<String, Integer> file = new HashMap<>();
    java.nio.ByteBuffer b = java.nio.ByteBuffer.wrap(Files.readAllBytes(data.toPath()));
    for (int n = b.getInt(); n > 0; n--) {
      int f = b.getInt(), len = b.getInt(); char[] c = new char[len]; b.asCharBuffer().get(c); b.position(b.position() + 2 * len);
      if (f < ix.files.length && !ix.bad[f] && ix.fdir[f] >= 0) { String p = new File(dirs[ix.fdir[f]], ix.files[f]).getAbsolutePath(); m.put(p, new String(c)); file.put(p, f); }
    }
    var = RT.var("clj-reload.parse", "read-file"); old = var.getRawRoot();
    if (old instanceof IFn) { installed = new ReadFile((IFn) old, m, file, ix); var.bindRoot(installed); }
  }
  /** end of start: the original function is back */
  static void uninstall() {
    if (installed == null) return;
    Boot.log("clj-reload: " + installed.used + " parsed files from the image");
    installed.on = false;
    if (var.getRawRoot() == installed) var.bindRoot(old);
    installed = null; var = null; old = null;
  }
}
