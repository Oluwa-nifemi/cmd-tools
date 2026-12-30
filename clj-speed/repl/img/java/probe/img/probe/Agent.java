package img.probe;

import java.lang.classfile.*;
import java.lang.constant.*;
import java.lang.instrument.*;
import java.security.ProtectionDomain;
import java.util.*;

/** -javaagent of the build JVM: puts a call to Probe at the start of the JDK methods through which code reads its environment. */
public final class Agent implements ClassFileTransformer {
  /** class -> method name + descriptor prefix -> {kind, number of arguments to pass; 0 = this} */
  private static final Map<String, Map<String, Object[]>> AT = new HashMap<>();
  private static void at(String cls, String method, String kind, int... slots) {
    AT.computeIfAbsent(cls, k -> new HashMap<>()).put(method, new Object[] {kind, slots});
  }
  static {
    String s = "java/lang/System";
    at(s, "getenv(Ljava/lang/String;)", "env", 0); at(s, "getenv()", "envall");
    at(s, "getProperty(Ljava/lang/String;)", "prop", 0); at(s, "getProperty(Ljava/lang/String;Ljava/lang/String;)", "prop", 0);
    at(s, "getProperties()", "propall");
    at(s, "setProperty(Ljava/lang/String;Ljava/lang/String;)", "wprop", 0); at(s, "clearProperty(Ljava/lang/String;)", "wprop", 0);
    at("java/lang/ProcessBuilder", "environment()", "envall"); at("java/util/TimeZone", "getDefault()", "zone"); at("java/time/ZoneId", "systemDefault()", "zone");
    // through another loader than the build's own (img.Overlay)
    for (String m : new String[] {"getResource", "getResources", "getResourceAsStream"}) at("java/lang/ClassLoader", m + "(Ljava/lang/String;)", "res", 1);
    String w = "clojure/lang/ARef";
    at(w, "addWatch(Ljava/lang/Object;Lclojure/lang/IFn;)", "ref", 0); at(w, "removeWatch(Ljava/lang/Object;)", "ref", 0); at(w, "setValidator(Lclojure/lang/IFn;)", "ref", 0);
    at("clojure/lang/Delay", "deref()", "delay", 0); at("clojure/lang/Delay", "get()", "delay", 0); at("clojure/lang/Delay", "<init>(Lclojure/lang/IFn;)", "made", 1);
    at("java/io/FileInputStream", "<init>(Ljava/io/File;)", "path", 1);
    at("java/io/FileOutputStream", "<init>(Ljava/io/File;Z)", "write", 1);
    at("java/io/RandomAccessFile", "<init>(Ljava/io/File;Ljava/lang/String;)", "path", 1);
    for (String m : new String[] {"exists()", "isFile()", "isDirectory()", "length()", "canRead()"}) at("java/io/File", m, "path", 0);
    at("java/io/File", "lastModified()", "mtime", 0); at("java/nio/file/Files", "getLastModifiedTime(Ljava/nio/file/Path;[Ljava/nio/file/LinkOption;)", "mtime", 0);
    at("java/io/File", "canExecute()", "exec", 0); at("java/io/File", "mkdir()", "write", 0); at("java/io/File", "delete()", "write", 0);
    at("java/io/File", "renameTo(Ljava/io/File;)", "write", 1);
    at("java/io/File", "list()", "list", 0); at("java/io/File", "normalizedList()", "list", 0);
    String p = "sun/nio/fs/UnixFileSystemProvider", path = "Ljava/nio/file/Path;";
    at(p, "createDirectory(" + path + "[Ljava/nio/file/attribute/FileAttribute;)", "write", 1); at(p, "implDelete(" + path + "Z)", "write", 1);
    String open = path + "Ljava/util/Set;[Ljava/nio/file/attribute/FileAttribute;";
    at(p, "newByteChannel(" + open + ")", "open", 1, 2); at(p, "newFileChannel(" + open + ")", "open", 1, 2);
    at(p, "newDirectoryStream(" + path + "Ljava/nio/file/DirectoryStream$Filter;)", "list", 1);
    at(p, "readAttributes(" + path + "Ljava/lang/Class;[Ljava/nio/file/LinkOption;)", "path", 1);
    at(p, "readAttributesIfExists(" + path + "Ljava/lang/Class;[Ljava/nio/file/LinkOption;)", "path", 1);
    at(p, "exists(" + path + "[Ljava/nio/file/LinkOption;)", "path", 1);
    at(p, "checkAccess(" + path + "[Ljava/nio/file/AccessMode;)", "path", 1);
    at("java/net/URL", "openConnection()", "url", 0); at("java/net/URL", "openConnection(Ljava/net/Proxy;)", "url", 0);
    at("java/lang/ProcessBuilder", "start([Ljava/lang/ProcessBuilder$Redirect;)", "proc");
    at("java/net/Socket", "connect(Ljava/net/SocketAddress;I)", "net");
    at("sun/nio/ch/SocketChannelImpl", "connect(Ljava/net/SocketAddress;)", "net");
    at("java/util/Date", "<init>()", "time");
    at("java/time/Clock$SystemClock", "instant()", "time"); at("java/time/Clock", "currentInstant()", "time");
  }

  public static void premain(String args, Instrumentation inst) throws Exception {
    inst.redefineModule(Object.class.getModule(), Set.of(Probe.class.getModule()), Map.of(), Map.of(), Set.of(), Map.of());
    List<Class<?>> cs = new ArrayList<>();
    for (String n : AT.keySet()) cs.add(Class.forName(n.replace('/', '.'), false, n.startsWith("clojure/") ? ClassLoader.getSystemClassLoader() : null));
    Agent a = new Agent();
    inst.addTransformer(a, true);
    inst.retransformClasses(cs.toArray(new Class<?>[0]));
    inst.removeTransformer(a);
    if (a.failed != null || a.done < AT.size()) throw new IllegalStateException("clj-image: cannot instrument the JDK: " + a.failed);
  }

  private int done;
  private Throwable failed;

  @Override public byte[] transform(Module m, ClassLoader l, String name, Class<?> c, ProtectionDomain d, byte[] bytes) {
    Map<String, Object[]> at = AT.get(name);
    if (at == null) return null;
    try {
      ClassFile cf = ClassFile.of();
      byte[] r = cf.transformClass(cf.parse(bytes), (cb, ce) -> {
        Object[] hit = null;
        if (ce instanceof MethodModel mm) {
          String k = mm.methodName().stringValue() + mm.methodType().stringValue();
          hit = at.get(k.substring(0, k.indexOf(')') + 1));
        }
        if (hit == null) { cb.with(ce); return; }
        String kind = (String) hit[0]; int[] slots = (int[]) hit[1];
        cb.transformMethod((MethodModel) ce, MethodTransform.transformingCode(new CodeTransform() {
          @Override public void atStart(CodeBuilder b) {
            b.ldc(kind);
            if (slots.length == 0) b.aconst_null(); else for (int s : slots) b.aload(s);
            ClassDesc o = ConstantDescs.CD_Object, str = ConstantDescs.CD_String, v = ConstantDescs.CD_void;
            b.invokestatic(ClassDesc.of("img.probe.Probe"), slots.length == 2 ? "hit2" : "hit",
                           slots.length == 2 ? MethodTypeDesc.of(v, str, o, o) : MethodTypeDesc.of(v, str, o));
          }
          @Override public void accept(CodeBuilder b, CodeElement e) { b.with(e); }
        }));
      });
      done++;
      return r;
    } catch (Throwable t) { failed = t; return null; }
  }
}
