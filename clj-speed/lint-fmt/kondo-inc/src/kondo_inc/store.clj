(ns kondo-inc.store
  "Snapshot files: named sections behind a checksummed table of contents.
  Other processes write, evict and delete at any time, so files are only ever
  renamed into place, and anything unreadable counts as absent."
  (:import [java.io ByteArrayOutputStream DataInputStream DataOutputStream File
            ByteArrayInputStream]
           [java.nio ByteBuffer]
           [java.nio.channels FileChannel]
           [java.nio.charset StandardCharsets]
           [java.nio.file Files OpenOption StandardCopyOption StandardOpenOption CopyOption]
           [java.nio.file.attribute FileAttribute]
           [java.util.zip CRC32]))

(set! *warn-on-reflection* true)

(def ^:const magic 0x4b494e43)
(def ^:const version 1)
(def ^:const header-size 16)

(defn- env [k]
  (not-empty (System/getenv k)))

(defn root
  "The cache root directory."
  ^File []
  (cond
    (env "KONDO_INC_CACHE_DIR") (File. ^String (env "KONDO_INC_CACHE_DIR"))
    (env "XDG_CACHE_HOME") (File. ^String (env "XDG_CACHE_HOME") "kondo-inc")
    :else (File. (File. (System/getProperty "user.home") ".cache") "kondo-inc")))

(defn max-bytes
  "Size the cache is trimmed to."
  []
  (* 1024 1024 (try (Long/parseLong (str (env "KONDO_INC_CACHE_MAX_MB")))
                      (catch NumberFormatException _ 1024))))

(def ^:private warned (atom false))

(defn- warn-once [^Throwable e]
  (when (compare-and-set! warned false true)
    (binding [*out* *err*]
      (println (str "kondo-inc: cannot write cache: " (.getMessage e))))))

(defn- crc32 [^bytes b]
  (let [c (CRC32.)]
    (.update c b 0 (alength b))
    (unchecked-int (.getValue c))))

(defn- to-bytes
  "[kind bytes] of a section array."
  [a]
  (cond
    (bytes? a) [0 a]
    (instance? (class (int-array 0)) a)
    (let [^ints a a
          bb (ByteBuffer/allocate (* 4 (alength a)))]
      (.put (.asIntBuffer bb) a)
      [1 (.array bb)])
    (instance? (class (long-array 0)) a)
    (let [^longs a a
          bb (ByteBuffer/allocate (* 8 (alength a)))]
      (.put (.asLongBuffer bb) a)
      [2 (.array bb)])
    :else (throw (ex-info "unknown section type" {:class (str (class a))}))))

(defn- container
  "Header and table of contents for sections of [name kind bytes]."
  ^bytes [sections]
  (let [toc-size (reduce (fn [n [^String nm]]
                           (+ n 2 (alength (.getBytes nm StandardCharsets/UTF_8)) 1 8 8 4))
                         4 sections)
        toc (ByteArrayOutputStream.)
        d (DataOutputStream. toc)]
    (.writeInt d (count sections))
    (loop [off (+ header-size toc-size)
           [[nm kind ^bytes b :as s] & more] sections]
      (when s
        (.writeUTF d nm)
        (.writeByte d (int kind))
        (.writeLong d off)
        (.writeLong d (alength b))
        (.writeInt d (crc32 b))
        (recur (+ off (alength b)) more)))
    (let [t (.toByteArray toc)
          out (ByteBuffer/allocate (+ header-size (alength t)))]
      (.putInt out magic)
      (.putInt out version)
      (.putInt out (alength t))
      (.putInt out (crc32 t))
      (.put out t)
      (.array out))))

(defn- clean-temps [^File dir]
  (let [limit (- (System/currentTimeMillis) 3600000)]
    (doseq [^File f (.listFiles dir)]
      (let [n (.getName f)]
        (when (and (.startsWith n ".tmp-")
                   (< 0 (.lastModified f) limit))
          (.delete f))))))

(defn- write-once [^File dir state sections]
  (.mkdirs dir)
  (let [tmp (File/createTempFile ".tmp-" ".part" dir)]
    (try
      (with-open [o (Files/newOutputStream (.toPath tmp) (make-array OpenOption 0))]
        (.write o (container sections))
        (doseq [[_ _ ^bytes b] sections]
          (.write o b)))
      (let [from (.toPath tmp)
            to (.toPath (File. dir (str state ".snap")))]
        (try
          (Files/move from to (into-array CopyOption [StandardCopyOption/ATOMIC_MOVE]))
          (catch java.io.IOException _
            (Files/move from to (into-array CopyOption [StandardCopyOption/REPLACE_EXISTING])))))
      (finally (.delete tmp))))
  (clean-temps dir))

(defn write!
  "Writes <dir>/<state>.snap from a seq of [name array]. Returns false, after
  one warning, when the cache cannot be written."
  [dir state sections]
  (let [sections (mapv (fn [[nm a]] (into [nm] (to-bytes a))) sections)
        dir (File. (str dir))]
    (try
      ;; a concurrent eviction may remove the directory under us: try twice
      (try (write-once dir state sections)
           (catch java.io.IOException _ (write-once dir state sections)))
      true
      (catch Exception e
        (warn-once e)
        false))))

(defn- read-at
  "len bytes at off, or nil when the file is too short."
  ^bytes [^FileChannel ch off len]
  (let [bb (ByteBuffer/allocate (int len))]
    (loop []
      (if (.hasRemaining bb)
        (if (neg? (.read ch bb (+ (long off) (.position bb))))
          nil
          (recur))
        (.array bb)))))

(defn- read-toc [^FileChannel ch]
  (when-let [h (and (>= (.size ch) header-size) (read-at ch 0 header-size))]
    (let [bb (ByteBuffer/wrap h)]
      (when (and (= magic (.getInt bb)) (= version (.getInt bb)))
        (let [len (.getInt bb)
              crc (.getInt bb)]
          (when (<= 4 len (- (.size ch) header-size))
            (when-let [t (read-at ch header-size len)]
              (when (= crc (crc32 t))
                (let [d (DataInputStream. (ByteArrayInputStream. t))]
                  (loop [i (.readInt d), end (+ header-size len), m {}]
                    (if (pos? i)
                      (let [nm (.readUTF d)
                            kind (.readByte d)
                            off (.readLong d)
                            n (.readLong d)
                            crc (.readInt d)]
                        (recur (dec i) (+ end n) (assoc m nm {:kind kind :off off :len n :crc crc})))
                      (when (= end (.size ch))
                        m))))))))))))

(defn open-snap
  "Handle on a snapshot, or nil when it is missing or damaged (then deleted).
  The channel stays open, so a concurrent replace or delete does not matter."
  [file]
  (let [file (File. (str file))]
    (try
      (let [ch (FileChannel/open (.toPath file) (into-array OpenOption [StandardOpenOption/READ]))
            toc (try (read-toc ch) (catch Exception _ nil))]
        (if toc
          {:file file :ch ch :toc toc :views (atom {})}
          (do (.close ch)
              (.delete file)
              nil)))
      (catch java.io.IOException _ nil))))

(defn- corrupt! [{:keys [^File file]} nm]
  (.delete file)
  (throw (ex-info (str "corrupt snapshot section " nm) {:kondo-inc/corrupt true})))

(defn section
  "Section as the kind of array that was written, checksum verified."
  [{:keys [^FileChannel ch toc] :as h} nm]
  (let [{:keys [kind off len crc]} (get toc nm)
        ^bytes b (when kind
                   (try (read-at ch off len)
                        (catch java.io.IOException _ nil)))]
    (when-not (and b (= crc (crc32 b)))
      (corrupt! h nm))
    (case (long kind)
      0 b
      1 (let [a (int-array (quot (alength b) 4))]
          (.get (.asIntBuffer (ByteBuffer/wrap b)) a)
          a)
      2 (let [a (long-array (quot (alength b) 8))]
          (.get (.asLongBuffer (ByteBuffer/wrap b)) a)
          a))))

(defn section-bytes-view
  "A byte section read once per handle, for decoding sub-ranges of it."
  ^bytes [{:keys [views] :as h} nm]
  (or (get @views nm)
      (let [b (section h nm)]
        (swap! views assoc nm b)
        b)))

(defn- snaps [^File dir]
  (filter (fn [^File f] (.endsWith (.getName f) ".snap")) (.listFiles dir)))

(defn- by-mtime
  "[mtime file] pairs, read once so a concurrent touch cannot upset the sort."
  [files]
  (sort-by first (map (fn [^File f] [(.lastModified f) f]) files)))

(defn candidates
  "Handles on the snapshots of dir, newest first, at most 8."
  [dir]
  (into [] (comp (keep (comp open-snap second)) (take 8))
        (reverse (by-mtime (snaps (File. (str dir)))))))

(defn touch!
  "Marks a snapshot (handle or file) as used."
  [h]
  (let [^File f (if (map? h) (:file h) (File. (str h)))]
    (.setLastModified f (System/currentTimeMillis))))

(defn evict!
  "Deletes least recently used snapshots until those under root fit max-bytes."
  [root max-bytes keep-file]
  (let [v (File. (File. (str root)) (str "v" version))
        dirs (filter (fn [^File f] (.isDirectory f)) (.listFiles v))
        files (by-mtime (mapcat snaps (cons v dirs)))
        keep-path (some-> keep-file str)]
    (loop [total (reduce (fn [n [_ ^File f]] (+ n (.length f))) 0 files)
           [[_ ^File f] & more] files]
      (when (and f (> total max-bytes))
        (if (= (str f) keep-path)
          (recur total more)
          (let [n (.length f)]
            (.delete f)
            (recur (- total n) more)))))
    (let [limit (- (System/currentTimeMillis) 3600000)]
      (doseq [^File d dirs]
        (clean-temps d)
        ;; File.delete only removes a directory when it is empty
        (when (< (.lastModified d) limit)
          (.delete d))))))
