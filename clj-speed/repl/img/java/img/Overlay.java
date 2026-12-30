package img;

import clojure.lang.DynamicClassLoader;
import java.net.URL;
import java.util.*;
import java.util.concurrent.ConcurrentHashMap;

/** Context class loader when some units are stale (or while building): hides stale image classes,
 *  and while building defines cached classes and reports resource lookups. */
public class Overlay extends DynamicClassLoader {
  public final ConcurrentHashMap<String, byte[]> pending = new ConcurrentHashMap<>();
  public Set<String> stale = Collections.emptySet();
  /** Delta image: classes that replace or add to those of the whole image on the class path, and names of its classes
   *  that no longer exist. */
  private java.util.zip.ZipFile delta;
  private String deltaUrl;
  private Set<String> removed = Collections.emptySet();
  void delta(java.io.File gen) throws java.io.IOException {
    java.io.File bin = new java.io.File(gen, "delta.bin");
    delta = new java.util.zip.ZipFile(bin);
    deltaUrl = "jar:" + bin.toURI() + "!/";
    removed = new HashSet<>(java.nio.file.Files.readAllLines(new java.io.File(gen, "delta.rm").toPath()));
  }
  boolean fromDelta(String name) { return delta != null && delta.getEntry(name.replace('.', '/') + ".class") != null; }
  private final ConcurrentHashMap<String, Class<?>> defined = new ConcurrentHashMap<>();

  public Overlay(ClassLoader parent) { super(parent); }

  @Override protected synchronized Class<?> loadClass(String name, boolean resolve) throws ClassNotFoundException {
    Class<?> c = defined.get(name);
    if (c != null) return c;
    byte[] b = pending.remove(name);
    if (b != null) { c = defineClass(name, b, null); defined.put(name, c); return c; }
    if (delta != null && !stale.contains(name)) {
      java.util.zip.ZipEntry e = delta.getEntry(name.replace('.', '/') + ".class");
      if (e != null) {
        try (java.io.InputStream in = delta.getInputStream(e)) { b = in.readAllBytes(); }
        catch (java.io.IOException x) { throw new ClassNotFoundException(name, x); }
        c = defineClass(name, b, 0, b.length); defined.put(name, c); return c;
      }
    }
    if (stale.contains(name) || removed.contains(name)) {
      // a class file in a project directory is what a source load finds; define it here, the parent would give the image's copy
      java.io.File disk = onDisk(name);
      if (disk != null) try { byte[] d = java.nio.file.Files.readAllBytes(disk.toPath()); c = defineClass(name, d, null); defined.put(name, c); return c; }
        catch (java.io.IOException e) { throw new ClassNotFoundException(name, e); }
      try { c = findClass(name); } catch (ClassNotFoundException e) { }  // redefined in this process
      if (c != null) return c;
      throw new ClassNotFoundException(name + " (outdated class in the image)");
    }
    try { return super.loadClass(name, resolve); }
    catch (ClassNotFoundException e) { Img.Rec r = Img.rec; if (r != null) r.noClass(name); throw e; }   // a jar may add it
  }

  /** lookups of the build itself: not something the project read */
  public URL quiet(String name) { return super.getResource(name); }
  public Enumeration<URL> quietAll(String name) throws java.io.IOException { return super.getResources(name); }
  private static java.io.File onDisk(String name) {
    String f = name.replace('.', '/') + ".class";
    for (String d : Boot.dirs()) { java.io.File x = new java.io.File(d, f); if (x.isFile()) return x; }
    return null;
  }

  @Override public URL getResource(String name) {
    Img.Rec r = Img.rec; if (r != null) r.resource(name);
    if (delta != null && name.endsWith(".class")) {
      if (removed.contains(name.substring(0, name.length() - 6).replace('/', '.'))) return null;
      URL u = super.getResource(name);
      if (u == null && delta.getEntry(name) != null)
        try { return java.net.URI.create(deltaUrl + name.replace("$", "%24")).toURL(); } catch (Exception e) { }
      return u;
    }
    return super.getResource(name);
  }
  @Override public Enumeration<URL> getResources(String name) throws java.io.IOException {
    Img.Rec r = Img.rec; if (r != null) r.resource(name);
    return super.getResources(name);
  }
}
