(ns kondo-inc.engine
  "Incremental engine: clj-kondo's own analyser and linters, run per unit.

  A unit is a group of files that must be analysed together: normally one file,
  or all files that touch the same namespace name. Analysis of a unit depends on
  its own files and the configuration only. The lint phase also reads the vars of
  other namespaces, always through `idacs`. We hand the linters an `idacs` whose
  maps record every lookup, so each unit knows exactly which facts about other
  files its findings used. A unit is redone when its files changed or when one of
  those facts has another value."
  (:refer-clojure :exclude [run!])
  (:require
   [clj-kondo.impl.analyzer :as ana]
   [clj-kondo.impl.cache :as cache]
   [clj-kondo.impl.core :as core-impl]
   [clj-kondo.impl.linters :as l]
   [clj-kondo.impl.overrides :refer [overrides]]
   [clj-kondo.impl.types.utils :as tu]
   [clj-kondo.impl.utils :as utils]
   [kondo-inc.codec :as codec]
   [kondo-inc.store :as store])
  (:import
   [java.util ArrayList Arrays BitSet HashMap HashSet]
   [java.util.concurrent Callable ConcurrentHashMap Executors ExecutorService Future]))

(set! *warn-on-reflection* true)

(defn unsure
  "Signals that this run cannot be guaranteed to equal stock."
  [reason]
  (throw (ex-info reason {:kondo-inc/unsure reason})))

;;;; small primitives

(definterface ILongs
  (^long size [])
  (^long idx [^long k])
  (^long key [^long i])
  (^long value [^long i])
  (setValue [^long i ^long v])
  (^long add [^long k ^long v]))

(defn- slot ^long [^long k ^long mask]
  (bit-and (unchecked-multiply (bit-xor k (unsigned-bit-shift-right k 29)) -7046029254386353131) mask))

(deftype LongTable [^:unsynchronized-mutable ^longs ks
                    ^:unsynchronized-mutable ^longs vs
                    ^:unsynchronized-mutable ^ints slots
                    ^:unsynchronized-mutable ^long n]
  ILongs
  (size [_] n)
  (key [_ i] (aget ks i))
  (value [_ i] (aget vs i))
  (setValue [_ i v] (aset vs i v) nil)
  (idx [_ k]
    (let [mask (dec (alength slots))]
      (loop [s (slot k mask)]
        (let [i (aget slots s)]
          (cond (zero? i) -1
                (= k (aget ks (dec i))) (long (dec i))
                :else (recur (bit-and (inc s) mask)))))))
  (add [this k v]
    (let [i (.idx this k)]
      (if (>= i 0)
        i
        (do
          (when (= n (alength ks))
            (set! ks (Arrays/copyOf ks (int (* 2 n))))
            (set! vs (Arrays/copyOf vs (int (* 2 n)))))
          (when (> (* 2 (inc n)) (alength slots))
            (let [m (* 2 (alength slots))
                  mask (dec m)
                  s2 (int-array m)]
              (dotimes [j n]
                (loop [s (slot (aget ks j) mask)]
                  (if (zero? (aget s2 s))
                    (aset s2 s (int (inc j)))
                    (recur (bit-and (inc s) mask)))))
              (set! slots s2)))
          (let [mask (dec (alength slots))]
            (loop [s (slot k mask)]
              (if (zero? (aget slots s))
                (aset slots s (int (inc n)))
                (recur (bit-and (inc s) mask)))))
          (aset ks n k)
          (aset vs n v)
          (set! n (inc n))
          (dec n))))))

(defn- long-table ^kondo_inc.engine.ILongs [^long capacity]
  (let [cap (max 16 capacity)
        m (loop [m 32] (if (< m (* 2 (inc cap))) (recur (* 2 m)) m))]
    (LongTable. (long-array cap) (long-array cap) (int-array m) 0)))

(definterface IInts
  (push [^long x])
  (^long count [])
  (^ints toArray []))

(deftype IntBuf [^:unsynchronized-mutable ^ints a ^:unsynchronized-mutable ^long n]
  IInts
  (push [_ x]
    (when (= n (alength a)) (set! a (Arrays/copyOf a (int (* 2 n)))))
    (aset a n (int x))
    (set! n (inc n))
    nil)
  (count [_] n)
  (toArray [_] (Arrays/copyOf a (int n))))

(defn- int-buf ^kondo_inc.engine.IInts [] (IntBuf. (int-array 1024) 0))

(defn- mix ^long [^long x]
  (let [x (unchecked-multiply (bit-xor x (unsigned-bit-shift-right x 30)) -4658895280553007687)
        x (unchecked-multiply (bit-xor x (unsigned-bit-shift-right x 27)) -7723592293110705685)]
    (bit-xor x (unsigned-bit-shift-right x 31))))

(defn- raw-key
  "Key of the unresolved form of the var with this key."
  ^long [^long k] (mix (bit-xor k 0x5bd1e9955bd1e995)))

(defn- pmap-all
  "Applies f to all xs on n threads, results in order. Any failure is rethrown."
  [f xs]
  (let [n (.availableProcessors (Runtime/getRuntime))]
    (if (or (= 1 n) (nil? (next xs)))
      (mapv f xs)
      (let [^ExecutorService es (Executors/newFixedThreadPool n)]
        (try
          (let [futs (mapv (fn [x]
                             (let [^Callable task (bound-fn [] (f x))]
                               (.submit es task)))
                           xs)]
            (mapv (fn [^Future fut]
                    (try (.get fut)
                         (catch java.util.concurrent.ExecutionException e
                           (throw (.getCause e)))))
                  futs))
          (finally (.shutdownNow es)))))))

;;;; analysis

(def ^:private user-filename
  "Stands in for the file name of the shared `user` namespace. In stock that is
  whichever file was analysed last, so a finding that would print it is not ours
  to predict: it makes the run unsure."
  "\u0000user")

(defn- new-ctx
  "The ctx of clj-kondo.core/run!, restricted to what we support."
  [{:keys [config classpath cfg-dir re-find-memo]} inline]
  {:config-hash nil
   :dependencies nil
   :copy-configs false
   :skip-lint false
   :config-dir cfg-dir
   :config config
   :classpath classpath
   :global-config config
   :files (atom 0)
   :findings (atom [])
   :namespaces (atom {})
   :analysis nil
   :cache-dir nil
   :used-namespaces (atom {:clj #{} :cljs #{} :cljc #{}})
   :ignores (atom {})
   :analyze-var-usages? true
   :java-class-usages (atom [])
   :allow-string-hooks (-> config :hooks :__dangerously-allow-string-hooks__)
   :inline-config-fn (fn [file configs] (swap! inline conj [file configs]))
   :re-find-memo re-find-memo})

(defn- analyze-file! [ctx {:keys [path lang ^bytes bytes]}]
  (ana/analyze-input ctx path nil (String. bytes "UTF-8") lang false))

(defn- blank-user
  "What analysis leaves in the `user` namespace for a file that does nothing there."
  [env {:keys [path lang]}]
  (let [ctx (new-ctx env (atom []))]
    (binding [*err* (java.io.Writer/nullWriter)] ; no progress dot for this
      (ana/analyze-input ctx path nil "" lang false))
    @(:namespaces ctx)))

(defn- trivial-user? [env files namespaces]
  (every? (fn [[base m]]
            (every? (fn [[lang nss]]
                      (or (not (contains? nss 'user))
                          (some (fn [f]
                                  (= (dissoc (get nss 'user) :filename)
                                     (dissoc (get-in (blank-user env f) [base lang 'user]) :filename)))
                                (filter #(= base (:lang %)) files))))
                    m))
          namespaces))

(defn- analyze-unit
  "Analyses files, in this order, as one unit."
  [env files]
  (let [inline (atom [])
        ctx (new-ctx env inline)
        _ (doseq [f files] (analyze-file! ctx f))
        namespaces @(:namespaces ctx)
        trivial? (trivial-user? env files namespaces)
        names (into #{} (for [[_ m] namespaces [_ nss] m [n _] nss
                              :when (not (and trivial? (= 'user n)))]
                          n))
        _ (when-not trivial?
            (swap! (:namespaces ctx)
                   (fn [nss]
                     (reduce (fn [nss [b l]]
                               (cond-> nss
                                 (get-in nss [b l 'user]) (assoc-in [b l 'user :filename] user-filename)))
                             nss (for [[b m] nss [l _] m] [b l])))))
        indexed (overrides (core-impl/namespaces->indexed-defs ctx))
        defs (into {} (for [b [:clj :cljs :cljc]]
                        ;; a namespace without vars has no entry in clj and cljs, so to
                        ;; stock it does not exist
                        [b (into {} (filter val)
                                 (cond-> (get-in indexed [b :defs]) trivial? (dissoc 'user)))]))]
    (when (contains? names 'cljs.core)
      ;; overrides for it cross file boundaries
      (unsure "the code defines vars in cljs.core"))
    {:files files
     :ctx ctx
     :names names
     :defs defs
     :used (into {} (for [b [:clj :cljs :cljc]]
                      ;; string requires are JavaScript modules, stock never loads those
                      [b (into [] (filter #(and (symbol? %) (not (string? (:raw-name (meta %))))))
                               (get @(:used-namespaces ctx) b))]))
     :inline @inline}))

;;;; the world outside a unit

(def ^:private bucket-order {:clj 0 :cljs 1 :cljc 2 :final 3})

(defn- ns-key ^long [bucket ns-sym]
  (mix (unchecked-add (codec/h64 ns-sym) (long (get {:clj 11 :cljs 22 :cljc 33 :linted 44} bucket)))))

(defn- var-key ^long [^long nsk sub nm]
  (mix (bit-xor (codec/h64 nm) (mix (unchecked-add nsk (long (case sub nil 0 :clj 1 :cljs 2)))))))

(defn- value-hash
  "Hash of a var as others see it. Its position is only compared with calls in
  the same namespace, which are in the same unit, so it does not count."
  ^long [v]
  (cond (nil? v) 0
        (map? v) (codec/h64 (dissoc v :row :col))
        :else (codec/h64 v)))

;; kind: 0 absent, 1 built into clj-kondo, 2 defined by the linted files
(deftype NsInfo [bucket ns-sym ^long k ^long kind data ^ConcurrentHashMap entries])

;; deps: LongTable of the raw facts that went into value, or nil
(deftype Entry [^long k value ^long h ^long rawh deps])

(deftype World [^HashMap providers  ; [bucket ns] -> delay of raw data
                ^HashMap used       ; ns -> bit set of base langs that use it
                file-langs          ; base langs that have any file
                ^ConcurrentHashMap infos])

(defn- langs-loading
  "Bits of the base langs whose used namespaces are looked up in bucket."
  ^long [bucket]
  (if (identical? :cljs bucket) 6 7))

(def ^:private builtin
  (utils/memoize' (fn [bucket ns-sym] (cache/from-cache-1 nil bucket ns-sym))))

(def ^:private java-classes
  (reify clojure.lang.ILookup
    (valAt [_ clazz] (builtin "java" clazz))
    (valAt [_ clazz not-found] (or (builtin "java" clazz) not-found))))

(defn- used-bits ^long [^World w ns-sym]
  (long (or (.get ^HashMap (.-used w) ns-sym) 0)))

(defn- load-info [^World w bucket ns-sym]
  (let [k (ns-key bucket ns-sym)
        p (.get ^HashMap (.-providers w) [bucket ns-sym])]
    (cond
      p (NsInfo. bucket ns-sym k 2 @p (ConcurrentHashMap.))
      ;; every cljc file registers a user namespace, and there an empty one counts
      (and (= 'user ns-sym) (identical? :cljc bucket) (contains? (.-file-langs w) bucket))
      (NsInfo. bucket ns-sym k 2 {:filename ""} (ConcurrentHashMap.))
      :else
      (if-let [b (when-not (zero? (bit-and (langs-loading bucket) (used-bits w ns-sym)))
                   (builtin bucket ns-sym))]
        (NsInfo. bucket ns-sym k 1 b nil)
        (NsInfo. bucket ns-sym k 0 nil nil)))))

(defn- info ^NsInfo [^World w bucket ns-sym]
  (let [^ConcurrentHashMap m (.-infos w)
        id [bucket ns-sym]]
    (or (.get m id)
        (let [i (load-info w bucket ns-sym)]
          (or (.putIfAbsent m id i) i)))))

(defn- linted?
  "Is ns-sym in stock's :linted-namespaces: used somewhere, and known?"
  [^World w ns-sym]
  (boolean (some (fn [bucket]
                   (and (not (zero? (bit-and (langs-loading bucket) (used-bits w ns-sym))))
                        (pos? (.-kind (info w bucket ns-sym)))))
                 [:clj :cljs :cljc])))

(declare idacs)

(defn- raw-value [^NsInfo i sub nm]
  (let [d (.-data i)]
    (if sub (get (get d sub) nm) (get d nm))))

(defn- entry
  "The var as the linters see it: return types resolved, like cache/update-defs."
  ^Entry [w ^NsInfo i sub nm]
  (let [^ConcurrentHashMap m (.-entries i)
        id (if sub [sub nm] nm)]
    (or (.get m id)
        (let [v (raw-value i sub nm)
              k (var-key (.-k i) sub nm)
              rawh (value-hash v)
              e (if (and (map? v) (:arities v))
                  (let [^kondo_inc.engine.ILongs rec (long-table 16)
                        r (get (tu/resolve-return-types (idacs w (.-bucket i) rec) {nm v}) nm)]
                    (Entry. k r (value-hash r) rawh (when (pos? (.size rec)) rec)))
                  (Entry. k v rawh rawh nil))]
          (or (.putIfAbsent m id e) e)))))

(deftype NsView [w ^NsInfo i sub stage ^kondo_inc.engine.ILongs rec]
  clojure.lang.ILookup
  (valAt [_ nm]
    (cond
      (nil? nm) nil
      (and (nil? sub) (identical? :cljc (.-bucket i)) (or (identical? :clj nm) (identical? :cljs nm)))
      (NsView. w i nm stage rec)
      (identical? :final stage)
      (let [e (entry w i sub nm)]
        (.add rec (.-k e) (.-h e))
        (.-value e))
      ;; while resolving types, stock has already resolved the buckets before this one
      (< (long (bucket-order (.-bucket i))) (long (bucket-order stage)))
      (let [e (entry w i sub nm)]
        (.add rec (raw-key (.-k e)) (.-rawh e))
        (when-let [^kondo_inc.engine.ILongs deps (.-deps e)]
          (dotimes [j (.size deps)] (.add rec (.key deps j) (.value deps j))))
        (.-value e))
      :else
      (let [v (raw-value i sub nm)]
        (.add rec (raw-key (var-key (.-k i) sub nm)) (value-hash v))
        v)))
  (valAt [this nm not-found]
    (let [v (.valAt this nm)] (if (nil? v) not-found v))))

(deftype Defs [w bucket stage ^kondo_inc.engine.ILongs rec]
  clojure.lang.ILookup
  (valAt [_ ns-sym]
    (when (symbol? ns-sym)
      (let [i (info w bucket ns-sym)]
        (.add rec (.-k i) (.-kind i))
        (case (.-kind i)
          0 nil
          1 (.-data i)
          (NsView. w i nil stage rec)))))
  (valAt [this ns-sym not-found]
    (let [v (.valAt this ns-sym)] (if (nil? v) not-found v))))

(deftype Linted [w ^kondo_inc.engine.ILongs rec]
  java.util.Set
  (contains [_ ns-sym]
    (boolean
     (when (symbol? ns-sym)
       (let [r (linted? w ns-sym)]
         (.add rec (ns-key :linted ns-sym) (if r 1 0))
         r)))))

(defn- idacs
  "Stock's merged view of all definitions; lookups go to rec."
  [w stage rec]
  {:clj {:defs (Defs. w :clj stage rec)}
   :cljs {:defs (Defs. w :cljs stage rec)}
   :cljc {:defs (Defs. w :cljc stage rec)}
   :linted-namespaces (Linted. w rec)
   ;; only the classes that ship with clj-kondo, so nothing to record
   :java-member-definitions java-classes})

;;;; linting

(defn- lint-unit
  "The lint phase and result handling of clj-kondo.core/run! for one unit."
  [{:keys [config format-fn]} w {:keys [ctx files] :as unit}]
  (let [rec (long-table 256)
        ids (idacs w :final rec)]
    (l/lint-var-usage ctx ids)
    (l/lint-unused-namespaces! ctx ids)
    (l/lint-unused-private-vars! ctx)
    (l/lint-bindings! ctx)
    (l/lint-unresolved-symbols! ctx)
    (l/lint-unresolved-vars! ctx)
    (l/lint-unused-imports! ctx)
    (l/lint-unresolved-namespaces! ctx)
    (l/lint-discouraged-namespaces! ctx)
    (l/lint-unused-excluded-vars! ctx)
    (l/lint-class-usage ctx ids)
    (l/lint-protocol-impls! ctx ids)
    (l/lint-redundant-ignores ctx)
    (let [fs (group-by (juxt :filename :row :col :type :cljc) @(:findings ctx))
          fs (core-impl/filter-findings ctx config fs)
          fs (into [] (dedupe) (sort-by (juxt :filename :row :col :message) fs))
          by-file (group-by :filename fs)
          paths (into #{} (map :path) files)]
      ;; checked before :output :include-files and :exclude-files could hide it
      (when (or (some #(= user-filename (:filename %)) @(:findings ctx))
                (not (every? paths (keys by-file))))
        (unsure "a finding depends on the order in which files are linted"))
      (-> (dissoc unit :ctx)
          (assoc :deps rec
                 :lines (mapv (fn [{:keys [path]}]
                                (mapv (fn [f] [(:level f) (format-fn f)]) (get by-file path)))
                              files))))))

;;;; previous state

(defn- sig ^long [{:keys [path h1 h2]}]
  (mix (unchecked-add (codec/h64 path) (mix (bit-xor (long h1) (mix (long h2)))))))

(defn- overlap ^long [^HashSet current ^longs sigs]
  (areduce sigs i n 0 (if (.contains current (aget sigs i)) (inc n) n)))

(defn- pick-base
  "The stored state that shares the most files with the current one."
  [handles sigs]
  (let [current (HashSet. ^java.util.Collection sigs)]
    (->> handles
         (keep (fn [h]
                 (try [(overlap current (store/section h "fsig")) h]
                      (catch Exception _ nil))))
         (reduce (fn [best c] (if (> (long (first c)) (long (first best))) c best)) [0 nil])
         second)))

(def ^:private lang-bit {:clj 1 :cljs 2 :cljc 4})
(def ^:private buckets [:clj :cljs :cljc])

(defn- load-base [h]
  (when h
    (try
      (let [s #(store/section h %)
            ^longs kv (s "keys")
            n (quot (alength kv) 2)
            ^kondo_inc.engine.ILongs table (long-table n)]
        (dotimes [i n] (.add table (aget kv (* 2 i)) (aget kv (inc (* 2 i)))))
        {:table table
         :fsig (s "fsig") :funit (s "funit")
         :names (object-array (codec/decode (s "names")))
         :fnames-off (s "fnames-off") :fnames (s "fnames")
         :used-off (s "used-off") :used (s "used")
         :prov-off (s "prov-off") :prov (s "prov") :prov-blob (s "prov-blob")
         :defs (s "defs")
         :deps-off (s "deps-off") :deps (s "deps")
         :vd-key (s "vd-key") :vd-prov (s "vd-prov") :vd-off (s "vd-off") :vd (s "vd")
         :lines (codec/decode (s "lines"))
         :inline (codec/decode (s "inline"))})
      (catch Exception _ nil))))

(defn- csr
  "Row i of a ragged int array."
  [^ints off ^ints a i]
  (let [i (int i)
        from (aget off i)
        n (- (aget off (inc i)) from)]
    (loop [j 0 r (transient [])]
      (if (< j n) (recur (inc j) (conj! r (aget a (+ from j)))) (persistent! r)))))

(defn- base-defs
  "Delay of the raw definitions stored for provider row p."
  [{:keys [^longs prov-blob ^bytes defs]} p]
  (let [p (long p)
        off (aget prov-blob (* 2 p))
        len (aget prov-blob (inc (* 2 p)))]
    (delay (codec/decode defs off len))))

(defn- prov-id [{:keys [^objects names ^ints prov]} p]
  (let [x (aget prov (int p))]
    [(nth buckets (bit-and x 3)) (aget names (bit-shift-right x 2))]))

;;;; grouping files into units

(defn- group-files
  "Groups file indexes that share a namespace name, in listing order."
  [names-of ^long n]
  (let [parent (int-array (range n))
        find (fn [i] (loop [i (long i)]
                       (let [p (long (aget parent i))]
                         (if (= p i) i
                             (do (aset parent i (aget parent p)) (recur (long (aget parent p))))))))
        owner (HashMap.)]
    (dotimes [i n]
      (doseq [nm (names-of i)]
        (if-let [j (.get owner nm)]
          (let [a (long (find i)) b (long (find j))]
            (aset parent (max a b) (int (min a b))))
          (.put owner nm i))))
    (let [groups (java.util.LinkedHashMap.)]
      (dotimes [i n]
        (let [r (find i)
              ^ArrayList g (or (.get groups r)
                               (let [g (ArrayList.)] (.put groups r g) g))]
          (.add g i)))
      (mapv vec (.values groups)))))

;;;; the run

(defn- fresh-units
  "Analyses what is new. Returns a vector of units in listing order; a unit kept
  from base is {:base unit-index :idxs [...]}, others are analysed."
  [env files sigs base]
  (let [n (count files)
        old (HashMap.)
        _ (when base
            (let [^longs s (:fsig base)] (dotimes [i (alength s)] (.put old (aget s i) i))))
        old-of (mapv #(.get old %) sigs)
        changed (filterv #(nil? (nth old-of %)) (range n))
        solo (into {} (pmap-all (fn [i] [i (analyze-unit env [(nth files i)])]) changed))
        names-of (fn [i]
                   (if-let [o (nth old-of i)]
                     (mapv #(aget ^objects (:names base) %) (csr (:fnames-off base) (:fnames base) o))
                     (:names (solo i))))
        groups (group-files names-of n)
        old-members (when base
                      (let [m (HashMap.) ^ints fu (:funit base)]
                        (dotimes [i (alength fu)]
                          (.put m (aget fu i) (conj (or (.get m (aget fu i)) []) i)))
                        m))
        units (mapv (fn [g]
                      (let [os (mapv old-of g)
                            u (when (every? some? os) (aget ^ints (:funit base) (int (nth os 0))))]
                        (cond
                          (and u (= os (.get ^HashMap old-members u))) {:base u :idxs g :old os}
                          (and (= 1 (count g)) (solo (first g))) (assoc (solo (first g)) :idxs g)
                          :else {:todo true :idxs g})))
                    groups)
        joint (pmap-all #(assoc (analyze-unit env (mapv files (:idxs %))) :idxs (:idxs %))
                        (filterv :todo units))
        joint (into {} (map (juxt :idxs identity)) joint)]
    [(mapv #(if (:todo %) (joint (:idxs %)) %) units)
     names-of]))

(defn- build-world
  [units base files]
  (let [providers (HashMap.)
        used (HashMap.)
        add-used (fn [ns-sym ^long bit]
                   (.put used ns-sym (bit-or bit (long (or (.get used ns-sym) 0)))))]
    (when base
      (let [{:keys [^objects names ^ints used-off prov-off]} base
            ^ints ua (:used base)
            ^ints prov-off prov-off
            bits (int-array (alength names))]
        (doseq [{b :base} units :when b]
          (let [b (int b)]
            (loop [j (aget used-off b)]
              (when (< j (aget used-off (inc b)))
                (let [x (aget ua j) nm (bit-shift-right x 3)]
                  (aset bits nm (int (bit-or (aget bits nm) (bit-and x 7)))))
                (recur (inc j))))
            (loop [p (aget prov-off b)]
              (when (< p (aget prov-off (inc b)))
                (.put providers (prov-id base p) (base-defs base p))
                (recur (inc p))))))
        (dotimes [i (alength names)]
          (when-not (zero? (aget bits i)) (add-used (aget names i) (aget bits i))))))
    (doseq [u units :when (:defs u)]
      (doseq [[b nss] (:defs u) [n data] nss] (.put providers [b n] (delay data)))
      (doseq [[b nss] (:used u) n nss] (add-used n (lang-bit b))))
    (World. providers used (into #{} (map :lang) files) (ConcurrentHashMap.))))

(defn- each-var
  "Calls f with sub-language and name of everything that can be looked up in data."
  [bucket data f]
  (if (identical? :cljc bucket)
    (doseq [[k v] data]
      (if (or (identical? :clj k) (identical? :cljs k))
        (doseq [[nm _] v] (f k nm))
        (f nil k)))
    (doseq [[k _] data] (f nil k))))

(defn- set-at
  "The HashSet at k in m, created when missing."
  ^HashSet [^HashMap m k]
  (or (.get m k)
      (let [s (HashSet.)] (.put m k s) s)))

(defn- stale-units
  "Updates the fact table of base to the current world and returns the indexes of
  the base units that used a fact whose value changed."
  [{:keys [^kondo_inc.engine.ILongs table ^ints used-off ^ints prov-off ^objects names] :as base}
   ^World w units]
  (let [kept (BitSet.)
        _ (doseq [{b :base} units :when b] (.set kept (int b)))
        n-units (dec (alength used-off))
        dirty-old (filterv #(not (.get kept (int %))) (range n-units))
        changed (BitSet.)
        check (fn [^long k ^long v]
                (let [i (long (.idx table k))]
                  (when (and (>= i 0) (not= v (.value table i)))
                    (.setValue table i v)
                    (.set changed (int i)))))
        dirty-provs (for [b dirty-old, p (range (aget prov-off (int b)) (aget prov-off (inc (int b))))] p)
        candidates (HashSet.)]
    (doseq [b dirty-old x (csr used-off (:used base) b)] (.add candidates (aget names (bit-shift-right (long x) 3))))
    (doseq [p dirty-provs] (.add candidates (second (prov-id base p))))
    (doseq [u units :when (:defs u)]
      (doseq [[_ nss] (:used u) n nss] (.add candidates n))
      (.addAll candidates ^java.util.Collection (:names u)))
    (.add candidates 'user)
    (doseq [n candidates]
      (doseq [b buckets]
        (let [i (info w b n)] (check (.-k i) (.-kind i))))
      (check (ns-key :linted n) (if (linted? w n) 1 0)))
    ;; everything defined, before or now, by the files that changed
    (let [touched (HashMap.)
          touch (fn [id data]
                  (each-var (first id) data
                            (fn [sub nm]
                              (.add (set-at touched id) [sub nm]))))]
      (doseq [p dirty-provs] (touch (prov-id base p) @(base-defs base p)))
      (doseq [u units :when (:defs u) [b nss] (:defs u) [n data] nss] (touch [b n] data))
      (let [current (fn [[bucket n :as id] raw?]
                      (let [i (info w bucket n)
                            nsk (.-k i)
                            there? (= 2 (.-kind i))]
                        (doseq [[sub nm] (.get touched id)]
                          (let [k (var-key nsk sub nm)
                                k (if raw? (raw-key k) k)]
                            (when (>= (.idx table k) 0)
                              (check k (cond (not there?) 0
                                             raw? (value-hash (raw-value i sub nm))
                                             :else (.-h (entry w i sub nm)))))))))]
        (doseq [id (.keySet touched)] (current id true))
        ;; resolved return types elsewhere that went through a changed var
        (let [^ints vd-key (:vd-key base) ^ints vd-prov (:vd-prov base)
              ^ints vd-off (:vd-off base) ^ints vd (:vd base)
              redo (HashMap.)]
          (dotimes [r (alength vd-key)]
            (when (loop [j (aget vd-off r)]
                    (and (< j (aget vd-off (inc r)))
                         (or (.get changed (aget vd j)) (recur (inc j)))))
              (let [p (aget vd-prov r)]
                (.add (set-at redo p) (.key table (aget vd-key r))))))
          (doseq [[p ^HashSet ks] redo]
            (let [[bucket n] (prov-id base p)
                  i (info w bucket n)]
              (when (= 2 (.-kind i))
                (each-var bucket (.-data i)
                          (fn [sub nm]
                            (let [k (var-key (.-k i) sub nm)]
                              (when (.contains ks k)
                                (check k (.-h (entry w i sub nm)))))))))))
        (doseq [id (.keySet touched)] (current id false))))
    (let [^ints off (:deps-off base) ^ints deps (:deps base)]
      (into #{}
            (filter (fn [b]
                      (let [b (int b)]
                        (loop [j (aget off b)]
                          (and (< j (aget off (inc b)))
                               (or (.get changed (aget deps j)) (recur (inc j))))))))
            (keep :base units)))))

;;;; the next state

(defn- to-arrays [rows]
  (let [^kondo_inc.engine.IInts off (int-buf) ^kondo_inc.engine.IInts a (int-buf)]
    (.push off 0)
    (doseq [r rows]
      (doseq [x r] (.push a (long x)))
      (.push off (.count a)))
    [(.toArray off) (.toArray a)]))

(defn- sections
  [units names-of sigs base ^World w lines inline]
  (let [name-ids (HashMap.)
        name-list (ArrayList.)
        name-id (fn ^long [nm]
                  (long (or (.get name-ids nm)
                            (let [i (.size name-list)]
                              (.add name-list nm) (.put name-ids nm i) i))))
        ;; ids of base names in the new list
        remap (when base (let [^objects ns (:names base)
                               a (int-array (alength ns))]
                           (dotimes [i (alength ns)] (aset a i (int (name-id (aget ns i)))))
                           a))
        ^kondo_inc.engine.ILongs table (long-table (if base (.size ^kondo_inc.engine.ILongs (:table base)) 65536))
        ^kondo_inc.engine.ILongs old (:table base)
        old->new (when base (doto (int-array (.size old)) (Arrays/fill (int -1))))
        old-key (fn ^long [^long i]
                  (let [i (int i) j (aget ^ints old->new i)]
                    (if (>= j 0) (long j)
                        (let [j (.add table (.key old i) (.value old i))]
                          (aset ^ints old->new i (int j))
                          j))))
        funit (int-array (count sigs))
        ^kondo_inc.engine.IInts used-off (int-buf)
        ^kondo_inc.engine.IInts used (int-buf)
        ^kondo_inc.engine.IInts prov-off (int-buf)
        ^kondo_inc.engine.IInts prov (int-buf)
        prov-blob (ArrayList.)
        ^kondo_inc.engine.IInts deps-off (int-buf)
        ^kondo_inc.engine.IInts deps (int-buf)
        blobs (java.io.ByteArrayOutputStream. 1048576)
        prov-ids (HashMap.)
        add-prov (fn [id ^bytes b ^long off ^long len]
                   (.put prov-ids id (.count prov))
                   (.push prov (+ (* 4 (name-id (second id)))
                                  (long (bucket-order (first id)))))
                   (.add prov-blob (long (.size blobs)))
                   (.add prov-blob len)
                   (.write blobs b (int off) (int len)))]
    (.push used-off 0) (.push prov-off 0) (.push deps-off 0)
    (dotimes [ui (count units)]
      (let [u (nth units ui)]
        (doseq [i (:idxs u)] (aset funit (int i) (int ui)))
        (if-let [b (:base u)]
          (let [b (int b)
                ^ints uo (:used-off base) ^ints ua (:used base)
                ^ints po (:prov-off base) ^longs pb (:prov-blob base)
                ^ints d-o (:deps-off base) ^ints da (:deps base)]
            (loop [j (aget uo b)]
              (when (< j (aget uo (inc b)))
                (let [x (aget ua j)]
                  (.push used (+ (* 8 (aget ^ints remap (bit-shift-right x 3))) (bit-and x 7))))
                (recur (inc j))))
            (loop [p (aget po b)]
              (when (< p (aget po (inc b)))
                (add-prov (prov-id base p) (:defs base) (aget pb (* 2 p)) (aget pb (inc (* 2 p))))
                (recur (inc p))))
            (loop [j (aget d-o b)]
              (when (< j (aget d-o (inc b)))
                (.push deps (long (old-key (aget da j))))
                (recur (inc j)))))
          (let [^kondo_inc.engine.ILongs d (:deps u)]
            (doseq [[l nss] (:used u) n nss] (.push used (+ (* 8 (long (name-id n))) (long (lang-bit l)))))
            (doseq [[id ^bytes b] (:blobs u)] (add-prov id b 0 (alength b)))
            (dotimes [j (.size d)] (.push deps (.add table (.key d j) (.value d j))))))
        (.push used-off (.count used)) (.push prov-off (.count prov)) (.push deps-off (.count deps))))
    ;; how the types of the vars in use were resolved
    (let [^kondo_inc.engine.IInts vd-key (int-buf)
          ^kondo_inc.engine.IInts vd-prov (int-buf)
          ^kondo_inc.engine.IInts vd-off (int-buf)
          ^kondo_inc.engine.IInts vd (int-buf)
          done (HashSet.)]
      (.push vd-off 0)
      (doseq [^NsInfo i (.values ^ConcurrentHashMap (.-infos w)) :when (= 2 (.-kind i))
              :let [p (.get prov-ids [(.-bucket i) (.-ns-sym i)])]
              :when p
              ^Entry e (.values ^ConcurrentHashMap (.-entries i))]
        (let [ki (.idx table (.-k e))]
          (when (>= ki 0)
            (.add done ki)
            (when-let [^kondo_inc.engine.ILongs d (.-deps e)]
              (.push vd-key ki) (.push vd-prov (long p))
              (dotimes [j (.size d)] (.push vd (.add table (.key d j) (.value d j))))
              (.push vd-off (.count vd))))))
      (when base
        (let [^ints ok (:vd-key base) ^ints op (:vd-prov base) ^ints oo (:vd-off base) ^ints ov (:vd base)]
          (dotimes [r (alength ok)]
            (let [ki (aget ^ints old->new (aget ok r))
                  p (when (and (>= ki 0) (not (.contains done (long ki))))
                      (.get prov-ids (prov-id base (aget op r))))]
              (when p
                (.push vd-key ki) (.push vd-prov (long p))
                (loop [j (aget oo r)]
                  (when (< j (aget oo (inc r)))
                    (.push vd (long (old-key (aget ov j))))
                    (recur (inc j))))
                (.push vd-off (.count vd)))))))
      (let [[fnames-off fnames] (to-arrays (map #(map name-id (names-of %)) (range (count sigs))))
            kv (long-array (* 2 (.size table)))]
        (dotimes [i (.size table)]
          (aset kv (* 2 i) (.key table i))
          (aset kv (inc (* 2 i)) (.value table i)))
        [["fsig" (long-array sigs)] ["funit" funit]
         ["names" (codec/encode (vec name-list))]
         ["fnames-off" fnames-off] ["fnames" fnames]
         ["used-off" (.toArray used-off)] ["used" (.toArray used)]
         ["prov-off" (.toArray prov-off)] ["prov" (.toArray prov)] ["prov-blob" (long-array prov-blob)]
         ["defs" (.toByteArray blobs)]
         ["deps-off" (.toArray deps-off)] ["deps" (.toArray deps)]
         ["vd-key" (.toArray vd-key)] ["vd-prov" (.toArray vd-prov)]
         ["vd-off" (.toArray vd-off)] ["vd" (.toArray vd)]
         ["keys" kv]
         ["lines" (codec/encode lines)]
         ["inline" (codec/encode inline)]]))))

(defn- encode-defs [u]
  (assoc u :blobs (vec (for [[b nss] (:defs u) [n data] nss] [[b n] (codec/encode data)]))))

(defn- inline-effects
  "Last [relative-path content-or-nil] per file in a unit's listing order."
  [^java.io.File cfg-dir {:keys [inline]}]
  (let [root (.toPath (.getCanonicalFile cfg-dir))]
    (mapv (fn [[^java.io.File f configs]]
            [(str (.relativize root (.toPath f))) configs])
          inline)))

(defn run!
  "Lints files against the best of the stored states. See kondo-inc.main for the
  shape of the argument and the result."
  [{:keys [config classpath cfg-dir files bases]}]
  (let [env {:config config
             :classpath classpath
             :cfg-dir cfg-dir
             :format-fn (core-impl/format-output config)
             :re-find-memo (let [pat (utils/memoize' re-pattern)]
                             (utils/memoize' (fn [p s] (re-find (pat p) s))))}
        sigs (mapv sig files)
        base (load-base (pick-base (force bases) sigs))
        [units names-of] (fresh-units env files sigs base)
        w (build-world units base files)
        stale (if base (stale-units base w units) #{})
        todo (filterv #(or (nil? (:base %)) (stale (:base %))) units)
        done (pmap-all (fn [u]
                         (let [u (if (:base u)
                                   (assoc (analyze-unit env (mapv files (:idxs u))) :idxs (:idxs u))
                                   u)]
                           (encode-defs (lint-unit env w u))))
                       todo)
        done (into {} (map (juxt :idxs identity)) done)
        units (mapv #(get done (:idxs %) %) units)
        n (count files)
        lines (object-array n)
        inline (object-array n)]
    (doseq [u units]
      (if (:base u)
        (doseq [[i o] (map vector (:idxs u) (:old u))]
          (aset lines i (nth (:lines base) o))
          (aset inline i (nth (:inline base) o)))
        (do (doseq [[i ls] (map vector (:idxs u) (:lines u))] (aset lines i ls))
            ;; effects belong to the unit; keep them on its first file
            (aset inline (first (:idxs u)) (when cfg-dir (inline-effects cfg-dir u))))))
    (let [by-path (sort-by #(:path (nth files %)) (range n))
          effects (into [] cat (seq inline))]
      {:lines (vec (for [i by-path [level text] (aget lines i)] [(:path (nth files i)) level text]))
       :orders (vec (for [u units :when (next (:idxs u))] (mapv #(:path (nth files %)) (:idxs u))))
       :inline-write (vec (filter second (vals (into {} (map (juxt first identity)) effects))))
       :inline-delete (vec (keep (fn [[_ [p c]]] (when-not c p))
                                 (into {} (map (juxt first identity)) effects)))
       :stats {:files n :analysed (reduce + (map #(count (:idxs %)) todo)) :base (boolean base)}
       :sections (delay (sections units names-of sigs base w (vec lines) (vec inline)))})))
