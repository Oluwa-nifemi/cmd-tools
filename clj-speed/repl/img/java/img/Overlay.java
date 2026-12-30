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
  private final ConcurrentHashMap<String, Class<?>> defined = new ConcurrentHashMap<>();

  public Overlay(ClassLoader parent) { super(parent); }

  @Override protected synchronized Class<?> loadClass(String name, boolean resolve) throws ClassNotFoundException {
    Class<?> c = defined.get(name);
    if (c != null) return c;
    byte[] b = pending.remove(name);
    if (b != null) { c = defineClass(name, b, null); defined.put(name, c); return c; }
    if (stale.contains(name)) {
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
    return super.getResource(name);
  }
  @Override public Enumeration<URL> getResources(String name) throws java.io.IOException {
    Img.Rec r = Img.rec; if (r != null) r.resource(name);
    return super.getResources(name);
  }
}
