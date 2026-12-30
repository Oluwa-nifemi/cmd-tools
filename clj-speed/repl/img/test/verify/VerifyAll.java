import java.util.*;
import java.util.jar.*;

/** java -XX:-BytecodeVerificationLocal... : java -Xverify:all -cp IMG.JAR:IMAGE.JAR:JARS[:DIRS] VerifyAll.java IMAGE.JAR
 *  Loads and links (which verifies) every class of a jar without initialising it. Exit status 1 if one is rejected. */
public class VerifyAll {
  public static void main(String[] a) throws Exception {
    int n = 0, missing = 0; List<String> bad = new ArrayList<>();
    try (JarFile z = new JarFile(a[0])) {
      for (JarEntry e : Collections.list(z.entries())) {
        if (!e.getName().endsWith(".class")) continue;
        String c = e.getName().substring(0, e.getName().length() - 6).replace('/', '.');
        try { n++; Class.forName(c, false, ClassLoader.getSystemClassLoader()).getDeclaredMethods(); }   // links the class
        catch (VerifyError | ClassFormatError | IncompatibleClassChangeError x) { bad.add(c + ": " + String.valueOf(x.getMessage()).split("\n")[0] + " " + x.getClass().getSimpleName()); }
        catch (NoClassDefFoundError x) { missing++; if (missing < 10) System.out.println("missing " + c + ": " + x.getMessage()); }
      }
    }
    for (String s : bad) System.out.println("REJECTED " + s);
    System.out.println(n + " classes, " + bad.size() + " rejected, " + missing + " with a class that is not on the class path");
    System.exit(bad.isEmpty() ? 0 : 1);
  }
}
