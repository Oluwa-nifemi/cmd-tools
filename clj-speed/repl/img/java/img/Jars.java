package img;

import java.io.File;
import java.util.Collections;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.jar.JarFile;

/** Reads the directories of the class path jars in helper threads. java.util.zip shares a parsed directory between all
 *  open handles of a file, so the class loader's own open (clojure.core asks every jar for data_readers) is then cheap.
 *  Changes nothing that is visible: the loader still opens and searches the jars itself, in class path order. */
final class Jars {
  private static JarFile[] open;          // keeps the shared directories alive

  static void openAhead(String[] jars) {
    // Off by default: no measurable gain on the 4-core development machine. To try on many cores: -Dimg.jar-threads=4
    int n = Integer.getInteger("img.jar-threads", 0);
    if (n <= 0) return;
    JarFile[] r = open = new JarFile[jars.length];
    AtomicInteger next = new AtomicInteger();
    for (int t = 0; t < n; t++) {
      Thread th = new Thread(() -> {
        for (int i; (i = next.getAndIncrement()) < jars.length; )
          try { r[i] = new JarFile(new File(jars[i])); }
          catch (Exception e) { }                // the loader meets the same problem and handles it
        Boot.log("jars open");
      }, "img-jars");
      th.setDaemon(true); th.start();
    }
    {
      // The same search clojure.core is about to make, so that the loader's own per-jar set-up overlaps with loading it.
      Thread th = new Thread(() -> {
        try {
          Collections.list(ClassLoader.getSystemClassLoader().getResources("data_readers.clj"));
          Boot.log("loader warm");
        } catch (Exception e) { }
      }, "img-loader");
      th.setDaemon(true); th.start();
    }
  }
}
