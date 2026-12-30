package img;

import java.io.File;
import java.util.ArrayList;

/** Size and time of the project files as the start-up check saw them, to say which were edited while loading.
 *  Stat only, and only a message: what is loaded is decided by the check. */
final class Edits {
  private final ArrayList<File> files = new ArrayList<>();
  private final ArrayList<long[]> seen = new ArrayList<>();

  /** The files that exist among the recorded names, each in the first project directory that has it. */
  Edits(Index ix, String[] dirs) {
    for (int f = 0; f < ix.files.length; f++) if (ix.fdir[f] != Index.INPUT)
      for (String d : dirs) {
        File x = new File(d, ix.files[f]);
        long t = x.lastModified();
        if (t != 0) { files.add(x); seen.add(new long[] {t, x.length()}); break; }
      }
  }

  void report() {
    StringBuilder b = new StringBuilder();
    int n = 0;
    for (int i = 0; i < files.size(); i++) {
      File x = files.get(i);
      if (x.lastModified() != seen.get(i)[0] || x.length() != seen.get(i)[1])
        if (n++ < 10) b.append(' ').append(x.getPath());
    }
    if (n > 0)
      System.err.println("clj-image: edited while loading, reload to be sure:" + b + (n > 10 ? " and " + (n - 10) + " more" : ""));
  }
}
