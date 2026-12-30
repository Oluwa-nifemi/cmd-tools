import java.io.File;

/** delta_check.sh: which namespaces the class path has or lacks, and which of its jars do not exist. */
public class Lacks {
  public static void main(String[] args) {
    for (String e : System.getProperty("java.class.path").split(File.pathSeparator))
      if (e.endsWith(".jar") && !new File(e).isFile()) System.out.println("jar " + e);
    ClassLoader l = Thread.currentThread().getContextClassLoader();
    for (String n : args) {
      String p = n.replace('-', '_').replace('.', '/');
      boolean has = l.getResource(p + ".clj") != null || l.getResource(p + ".cljc") != null || l.getResource(p + "__init.class") != null;
      System.out.println((has ? "has " : "lacks ") + n);
    }
  }
}
