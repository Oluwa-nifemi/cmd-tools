package img;

import java.io.*;
import java.nio.*;
import java.nio.channels.FileChannel;
import java.nio.file.*;
import static java.nio.file.StandardOpenOption.*;

/** Clojure's counter for generated names (RT.nextID, behind gensym). Compiled code holds names made while it was built,
 *  e.g. keywords that a macro made with gensym. In a JVM that loads from source such a name is never made twice; here
 *  every build takes a range of its own from a counter in the store, and a start from the image counts on above all of
 *  them (image.ids). */
public final class Ids {
  static final int BLOCK = 2_000_000, FIRST = 10_000_000, LAST = 1_500_000_000;

  /** build: takes the next range, sets the counter to its start and records its end for the start */
  static void reserve(File store, File out) throws IOException {
    store.mkdirs();
    int from;
    try (FileChannel c = FileChannel.open(new File(store, "ids").toPath(), CREATE, READ, WRITE)) {
      c.lock();                 // released with the channel
      ByteBuffer b = ByteBuffer.allocate(4);
      while (b.hasRemaining() && c.read(b, b.position()) > 0) { }
      from = b.hasRemaining() ? FIRST : b.getInt(0);
      if (from < FIRST || from > LAST) from = FIRST;
      c.write(ByteBuffer.allocate(4).putInt(0, from + BLOCK), 0);
    }
    clojure.lang.Lz.atLeastID(from);
    Files.writeString(new File(out, "image.ids").toPath(), Integer.toString(from + BLOCK));
  }

  /** start: before anything is loaded */
  static void advance(File ids) {
    try { clojure.lang.Lz.atLeastID(Integer.parseInt(Files.readString(ids.toPath()).trim())); }
    catch (IOException | NumberFormatException e) { Boot.log("no " + ids + ": " + e); }
  }
}
