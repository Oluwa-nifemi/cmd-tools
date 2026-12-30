(ns img.build
  "Compiles every load unit reachable from the roots once, keyed by content, and writes the image.
   unit = one resource path passed to load. A file that starts with (in-ns ..) is a part of the unit that loads it."
  (:import (java.io File InputStreamReader ByteArrayInputStream FileOutputStream BufferedOutputStream DataInputStream DataOutputStream)
           (java.net URL) (java.security MessageDigest)
           (java.nio.file Files CopyOption StandardCopyOption)
           (java.nio.file.attribute FileAttribute)
           (java.util.zip ZipEntry ZipFile ZipOutputStream CRC32)
           (img Ids Counters Reads JarDelta CljReload Soft Trace Img Img$Hook Img$Rec Index Boot Overlay)
           (clojure.lang Compiler Var RT)))
(set! *warn-on-reflection* true)

(def store (atom nil))
(def salt (atom nil))
(def recorded (atom {}))     ; path -> {:key :deps :parts :res :url :stock :parent}
(def order (atom []))        ; paths, in the order in which their loads were complete
(def class-unit (atom {}))   ; class name -> path (records, types, protocols)
(def ^:dynamic *unit* nil)
(def current (atom nil))     ; the same for other threads
(def ^:dynamic *stack* #{})   ; paths being loaded

(defmacro ours "What this build notes for itself while a macro expands is not state that the macro changed." [& body]
  (list 'let ['s# '(img.Trace/suspend)] (list* 'try (concat body [(list 'finally '(img.Trace/resume s#))]))))

(defn hex ^String [& xs]
  (let [md (MessageDigest/getInstance "SHA-256")]
    (doseq [x xs]
      (let [^bytes b (if (bytes? x) x (.getBytes (str x) "UTF-8"))]
        (.update md (.getBytes (str (alength b) ":") "UTF-8")) (.update md b)))
    (subs (.formatHex (java.util.HexFormat/of) (.digest md)) 0 32)))

(defn loader ^ClassLoader [] (.getContextClassLoader (Thread/currentThread)))
(defn slurp-bytes ^bytes [^URL u]
  (let [c (doto (.openConnection u) (.setUseCaches true))] (with-open [in (.getInputStream c)] (.readAllBytes in))))
(defn res-url "Our own lookups: not an input of what is being loaded." ^URL [n]
  (let [l (loader)] (if (instance? Overlay l) (.quiet ^Overlay l n) (.getResource l n))))
(defn res-urls [n] (let [l (loader)] (enumeration-seq (if (instance? Overlay l) (.quietAll ^Overlay l n) (.getResources l n)))))
(defn find-source ^URL [path] (or (res-url (str path ".clj")) (res-url (str path ".cljc"))))
(defn ns-path [n] (.substring ^String (#'clojure.core/root-resource (symbol (str n))) 1))

(defn stock?
  "The jar that holds the source also ships the class (a library's own AOT): stock Clojure decides."
  [path ^URL src]
  (let [s (str src) i (.indexOf s "!/")]
    (when (pos? i)
      (let [want (str (subs s 0 i) "!/" path "__init.class")]
        (some #(= want (str %)) (res-urls (str path "__init.class")))))))

;; A class file starts with *ns* bound to nil (as stock AOT does), so only a file that begins with ns or in-ns
;; behaves from the image as it does from source.
(declare count-text)
(defn head
  "[op n text]: ns, in-ns or nil, the first form of the file apart from comments and set!; its number among the forms; the file's
   text up to its end."
  [^bytes src]
  (try
    (let [text (String. src "UTF-8")
          r (clojure.lang.LineNumberingPushbackReader. (java.io.StringReader. text) 2)
          _ (.captureString r)]
      (loop [n 0]
        (let [f (binding [*ns* (the-ns 'clojure.core)] (read {:read-cond :allow :eof ::eof} r))
              op (when (seq? f) (first f))]
          (cond (#{'comment 'set!} op) (recur (inc n))
                (#{'ns 'clojure.core/ns} op) ['ns n (count-text text r)]
                (#{'in-ns 'clojure.core/in-ns} op) ['in-ns n nil]))))
    (catch Exception _ nil)))
(defn ns-op [src] (first (head src)))
(defn part? [src] (= 'in-ns (ns-op src)))

(def dir-prefixes (delay (mapv #(str (Boot/dirUrl %)) (Boot/dirs))))
(defn dir-of
  "[directory-index relative-path] if the URL is in a project directory"
  [u] (let [s (str u)] (first (keep-indexed (fn [i ^String p] (when (.startsWith s p) i)) @dir-prefixes))))

(defn res-hash [name] (if-let [u (res-url name)] (if (dir-of u) (hex (slurp-bytes u)) "jar") "none"))

;; ---- files that change while the build runs
(def snapshot (atom {}))     ; name relative to its project directory -> stamp, as it was when the build started
(defn stamp [^File f d]
  [d (Files/getAttribute (.toPath f) "unix:size" (make-array java.nio.file.LinkOption 0))
   (Files/getAttribute (.toPath f) "unix:lastModifiedTime" (make-array java.nio.file.LinkOption 0))
   (Files/getAttribute (.toPath f) "unix:ctime" (make-array java.nio.file.LinkOption 0))
   (Files/getAttribute (.toPath f) "unix:ino" (make-array java.nio.file.LinkOption 0))])
(defn now-stamp [name]
  (first (for [[d dir] (map-indexed vector (Boot/dirs))
               :let [f (File. (str dir "/" name))] :when (.isFile f)] (stamp f d))))
(defn take-snapshot []
  (into {} (for [[d dir] (reverse (map-indexed vector (Boot/dirs)))     ; the first directory wins
                 :let [root (.getAbsoluteFile (File. ^String dir)) n (inc (count (.getPath root)))]
                 ^File f (file-seq root) :when (.isFile f)]
             [(.replace (subs (.getPath f) n) File/separatorChar \/) (stamp f d)])))
(defn moved? [name] (not= (@snapshot name) (now-stamp name)))

(defn project-file? [name] (boolean (some-> (res-url name) dir-of)))

(def predict? Boot/PREDICT)
(def tainted (atom (sorted-map)))

;; ---- the order of events
;; Every event (a source is read, its ns form is done, a load is complete, an input is read for the first time) gets the next
;; number. Anything read before a unit's load was complete, by whatever unit, can have influenced it. So a compiled unit has no
;; name under which another build could find it by its content: it gets a new one each time, and the only way to it is the index
;; of an image that holds it, by the same rule as at a start (Index.check, Boot.freshUnits).
(def clock (atom 0))
(def starts (atom {})) (def ns-ends (atom {})) (def ends (atom {})) (def firsts (atom {}))
(defn tick! [] (swap! clock inc))
(defn begin! [path]
  (let [t (tick!)] (swap! starts #(if (% path) % (assoc % path t)))))
(defn end! [path] (swap! ends assoc path (tick!)))
(defn read! [name]
  (when-not (@firsts name)
    (let [t (tick!)] (swap! firsts #(if (% name) % (assoc % name t))))))
(defn input!
  "The current unit reads a resource, or asks for one that is not there. Kept with the number of loads that the unit had caused by
   then: when the unit is taken from an earlier image, its reads take the same place among the events."
  [name]
  (ours
    ;; a thread can outlive the unit that started it: what it reads then belongs among the events of the unit being loaded now
    (when-let [u (if (and *unit* (not (contains? @ends (:path *unit*)))) *unit* (or @current *unit*))]
      (when-let [items (:items u)]
        (when-not (contains? @(:res u) name)
          (swap! (:res u) conj name)
          (swap! items conj [@(:kids u) name]))))
    (read! name)))
(defn replay!
  "Taken from an earlier image: the events of the unit itself that came before its load number n+1."
  [u n]
  (when (= :cached (:mode u))
    (doseq [[_ x] (let [[a b] (split-with #(<= (first %) n) @(:todo u))] (reset! (:todo u) (vec b)) a)]
      (if (= x :ns) (swap! ns-ends #(if (% (:path u)) % (assoc % (:path u) (tick!)))) (read! x)))))

(defn entry-dir ^File [k] (File. (str @store "/units/" k)))
(defn class-files [^File dir]
  (let [n (inc (count (.getPath dir)))]
    (for [^File f (file-seq dir) :when (.endsWith (.getName f) ".class")]
      (let [rel (subs (.getPath f) n)]
        [(.replace (subs rel 0 (- (count rel) 6)) File/separatorChar \.) (.replace rel File/separatorChar \/) f]))))

;; A unit in the store has all its classes in one file: a file per class is dear to create and to read back (on macOS).
(defn read-classes
  "class name -> bytes of the unit in the store directory"
  ^java.util.Map [^File dir]
  (let [m (java.util.LinkedHashMap.)
        f (File. dir "classes")]
    (when (.isFile f)
      (let [in (DataInputStream. (ByteArrayInputStream. (Files/readAllBytes (.toPath f))))]
        (dotimes [_ (.readInt in)]
          (let [cn (.readUTF in)
                b (byte-array (.readInt in))]
            (.readFully in b)
            (.put m cn b)))))
    m))
(defn write-classes [^File dir ^java.util.Map m]
  (with-open [out (DataOutputStream. (BufferedOutputStream. (FileOutputStream. (File. dir "classes")) 65536))]
    (.writeInt out (.size m))
    (doseq [[^String cn ^bytes b] m]
      (.writeUTF out cn)
      (.writeInt out (alength b))
      (.write out b))))
(defn class-rel [^String cn] (str (.replace cn \. \/) ".class"))

;; ---- nothing shared between worktrees may hold the path of one
(def local-paths
  (delay (vec (distinct (for [^String d (cons (System/getProperty "user.dir") (Boot/dirs))
                              :let [f (.getAbsoluteFile (File. d))]
                              p (mapcat (fn [^File f] [(.getPath f) (.getRawPath (.toURI f))]) [f (.getCanonicalFile f)]) :when (< 1 (count p))]
                          (String. (.getBytes ^String p "UTF-8") "ISO-8859-1"))))))
(defn holds-path? [all-bytes]
  (boolean (some (fn [^bytes b]
                   (let [s (String. b "ISO-8859-1")]
                     (some #(.contains s ^String %) @local-paths)))
                 all-bytes)))

(defn compile-source [path ^URL u ^bytes src]
  (let [f (str path (re-find #"\.cljc?$" (.getPath u)))]
    (Compiler/compile (InputStreamReader. (ByteArrayInputStream. src) "UTF-8") f (.getName (File. f)))))

(defn munge-path [^String p] (.replace p "/" "."))
(defn finish [path m]
  (doseq [cn (keys (read-classes (entry-dir (:key m))))] (swap! class-unit assoc cn path))
  (swap! recorded assoc path m)
  (doseq [p (:parts m)] (swap! recorded update p merge {:parent path}))
  ;; once: (require x :reload) during the build finishes a unit again
  (when-not (some #{path} @order) (swap! order conj path)))

(defn delete-tree [^File d] (doseq [^File f (reverse (file-seq d))] (.delete f)))

(def source-only (atom #{}))
(def stateful-units (atom (sorted-map)))
(def base (atom {}))             ; path -> key of units of the image given by img.base that were complete before anything different was read
(defn unit-record ^File [k] (File. (entry-dir k) "unit.edn"))
(defn count-text
  "bytes of the text that r has read of it, if the source is plain UTF-8"
  [^String text ^clojure.lang.LineNumberingPushbackReader r]
  (let [t (.getString r) b (.getBytes t "UTF-8")]
    (when (and (.startsWith text t) (= text (String. (.getBytes text "UTF-8") "UTF-8"))) (alength b))))
(defn read-edn [f] (binding [*read-eval* false] (read-string (slurp f))))
(defn write-edn [^File to m]
  (let [tf (File/createTempFile "rec" nil (File. (str @store "/tmp")))]
    (spit tf (binding [*print-length* nil *print-level* nil *print-meta* false] (pr-str m)))
    (Files/move (.toPath tf) (.toPath to) (into-array CopyOption [StandardCopyOption/ATOMIC_MOVE]))))
(defmacro tracing
  "Runs body noting which project fns run; returns [value names]"
  [on & body]
  `(let [outer# (. Trace ran) on# (. Trace on)]
     (set! (. Trace ran) (java.util.concurrent.ConcurrentHashMap/newKeySet))
     (set! (. Trace on) (boolean ~on))
     (try (let [v# (do ~@body)] [v# (vec (sort (. Trace ran)))])
          (finally (set! (. Trace ran) outer#) (set! (. Trace on) on#)))))
(def failed "units that the image compiler could not compile although the source loads: path -> reason" (atom (sorted-map)))
(def not-loadable "errors of sources that do not load without the image either" (java.util.Collections/newSetFromMap (java.util.IdentityHashMap.)))
(defn compile-or-load
  "Compiles a unit. If that fails, one bad unit must not cost the image: its source is loaded as a start would load it, and it is
   recorded as source-only (its dependents then load from source as well). If the source does not load either, the project
   itself is broken and the error is reported as it is."
  [path ^URL u ^bytes src]
  (try (compile-source path u src)
       (catch Throwable t
         (when (or (.contains ^java.util.Set not-loadable t) (instance? VirtualMachineError t)
                   (re-find #"too large" (str (.getMessage t)))) (throw t))        ; too large: handled by the caller
         (let [f (str path (re-find #"\.cljc?$" (.getPath u)))
               root (loop [^Throwable t t] (if-let [c (.getCause t)] (recur c) t))]
           (println "NOT COMPILED" path (str root)) (flush)
           (swap! source-only conj path)
           (try (binding [*compile-files* false]
                  (Compiler/load (InputStreamReader. (ByteArrayInputStream. src) "UTF-8") f (.getName (File. f))))
                (swap! failed assoc path (str root))
                (catch Throwable t2 (.add ^java.util.Set not-loadable t2) (throw t2)))))))

(defn trace? "Project code; for tests of the instrumentation, library code too. Only predictions need it." [u] (and predict? (or (Boolean/getBoolean "img.trace-all") (dir-of u))))
(def base-keys (atom {}))        ; all units of that image
(defn type-names [class-names] (set (filter #(Index/typeName %) class-names)))
(defn cut! [path] (when (seq @base) (println "new types in" path "- nothing more from the earlier image") (reset! base {})))
(defmacro current-unit [u & body]
  (list 'let ['o# (list 'deref 'current)] (list 'reset! 'current u) (list* 'try (concat body [(list 'finally '(reset! current o#))]))))
(defn load-unit [path ^URL u]
  (let [src (slurp-bytes u)
        ;; a class in a project directory hides the image's class of the same name, however old it is
        bare (or (nil? (ns-op src)) (project-file? (str path "__init.class")))
        _ (when bare (swap! source-only conj path))
        ;; loaded twice (:reload): the image can hold only one of the two
        again (contains? @ends path)
        _ (when again (println "loaded again:" path) (swap! source-only conj path) (cut! path))
        k (@base path)
        [_ ns-n ns-len] (head src)
        cached (and k (not bare) (not again) (.exists (unit-record k))
                    (.containsKey (read-classes (entry-dir k)) (str (munge-path path) "__init"))
                    (Ids/free (:slots (read-edn (unit-record k)))))]
    (println (if cached "cached " "compile") path) (flush)
    (begin! path)
    (binding [*stack* (conj *stack* path)
              *unit* {:path path :mode (if cached :cached :compile) :deps (atom #{}) :parts (atom []) :res (atom #{}) :enum (atom #{}) :cls (atom #{})
                      :items (atom []) :kids (atom 0) :form (atom 0) :taint (atom []) :ns-n ns-n :file (str path (re-find #"\.cljc?$" (.getPath u)))
                      :todo (atom (if cached (:items (read-edn (unit-record k))) []))}]
      (current-unit *unit* (if cached
        (do (Ids/claim (:slots (read-edn (unit-record k))))
            (doseq [[cn b] (read-classes (entry-dir k))]
              (.put (.pending ^Overlay (loader)) cn (Trace/forBuild cn b)))
            (let [[_ ran] (tracing (trace? u) (Img/init path (loader)))
                  r (read-edn (unit-record k))]
              (replay! *unit* Long/MAX_VALUE)
              (when-let [n (:count r)] (Counters/atLeast n))
              (when (not= (:kids r) @(:kids *unit*)) (println "other loads than when it was compiled:" path) (swap! source-only conj path))
              (finish path (assoc r :key k :url (str u) :ran (if predict? (into (set (:ran r)) ran) (:ran r)) :src src :ns-len ns-len))
              (end! path)))
        (let [ran (atom nil)
              slots (atom nil)
              count0 (Counters/now)
              tmp (.toFile (Files/createTempDirectory (.toPath (File. (str @store "/tmp"))) "u" (make-array FileAttribute 0)))
              ;; what the compiler writes under tmp goes here
              mem (java.util.concurrent.ConcurrentSkipListMap.)]
          (try
            (.put Img/sinks (.getPath tmp) mem)
            (binding [*compile-files* true *compile-path* (.getPath tmp) *ns* *ns* *unchecked-math* *unchecked-math*
                      *warn-on-reflection* *warn-on-reflection*]
              (reset! ran (second (tracing (trace? u)
                                             (let [outer (Ids/enter path)]
                                               (try (compile-or-load path u src)
                   ;; thrown after the last form was evaluated, so the unit is loaded; at run time it needs its source
                   (catch IndexOutOfBoundsException e
                     (if (re-find #"too large" (str (.getMessage e))) (do (println "too large for a class file:" path) (swap! source-only conj path)) (throw e)))
                   (finally (reset! slots (vec (Ids/leave outer))))))))))
            ;; class files that a library wrote itself, not through the compiler
            (doseq [[cn _ ^File f] (class-files tmp)]
              (.putIfAbsent mem cn (Files/readAllBytes (.toPath f)))
              (.delete f))
            (let [keep? (fn [p] (and (not= p path) (or (contains? @recorded p) (*stack* p)) (not= path (:parent (@recorded p)))))
                  deps (vec (sort (filter keep? (map #(or (:parent (@recorded %)) %) @(:deps *unit*)))))
                  parts (vec (distinct @(:parts *unit*)))
                  res (vec (sort @(:res *unit*)))
                  taint (seq @(:taint *unit*))
                  ;; a macro used something of a unit that is loaded from source each time
                  taint (concat taint (filter #(.startsWith ^String % "$") @ran))
                  taint (seq taint)
                  _ (when taint (swap! tainted assoc path (vec (distinct taint))) (swap! source-only conj path))
                  k (str (hex path) "-" (java.util.UUID/randomUUID))
                  ;; a macro put this worktree's path into the code: keep no classes, load from source everywhere
                  local (or (holds-path? (vals mem)) (contains? @failed path))
                  _ (when local
                      (swap! source-only conj path)
                      (doseq [cn (keys mem)] (swap! class-unit assoc cn path))
                      (.clear mem))
                  d (entry-dir k)
                  enum (vec (sort @(:enum *unit*)))
                  cnt (let [n (Counters/now)] (when (not= count0 n) n))
                  pk (when predict? (let [s (java.util.HashSet.)]
                       (doseq [b (vals mem)] (JarDelta/mentioned b s))
                       (doseq [^String c @(:cls *unit*)] (.add s (.replace c "." "/")))
                       (vec (sort (into #{} (mapcat #(JarDelta/hierarchy % (loader))) s)))))
                  ;; the project types the classes are linked to
                  linked (when predict? (let [s (java.util.HashSet.)]
                           (doseq [b (vals mem)] (JarDelta/mentioned b s))
                           (for [c (concat (map #(.replace ^String % "/" ".") s) @(:cls *unit*))
                                 :when (let [p (@class-unit c)] (and p (not= p path)))]
                             (str "@" c))))
                  ran (atom (vec (distinct (concat @ran linked))))
                  ;; Macros of this unit changed state while they were expanded. Its classes do not do that again, and what reads the
                  ;; state later (a macro of another file, code at the REPL) would miss it: such a unit loads from source.
                  _ (when-let [ms (and (not predict?) (seq (filter #(.startsWith ^String % "*") @ran)))]
                      (doseq [n (all-ns) :when (= path (ns-path (ns-name n)))] (Trace/alone n))
                      (swap! stateful-units assoc path (vec (concat ms (filter #(.startsWith ^String % "@@") @ran))))
                      ;; compiled again: units of the earlier image that are still to come fit if it made the same types
                      (when-let [k0 (@base-keys path)]
                        (when (not= (type-names (keys (read-classes (entry-dir k0)))) (type-names (keys mem))) (cut! path))))]
              ;; what this very compilation depended on travels with the classes; the shared record only helps to find the key
              (write-edn (File. tmp "unit.edn") {:deps deps :parts parts :res res :ran @ran :enum enum :pk pk :slots @slots :items @(:items *unit*) :kids @(:kids *unit*) :count cnt})
              (write-classes tmp mem)
              (Files/move (.toPath tmp) (.toPath d) (into-array CopyOption [StandardCopyOption/ATOMIC_MOVE]))
              (finish path {:key k :deps deps :parts parts :res res :url (str u) :ran @ran :enum enum :pk pk :src src :ns-len ns-len :count cnt})
              (end! path))
            (finally (.remove Img/sinks (.getPath tmp))
                     (when (.exists tmp) (delete-tree tmp))))))))))

(defn build-load [^String path]
  (if-let [u (find-source path)]
    (cond
      (stock? path u)
      false
      (and *unit* (part? (slurp-bytes u)))
      (do (swap! (:parts *unit*) conj path)
          (swap! recorded assoc path {:part true :parts [] :url (str u) :src (slurp-bytes u)})
          (begin! path)
          (if (= :cached (:mode *unit*)) (Img/init path (loader)) (compile-source path u (slurp-bytes u)))
          (end! path)
          (when-not (some #{path} @order) (swap! order conj path))
          true)
      ;; a file loaded with load is something its loader was compiled against, like a required lib
      :else (do (load-unit path u) (when *unit* (swap! (:deps *unit*) conj path)) true))
    ;; not there now: a new jar or project file that supplies it outdates what tried
    (do (input! (str path ".clj")) (input! (str path ".cljc"))
        false)))

(def original-load-lib @#'clojure.core/load-lib)
(defn recording-load-lib [prefix lib & options]
  (let [path (ns-path (if prefix (str prefix \. lib) lib))
        r (try (apply original-load-lib prefix lib options)
               (catch Throwable t
                 ;; a macro may try to load what is not there (yet): the unit depends on that
                 (input! (str path ".clj")) (input! (str path ".cljc"))
                 (throw t)))]
    (when-let [^java.util.ArrayList e (. Img expansion)]
      (when-not (some #{:as-alias} options) (.add e (ns-path (if prefix (str prefix \. lib) lib)))))
    (when-let [u *unit*]
      (ours (swap! (:deps u) conj (ns-path (if prefix (str prefix \. lib) lib)))))
    r))

(def later-forms
  "Top-level forms of libraries that only warm a cache. They are evaluated here once, so that everything they load gets into the
   image; at run time the same loads happen in place and the rest of the work runs in the background after start."
  {"cider/nrepl.clj" #{'(try (orchard.java/source-info 'mx.cider.orchard.LruMap) (catch Exception _))}})
(defn rewrite [path form]
  (if (contains? (get later-forms path) form)
    ;; not a macro of the file that changed state: a start runs the whole form again
    (do (ours (eval form)) (list 'img.Img/later (list 'fn* [] form)))
    form))

(def ^java.lang.StackWalker stack-walker (java.lang.StackWalker/getInstance))
(defn enumerated!
  "The current unit listed n's names, while expanding or while loading. refer (and so require :refer) does too, but takes only
   what it was asked for (refer of all names is found in the source)."
  [n]
  (when-let [u (when predict? *unit*)]        ; only predictions use it
    (let [p (ns-path (.name ^clojure.lang.Namespace n))]
      (when (and (:enum u) (not (contains? @(:enum u) p))
                 ;; only the frames up to the first that tells: a stack trace of the whole compiler for every refer is dear
                 (not (.walk stack-walker (reify java.util.function.Function
                                            (apply [_ frames]
                                              (.anyMatch ^java.util.stream.Stream frames
                                                         (reify java.util.function.Predicate
                                                           (test [_ f]
                                                             (let [^java.lang.StackWalker$StackFrame f f
                                                                   c (.getClassName f)]
                                                               (boolean (or (= c "clojure.core$refer") (and (= c "clojure.lang.FastNs") (= "doRefer" (.getMethodName f)))
                                                                            (.startsWith c "clojure.tools.analyzer."))))))))))))
        (ours (swap! (:enum u) conj p))))))

(defn load-event [base]
  (let [u (find-source base)]
    (if (and u (stock? base u))
      (let [un {:path base :mode :stock :deps (atom #{}) :parts (atom []) :res (atom #{}) :enum (atom #{}) :items (atom []) :kids (atom 0)}]
        (begin! base)
        (binding [*compile-files* false *unit* un *stack* (conj *stack* base)] (RT/loadStock base true))
        (swap! recorded assoc base {:key (hex "stock" @salt base) :stock true :parts [] :res (vec (sort @(:res un))) :url (str u)
                                    :deps (vec (filter #(and (not= % base) (contains? @recorded %)) @(:deps un)))})
        (when-not (some #{base} @order) (swap! order conj base))
        (end! base)
        true)
      (boolean (build-load base)))))

(defn install! []
  (set! (. Img rewrite) rewrite)
  (set! (. Img hook) (reify Img$Hook
                       (load [_ base first?]
                         (let [up *unit*]
                           (when (:kids up) (replay! up @(:kids up)))
                           ;; a macro of the file above required this one: what this one requires in turn is not that file's to repeat
                           (let [outer (. Img expansion)
                                 r (try (set! (. Img expansion) nil) (load-event base) (finally (set! (. Img expansion) outer)))]
                             (when (and r (:kids up)) (swap! (:kids up) inc))
                             r)))))
  (set! (. Img rec) (reify Img$Rec
                      (form [_ file]
                        (when-let [u *unit*]
                          (when (= file (:file u))
                            (when (and (= (:ns-n u) @(:form u)) (not (@ns-ends (:path u))))
                              (swap! ns-ends assoc (:path u) (tick!))
                              (swap! (:items u) conj [@(:kids u) :ns]))
                            (swap! (:form u) inc))))
                      (var [_ v] (when-let [u *unit*] (when-let [n (.ns v)] (ours (swap! (:deps u) conj (ns-path (.name n)))))))
                      (cls [_ c] (when-let [u *unit*] (ours (when-let [cs (:cls u)] (swap! cs conj c)) (when-let [p (@class-unit c)] (swap! (:deps u) conj p)))))
                      (nsRead [_ n] (enumerated! n))
                      (noClass [_ n] (when-let [cs (:cls *unit*)]
                                       (when (pos? (.lastIndexOf ^String n "."))
                                         (.add ^java.util.Set (. Trace ran) (str "#" n))
                                         (ours (swap! cs conj n)
                                               ;; a class file that appears in a project directory
                                               (input! (str (.replace ^String n "." "/") ".class"))))))
                      (resource [_ n] (when-not (or (.endsWith ^String n ".class") (= n "")) (input! n)))))
  (alter-var-root #'clojure.core/load-lib (constantly recording-load-lib))
  ;; a data reader runs inside read, so the compiler never sees that the unit was made with it
  (alter-var-root #'*data-readers*
                  (fn [m] (into {} (for [[tag v] m]
                                     [tag (if (var? v)
                                            (fn [form]
                                              (when-let [u *unit*] (ours (swap! (:deps u) conj (ns-path (.name (.ns ^Var v))))))
                                              (v form))
                                            v)])))))

;; ---- image
(defn rel-of [url] (when-let [i (dir-of url)] [i (java.net.URLDecoder/decode (.replace (subs (str url) (count (nth @dir-prefixes i))) "+" "%2B") "UTF-8")]))

(defn jar-stamps [] (vec (for [^String e (Boot/jars) :let [f (File. e)]] [e (.length f) (.lastModified f)])))
(def jars-at-start (atom nil))

(defn risky-macros
  "Names of project macros whose use in a changed body could change what was compiled elsewhere: an expansion changed state or
   defined something, or none was ever seen. Also names of macros that expand into one of these."
  [ran nses]
  "Returns [risky stateful]: the second are those, as ns/name, whose expansion changes state (not merely defines)."
  (let [nses (set nses)
        of (fn [prefix] (keep (fn [^String s] (when (.startsWith s prefix) (subs s 1))) ran))
        project? (fn [^String q] (let [i (.indexOf q "/")] (and (pos? i) (contains? nses (subs q 0 i)))))
        nm (fn [^String q] (subs q (inc (.indexOf q "/"))))
        expanded (set (of "!"))
        macros (for [n nses :let [ns (find-ns (symbol n))] :when ns, [s v] (ns-interns ns) :when (:macro (meta v))] (str n "/" s))
        edges (for [^String e (of "+") :let [[m x] (.split e " " 2)] :when (project? m)] [(nm m) x])
        close (fn [r] (loop [r (set r)]
                        (let [r2 (into r (for [[m x] edges :when (r x)] m))]
                          (if (= r r2) r (recur r2)))))
        changes (set (filter project? (of "*")))
        risky (close (map nm (concat changes (filter project? (of "&")) (remove expanded macros))))
        stateful (let [s (close (map nm changes))] (filter #(s (nm %)) (distinct (concat changes macros))))
        risky (filter #(risky (nm %)) (distinct (concat (filter project? (of "*")) (filter project? (of "&")) macros)))]
    (println "macros that make an edited body outdate dependents:" (count risky) (vec (take 20 (sort risky))))
    [(sort risky) (sort stateful)]))

(defn put-entry [^ZipOutputStream z ^String rel ^bytes b]
  (let [crc (CRC32.)]
    (.update crc b)
    (.putNextEntry z (doto (ZipEntry. rel) (.setTime 315619200000) (.setSize (alength b)) (.setCrc (.getValue crc))))
    (.write z b 0 (alength b))))
(defn write-jar [^String file entries]
  (with-open [z (ZipOutputStream. (BufferedOutputStream. (FileOutputStream. file) 1048576))]
    (.setMethod z ZipOutputStream/STORED)
    (doseq [[rel b] entries] (put-entry z rel b))))

(defn delta-or-image
  "entries: [rel bytes] of every class of the new image, in load order. With a whole image to build on (img.delta-base), writes
   delta.bin (classes that are new or differ from its, and every class that mentions one of them or a removed one, since the
   application loader would link it to the old one) and delta.rm (its classes that are gone); if that is more than
   img.delta-max percent of the classes, or without such an image, writes a whole image.jar."
  [^String out entries]
  (if-let [dir (System/getProperty "img.delta-base")]
    (with-open [z (ZipFile. (str dir "/image.jar"))]
      (let [t0 (System/nanoTime)
            internal (fn [^String rel] (subs rel 0 (- (count rel) 6)))
            names (java.util.HashSet. ^java.util.Collection (mapv (comp internal first) entries))
            removed (vec (for [^ZipEntry e (enumeration-seq (.entries z))
                               :let [n (internal (.getName e))] :when (not (.contains names n))] n))
            differs (fn [[^String rel ^bytes b]]
                      (let [e (.getEntry z rel) crc (CRC32.)]
                        (.update crc b)
                        (not (and e (= (.getSize e) (alength b)) (= (.getCrc e) (.getValue crc))))))
            changed (java.util.HashSet. ^java.util.Collection (mapv (comp internal first) (filter differs entries)))
            hot (java.util.HashSet. changed)
            _ (.addAll hot ^java.util.Collection removed)
            users (java.util.HashMap.)
            _ (when (seq hot)
                (doseq [[rel b] entries]
                  (let [s (java.util.HashSet.) n (internal rel)]
                    (JarDelta/mentioned b s)
                    (doseq [m s :when (.contains names m)]
                      (.add ^java.util.ArrayList (.computeIfAbsent users m (reify java.util.function.Function (apply [_ _] (java.util.ArrayList.)))) n))
                    (doseq [m s :when (.contains hot m)] (.add changed n)))))
            _ (loop [todo (vec changed)]
                (when-let [n (peek todo)]
                  (recur (into (pop todo) (filter #(.add changed %) (.get users n))))))
            part (filterv #(.contains changed (internal (first %))) entries)
            total (count entries)
            max-percent (Double/parseDouble (System/getProperty "img.delta-max" "15"))
            big (> (* 100.0 (count part)) (* max-percent total))]
        (println "clj-image: delta:" (count part) "of" total "classes," (count removed) "removed,"
                 (quot (- (System/nanoTime) t0) 1000000) "ms to find them" (if big "- too large, writing a whole image" ""))
        (if big
          (write-jar (str out "/image.jar") entries)
          (do (write-jar (str out "/delta.bin") part)
              (spit (str out "/delta.rm") (apply str (for [^String n removed] (str (.replace n \/ \.) "\n"))))))))
    (write-jar (str out "/image.jar") entries)))

(defn write-image [^String out]
  (let [paths (vec @order)
        idx (zipmap paths (range))
        files (atom {}) flist (atom [])
        file-id (fn [name]
                  (or (@files name)
                      (let [[f d] (first (for [[i d] (map-indexed vector (Boot/dirs))
                                               :when (not (Reads/isInput name))
                                               :let [f (File. (str d "/" name))] :when (.isFile f)] [f i]))
                            [dirf dird] (when-not (or f (Reads/isInput name))
                                          (first (for [[i d] (map-indexed vector (Boot/dirs))
                                                       :let [f (File. (str d "/" name))] :when (.isDirectory f)] [f i])))
                            b (when f (Files/readAllBytes (.toPath ^File f)))
                            i (count @flist)]
                        ;; changed during the build: record something that never matches, so dependents load from source
                        (swap! flist conj (cond
                                            (and (not f) dirf) [name dird Index/DIR (Index/names dirf)]
                                            (Reads/isInput name) [name -2 0 (Reads/hashOf (Reads/value name))]
                                            (moved? name) [name 0 -1 0]
                                            :else [name (or d -1) (if b (alength ^bytes b) 0) (if b (Index/copies (Index/hash b) (into-array File (map #(File. ^String %) (Boot/dirs))) name d true) 0)]))
                        (swap! files assoc name i) i)))
        readers [(file-id "data_readers.clj") (file-id "data_readers.cljc")]
        jclasses (vec (for [d (Boot/dirs) [_ rel] (class-files (.getAbsoluteFile (File. ^String d)))] (file-id rel)))
        ;; clj-reload parses every Clojure file it finds, also those that are no units (tests): the start check has to cover them too
        _ (doseq [n (keys @firsts)] (file-id n))
        _ (when (find-ns 'clj-reload.parse) (doseq [n (sort (filter #(re-find #"\.cljc?$" %) (keys @snapshot)))] (file-id n)))
        seen (java.util.HashSet.)
        ix (Index.)
        jars (vec (Boot/jars))
        classes (object-array (count paths))]
    (let [entries (java.util.ArrayList.)]
      (doseq [path paths :let [{:keys [key stock part]} (@recorded path)]]
        (let [cs (when-not (or stock part) (read-classes (entry-dir key)))]
          (aset classes (idx path) (into-array String (keys cs)))
          (doseq [[cn b] cs :let [rel (class-rel cn)] :when (.add seen rel)]
            (.add entries [rel b]))))
      (delta-or-image out entries))
    (let [us (map @recorded paths)]
      (set! (.deps ix) (into-array (map (fn [m] (int-array (keep idx (:deps m)))) us)))
      (set! (.fdeps ix) (into-array (map (fn [p m] (int-array (distinct (concat [(file-id (str p ".clj")) (file-id (str p ".cljc"))]
                                                                                (map file-id (:res m)) [(file-id (str p "__init.class"))] readers)))) paths us)))
      (set! (.parent ix) (int-array (map #(get idx (:parent %) -1) us)))
      (set! (.flags ix) (int-array (map (fn [p m] (cond (:stock m) Index/STOCK (@source-only p) Index/SOURCE (@stateful-units p) Index/ALONE :else 0)) paths us)))
      (set! (.units ix) (into-array String paths))
      (set! (.classes ix) (into-array (Class/forName "[Ljava.lang.String;") (seq classes)))
      (set! (.env ix) (Boot/env))
      (set! (.jars ix) (into-array String jars))
      (set! (.jarSize ix) (long-array (map second @jars-at-start)))
      (set! (.jarTime ix) (long-array (map #(nth % 2) @jars-at-start)))
      (set! (.ndirs ix) (count (Boot/dirs)))
      (let [tm (fn [m] (int-array (map #(get @m % 0) paths)))
            own (map (fn [p m] (when (and (:src m) (dir-of (:url m)))
                                 (let [i (file-id (str p (re-find #"\.cljc?$" (:url m))))] (when (<= 0 (nth (@flist i) 2)) i)))) paths us)
            len (map (fn [i m] (if i (or (:ns-len m) 0) 0)) own us)]
        (set! (.start ix) (tm starts)) (set! (.nsEnd ix) (tm ns-ends)) (set! (.end ix) (tm ends))
        (set! (.src ix) (int-array (map #(or % -1) own)))
        (set! (.nsLen ix) (int-array len))
        (set! (.nsHash ix) (long-array (map (fn [n m] (if (pos? n) (Index/hash (:src m) n) 0)) len us)))
        (set! (.first ix) (int-array (map #(get @firsts (first %) Index/NEVER) @flist))))
      (set! (.files ix) (into-array String (map first @flist)))
      (set! (.fdir ix) (int-array (map second @flist)))
      (set! (.fsize ix) (long-array (map #(nth % 2) @flist)))
      (set! (.fhash ix) (long-array (map #(nth % 3) @flist))))
    (when (seq @stateful-units)
      (println "units with macros that change state while they are expanded:" (count @stateful-units))
      (spit (str out "/image.state") (apply str (for [[p ms] @stateful-units] (str p "\n" (apply str (for [m ms] (str "  " m "\n"))))))))
    (when predict?
     (let [ms (map @recorded paths)
          ran (group-by #(let [^String s % i (.indexOf s "$")] (cond (or (.startsWith s "=") (.startsWith s "?") (.startsWith s "~")) (munge-path (ns-path (subs s 1 (.indexOf s "/")))) (neg? i) s :else (subs s 0 i)))
                        (into (set (. Trace ran)) (mapcat :ran) (vals @recorded)))
          enumerated (into #{} (mapcat :enum) (vals @recorded))
          dir? #(and (:src %) (dir-of (:url %)))
          dir-paths (set (for [[p m] (map vector paths ms) :when (dir? m)] p))
          dir-nses (set (map (fn [^String p] (.. p (replace "/" ".") (replace "_" "-"))) dir-paths))
          refers-all? #(boolean (re-find #":refer[\s,]+:all|:use\b|[(/]use\b|[(/]refer\s" (String. ^bytes (:src %) "UTF-8")))
          ;; what a unit's compilation touched of the project: all an edit can make differ in it
          touched (fn [m all-names?]
                    (concat (for [^String s (:ran m)
                                  :when (case (.charAt s 0)
                                          (\? \^) (or all-names? (contains? dir-nses (subs s 1 (.indexOf s "/"))))
                                          (\= \~ \!) (contains? dir-nses (subs s 1 (.indexOf s "/")))
                                          (\+ \* \& \: \;) false
                                          true)]
                              s)
                            (for [p (:enum m) :when (dir-paths p)] (str "%" p))))
          [risky stateful] (risky-macros (into (set (. Trace ran)) (mapcat :ran) (vals @recorded)) dir-nses)
          expansions (into (set (. Trace ran)) (mapcat :ran) (vals @recorded))
          of (fn [c] (set (for [^String s expansions :when (= c (Character/valueOf (.charAt s 0)))] (subs s 1))))
          definers (sort (remove (of \;) (of \:)))]
      (Soft/write (File. (str out "/image.src"))
                  (into-array String risky)
                  (into-array String stateful)
                  (into-array String definers)
                  (int-array (map (fn [p m cs]
                                    (if (dir? m)
                                      (bit-or 0
                                              (if (seq (:parts m)) 2 0)
                                              (if (refers-all? m) 4 0)
                                              (if (enumerated p) 8 0))
                                      15))
                                  paths ms classes))
                  (into-array (Class/forName "[Ljava.lang.String;")
                              (map (fn [^String p m] (into-array String (if (dir? m) (ran (munge-path p)) []))) paths ms))
                  (into-array (Class/forName "[B") (map (fn [m] (if (dir? m) (:src m) (byte-array 0))) ms))
                  (into-array (Class/forName "[Ljava.lang.String;")
                              (map (fn [m] (into-array String (if (:stock m) [] (touched m (and (dir? m) (refers-all? m)))))) ms)))))
    (when-let [rf (and (find-ns 'clj-reload.parse) (resolve 'clj-reload.parse/read-file))]
      (let [fs (keep-indexed (fn [i [^String n d]] (when (and (>= d 0) (re-find #"\.cljc?$" n)) [i (File. (str (nth (Boot/dirs) d) "/" n))])) @flist)]
        (CljReload/write (File. (str out "/image.par")) (int-array (map first fs))
                         (object-array (map (fn [[_ f]] (try (rf f) (catch Throwable _))) fs)))))
    (spit (str out "/image.cnt") (apply str (for [p paths :let [n (:count (@recorded p))] :when n] (str n " " p "\n"))))
    (spit (str out "/image.keys") (apply str (for [p paths :let [k (:key (@recorded p))] :when k] (str k " " p "\n"))))
    (when predict?
     (let [jpk (mapv (fn [j] (let [fs (java.util.HashSet.)] [(JarDelta/packages (File. ^String j) fs) (JarDelta/readers fs)])) jars)
          jar-id (zipmap jars (range))
          jar-of (fn [m] (when-let [[_ p] (re-find #"^jar:file:(.*)!/" (str (:url m)))] (jar-id (java.net.URLDecoder/decode (.replace ^String p "+" "%2B") "UTF-8"))))
          strs (fn [x] (into-array String x)) us (map @recorded paths)
          res-names (vec (distinct (mapcat :res us))) res-id (zipmap res-names (range))]
      (JarDelta/write (File. (str out "/image.jix"))
                      (into-array (Class/forName "[Ljava.lang.String;") (map (comp strs first) jpk)) (boolean-array (map second jpk))
                      (int-array (map #(or (jar-of %) -1) us))
                      (strs res-names)
                      (into-array (Class/forName "[I")
                                  (map (fn [n] (int-array (distinct (keep #(jar-of {:url %}) (enumeration-seq (.getResources (loader) n)))))) res-names))
                      (into-array (Class/forName "[I") (map (fn [m] (int-array (map res-id (:res m)))) us))
                      (into-array (Class/forName "[Ljava.lang.String;") (map (comp strs :pk) us)))))
    (.write ix (File. (str out "/image.idx")) (File. (str out "/image.cls")))
    ;; what this image needs from the store, for the collector
    (spit (str out "/units")
          (apply str (for [[path {:keys [key stock part]}] @recorded :when (not (or stock part))
                           ]
                       (str "units " key "\n"))))
    (println "image: units" (count paths) "classes" (.size seen) "files" (count @flist))))

(defn jar-nses
  "names of the namespaces under prefix in the jar that holds the file"
  [file prefix]
  (when-let [[_ ^String jar] (re-find #"^jar:file:(.*)!/" (str (.getResource (loader) file)))]
    (with-open [j (java.util.jar.JarFile. jar)]
      (vec (for [e (enumeration-seq (.entries j)) :let [n (.getName ^java.util.jar.JarEntry e)]
                 :when (and (.startsWith n prefix) (re-find #"\.cljc?$" n))]
             (symbol (.. ^String (subs n 0 (.lastIndexOf n ".")) (replace \/ \.) (replace \_ \-))))))))

(defn main [store-dir out & roots]
  (let [t0 (System/nanoTime)]
    (reset! store store-dir)
    (doseq [d ["units" "tmp"]] (.mkdirs (File. (str store-dir "/" d))))
    (reset! snapshot (take-snapshot))
    (reset! jars-at-start (jar-stamps))
    (reset! salt (hex 13 predict? (Boot/env) (str (System/getProperty "img.salt")) (pr-str (into (sorted-map) *compiler-options*))
                      (slurp (.getResource (loader) "img/version"))
                      (pr-str @jars-at-start)
                      (pr-str (for [n ["data_readers.clj" "data_readers.cljc"] u (res-urls n)]
                                (hex (slurp-bytes u))))))
    (doseq [n ["data_readers.clj" "data_readers.cljc"]] (swap! firsts assoc n 0))
    (when-let [b (System/getProperty "img.base")]
      (let [fresh (Boot/freshUnits (File. b))
            ks (into {} (for [l (.split ^String (slurp (.replace b ".idx" ".keys")) "
") :let [[k p] (.split ^String l " ")] :when p] [p k]))]
        (reset! base-keys ks)
        (reset! base (into {} (for [p fresh :let [k (ks p)] :when (and k (.exists (unit-record k)))] [p k])))
        (println "base image: units usable" (count @base) "of" (count ks))))
    (install!)
    (when-not (Reads/install (into-array String [store-dir (.getParent (File. ^String (first (.split (System/getProperty "java.class.path") File/pathSeparator)))) (str (.getParent (.getAbsoluteFile (File. ^String out))))])
                             (reify java.util.function.BiConsumer
                               (accept [_ name compiling]
                                 (ours (if (Reads/isTaint name)
                                         (when-let [t (:taint (or *unit* @current))] (swap! t conj (subs name 7)))
                                         (input! name))))))
      (throw (Exception. "the build JVM runs without the agent that notes what is read")))
    (binding [*ns* (create-ns 'user)]
      (refer-clojure)
      (if (find-source "user") (load "/user") (do (input! "user.clj") (input! "user.cljc")))
      (doseq [r roots]
        (with-bindings (Boot/replBindings)
          (try (require (symbol r))
               (catch java.io.FileNotFoundException e (Boot/forgetFailed) (println "not preloaded:" r (.getMessage e)))
               (catch Throwable t (Boot/forgetFailed) (println "clj-image:" r "could not be loaded ahead:" (str (last (take-while some? (iterate #(.getCause ^Throwable %) t)))))))))
      ;; cider-nrepl loads the code of each middleware when a request first needs it
      (doseq [n (when (@recorded "cider/nrepl") (jar-nses "cider/nrepl.clj" "cider/nrepl/middleware/"))]
        (try (with-bindings (Boot/replBindings) (require n)) (catch Throwable t (println "skipped" n (str t))))))
    (Reads/stop)
    (set! (. Img rec) nil)
    (write-image out)
    (doseq [[p why] @tainted] (println "loads from source: a macro of" p "depends on what cannot be checked:" why))
    (doseq [[p why] @failed] (println "clj-image: not in the image, will load from source with everything that uses it:" p "-" why))
    (println "build ms" (quot (- (System/nanoTime) t0) 1000000))
    (flush)
    (System/exit 0)))
