// Opens java.lang to the unnamed module of a running JVM, so that state_full.clj can list the shutdown hooks without
// a JVM option that the image was not trained with. Attached by the script itself (-Djdk.attach.allowAttachSelf).
import java.lang.instrument.Instrumentation;
import java.util.*;

public class OpenAgent {
  public static void agentmain(String args, Instrumentation inst) {
    Module all = ClassLoader.getSystemClassLoader().getUnnamedModule();
    inst.redefineModule(Object.class.getModule(), Set.of(), Map.of(), Map.of("java.lang", Set.of(all)), Set.of(), Map.of());
  }
}
