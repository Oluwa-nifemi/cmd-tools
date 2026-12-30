;; Writes a canonical description of the whole loaded state to the file named by (System/getProperty "img.dump") or
;; the var img.state-dump/*out-file*. The same script runs in a JVM that loaded from source and in one started from the
;; image; see state_compare.sh. One record per line: KEY <tab> SHA of the full value <tab> start of the value.
;; -Dimg.dump.full=FILE: keys (one per line) whose full value is written to <dump>.full
(ns img.state-dump
  (:require [clojure.string :as str]))

(def ^:const budget 1000000)    ; nodes per value
(def ^:const max-depth 90)

(def ^:dynamic *seen* nil)      ; IdentityHashMap: objects on the current path
(def ^:dynamic *left* nil)      ; long-array: nodes left

(defn norm
  "text without generated numbers"
  [^String s]
  (-> s
      ;; a top-level form is inside an eval class when loaded from source, inside a fn class in AOT code
      (str/replace #"\$eval\d+" "")
      (str/replace #"__\d+(__auto__)?" "__N")
      ;; whether a fn class has a number depends on how its form was compiled
      (str/replace #"__N(?=$|[\s($])" "")
      (str/replace #"(\$fn__N)+(?=\$)" "")
      (str/replace #"--\d+" "--N")
      (str/replace #"\b(G__|p\d+__|eval)\d+" "$1N")
      (str/replace #"(reify__N)(\$reify__N)*" "reify__N")
      (str/replace #"(\$\$Lambda)[./$][0-9a-fx./]+" "$1")
      (str/replace #"@[0-9a-f]{5,}\b" "@H")))

(declare canon)

(defn- current-class? [^Class c]
  (let [n (.getName c)]
    (or (nil? (.getClassLoader c)) (.isArray c) (.isHidden c) (str/includes? n "$")
        (try (identical? c (Class/forName n false (.getContextClassLoader (Thread/currentThread))))
             (catch ClassNotFoundException _ true)))))

(defn- cname [^Class c]
  (str (when-not (current-class? c) "STALE-CLASS:") (norm (.getName c))))

(def skip-fields #{"__methodImplCache" "__meta" "_meta" "_hash" "_hasheq" "__hash" "__hasheq" "hash" "hashCode" "hasheq" "_str"})

(defn- fields
  "instance fields of the object's class and its superclasses, up to the classes of clojure.lang for fns"
  [x]
  (loop [^Class c (class x) acc []]
    (if (or (nil? c) (nil? (.getClassLoader c))
            (contains? #{"clojure.lang.AFunction" "clojure.lang.RestFn" "clojure.lang.AFn"} (.getName c)))
      (sort-by first acc)
      (recur (.getSuperclass c)
             (into acc (for [^java.lang.reflect.Field f (.getDeclaredFields c)
                             :when (not (java.lang.reflect.Modifier/isStatic (.getModifiers f)))
                             :when (not (skip-fields (.getName f)))
                             :when (not (str/starts-with? (.getName f) "__cached"))]
                         [(norm (.getName f))
                          (try (.setAccessible f true) (.get f x)
                               (catch Throwable t (symbol "inaccessible")))]))))))

(defn- coll-items [xs d] (str/join " " (map #(canon % d) xs)))
(defn- sorted-items [xs d] (str/join " " (sort (map #(canon % d) xs))))
(defn- entries [m d] (map (fn [e] (str (canon (key e) d) " " (canon (val e) d))) m))

(defn- metas [x d] (when-let [m (meta x)] (str "^" (canon m d) " ")))

(defn- canon* [x d]
  (cond
    (string? x) (-> (pr-str x)        ; ids that a project makes up while loading (examples in api descriptions)
                    (str/replace #"\b[0-9a-f]{24}\b" "ID")
                    (str/replace #"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}" "UUID"))
    (keyword? x) (str/replace (str x) #"\bG__\d+" "G__N")     ; a gensym made while loading
    (number? x) (str (.getSimpleName (class x)) ":" x)
    (or (char? x) (boolean? x)) (pr-str x)
    (symbol? x) (str (metas x d) (norm (str x)))
    (var? x) (let [^clojure.lang.Var v x]
               (str "#'" (if (.ns v)
                           (str (when-not (identical? v (get (ns-map (.ns v)) (.sym v))) "DETACHED:")
                                (norm (str (ns-name (.ns v)) "/" (.sym v))))
                           (str "anonymous " (canon (when (.isBound v) @v) d)))))
    (class? x) (str "class " (cname x))
    (instance? clojure.lang.Namespace x) (str "ns " (ns-name x))
    (instance? java.util.regex.Pattern x) (str "#\"" x "\" " (.flags ^java.util.regex.Pattern x))
    (record? x) (str (metas x d) "#" (cname (class x)) "{" (sorted-items (map vec x) d) "}")
    (instance? clojure.lang.PersistentArrayMap x) (str (metas x d) "{" (str/join ", " (entries x d)) "}")
    (instance? clojure.lang.PersistentTreeMap x) (str (metas x d) "sorted{" (str/join ", " (entries x d)) "}")
    (instance? clojure.lang.IPersistentMap x) (str (metas x d) (.getSimpleName (class x)) "{" (str/join ", " (sort (entries x d))) "}")
    (instance? clojure.lang.PersistentTreeSet x) (str (metas x d) "sorted#{" (coll-items x d) "}")
    (instance? clojure.lang.IPersistentSet x) (str (metas x d) "#{" (sorted-items x d) "}")
    (vector? x) (str (metas x d) "[" (coll-items x d) "]")
    (instance? clojure.lang.PersistentQueue x) (str "queue(" (coll-items x d) ")")
    (and (instance? clojure.lang.IPending x) (instance? clojure.lang.ISeq x) (not (realized? x))) "(unrealized-seq)"
    (seq? x) (str (metas x d) "(" (coll-items (take 20000 x) d) ")")
    (instance? clojure.lang.Delay x) (if (realized? x) (str "delay " (canon (try @x (catch Throwable t (str "threw " (class t)))) d))
                                        (str "delay unrealized " (canon (vec (fields x)) d)))
    (instance? clojure.lang.MultiFn x) (str "multifn " (.getSimpleName (class x)) " " (canon (vec (fields x)) d))
    (instance? clojure.lang.IRef x)
    (str (cname (class x)) (metas x d) " watches " (sorted-items (keys (.getWatches ^clojure.lang.IRef x)) d)
         " validator " (canon (.getValidator ^clojure.lang.IRef x) d) " value " (canon (deref x) d))
    (instance? clojure.lang.Volatile x) (str "volatile " (canon (deref x) d))
    (instance? java.lang.ref.Reference x) (str "ref " (canon (.get ^java.lang.ref.Reference x) d))
    (instance? java.lang.ThreadLocal x) (cname (class x))
    (instance? Thread x) (str "thread " (norm (.getName ^Thread x)))
    (instance? ClassLoader x) (str "loader " (cname (class x)))
    (fn? x) (str "fn " (cname (class x)) (metas x d) "(" (str/join " " (for [[n v] (fields x)] (str n "=" (canon v d)))) ")")
    (instance? java.util.concurrent.atomic.AtomicReference x) (str "AtomicReference " (canon (.get ^java.util.concurrent.atomic.AtomicReference x) d))
    (.isArray (class x)) (let [n (java.lang.reflect.Array/getLength x)]
                           (str (.getSimpleName (class x)) " " n " ["
                                (if (.isPrimitive (.getComponentType (class x)))
                                  (str/join " " (for [i (range (min n 100000))] (java.lang.reflect.Array/get x i)))
                                  (coll-items (seq x) d)) "]"))
    (instance? java.util.LinkedHashMap x) (str (cname (class x)) "{" (str/join ", " (entries x d)) "}")
    (instance? java.util.Map x) (str (cname (class x)) "{" (str/join ", " (sort (entries x d))) "}")
    (instance? java.util.Set x) (str (cname (class x)) "#{" (sorted-items x d) "}")
    (instance? java.util.Collection x) (str (cname (class x)) "[" (coll-items x d) "]")
    :else
    (let [c (class x) n (.getName c)]
      (cond
        (re-find #"^(java\.(time|io\.File|net\.UR|nio\.charset|util\.(Locale|UUID|Currency))|sun\.nio\.cs|sun\.util\.calendar)" n)
        (str (cname c) " " (norm (str x)))
        (nil? (.getClassLoader c)) (str "<" (cname c) ">")
        (re-find #"(?i)classloader|logger" n) (str "<" (cname c) ">")
        :else (str "obj " (cname c) "(" (str/join " " (for [[f v] (fields x)] (str f "=" (canon v d)))) ")")))))

(defn canon
  "a printable form of the whole value that does not depend on identity or on the order of hashed collections"
  [x d]
  (cond
    (nil? x) "nil"
    (boolean? x) (str x)
    :else
    (let [^longs left *left* ^java.util.IdentityHashMap seen *seen*]
      (cond
        (neg? (aset left 0 (dec (aget left 0)))) "<budget>"
        (> d max-depth) "<deep>"
        (.containsKey seen x) "<cycle>"
        :else (do (.put seen x true)
                  (try (canon* x (inc d))
                       (catch StackOverflowError _ "<overflow>")
                       (catch Throwable t (str "<unprintable " (.getName (class t)) ">"))
                       (finally (.remove seen x))))))))

(defn full [x] (binding [*seen* (java.util.IdentityHashMap.) *left* (long-array [budget])] (canon x 0)))

(defn sha [^String s]
  (subs (.formatHex (java.util.HexFormat/of) (.digest (java.security.MessageDigest/getInstance "SHA-256") (.getBytes s "UTF-8"))) 0 16))

(def ^:dynamic *w* nil)
(def ^:dynamic *wanted* #{})
(def ^:dynamic *full* nil)

(defn- clip [^String s] (let [s (str/replace s #"[\t\r\n]" " ")] (subs s 0 (min 160 (count s)))))

(defn line
  "one record"
  [k ^String s]
  (let [k (str/replace (str k) #"[\t\r\n]" " ")]
    (.println ^java.io.PrintWriter *w* (str k "\t" (sha s) (when (re-find #"<budget>|<deep>|<overflow>" s) "!cut") "\t" (clip s)))
    (when (*wanted* k) (.println ^java.io.PrintWriter *full* (str k "\t" (str/replace s #"[\t\r\n]" " "))))))

(defn value [k x] (line k (try (full x) (catch Throwable t (str "<failed " (.getName (class t)) ">")))))

(defn- class-shape [^Class c]
  (str (cname c) " mods " (.getModifiers c) " super " (some-> (.getSuperclass c) cname)
       " ifaces " (sort (map cname (.getInterfaces c)))
       " fields " (sort (for [^java.lang.reflect.Field f (.getDeclaredFields c)
                              :when (not (java.lang.reflect.Modifier/isPrivate (.getModifiers f)))
                              :when (not (re-find #"^(const__|__)" (.getName f)))]
                          (str (.getModifiers f) " " (.getName (.getType f)) " " (.getName f))))
       " methods " (sort (for [^java.lang.reflect.Method m (.getDeclaredMethods c)]
                           (norm (str (.getModifiers m) " " (.getName (.getReturnType m)) " " (.getName m)
                                      (pr-str (map #(.getName ^Class %) (.getParameterTypes m)))))))))

(defn- generated-type? [^Class c]
  (and (.getClassLoader c)
       (or (.isAssignableFrom clojure.lang.IType c) (.isAssignableFrom clojure.lang.IRecord c)
           ;; definterface, defprotocol, gen-class, gen-interface
           (contains? #{"clojure.lang.DynamicClassLoader" "img.Overlay"} (.getName (class (.getClassLoader c))))
           (str/ends-with? (str (some-> c .getProtectionDomain .getCodeSource .getLocation)) "/image.jar"))))

(defn- describe-var [k ^clojure.lang.Var v]
  (let [root (when (.hasRoot v) (.getRawRoot v))]
    (value (str k " meta") (meta v))
    (line (str k " flags") (str "dynamic " (.isDynamic v) " macro " (.isMacro v) " public " (.isPublic v) " bound " (.hasRoot v)
                                " tag " (full (.getTag v)) " watches " (full (keys (.getWatches v)))
                                " validator " (full (.getValidator v))))
    (value (str k " root") (if (.hasRoot v) root (symbol "unbound")))
    (when (and (map? root) (:on-interface root))       ; a protocol
      (value (str k " protocol-impls") (:impls root))
      (value (str k " protocol-extenders") (set (extenders root)))
      (value (str k " protocol-sigs") (:sigs root)))
    (when (instance? clojure.lang.MultiFn root)
      (let [^clojure.lang.MultiFn m root]
        (value (str k " mm-dispatch") (.dispatchFn m))
        (value (str k " mm-default") (.defaultDispatchVal m))
        (doseq [[d f] (.getMethodTable m)] (value (str k " mm-method " (full d)) f))
        (value (str k " mm-methods") (set (keys (.getMethodTable m))))
        (value (str k " mm-prefers") (prefers m))))))

(defn- attach-agent! []
  (when-let [jar (System/getProperty "img.dump.agent")]
    (try (let [vm (Class/forName "com.sun.tools.attach.VirtualMachine")
               m (fn [n types] (.getMethod vm n (into-array Class types)))
               v (.invoke ^java.lang.reflect.Method (m "attach" [String]) nil (object-array [(str (.pid (java.lang.ProcessHandle/current)))]))]
           (.invoke ^java.lang.reflect.Method (m "loadAgent" [String]) v (object-array [jar]))
           (.invoke ^java.lang.reflect.Method (m "detach" []) v (object-array 0)))
         (catch Throwable t (println "no agent:" (str t))))))

(defn- static-field [^String cls ^String f]
  (try (let [fld (.getDeclaredField (Class/forName cls) f)] (.setAccessible fld true) (.get fld nil))
       (catch Throwable t (str "unavailable " (.getName (class t))))))

(defn- threads []
  (sort (for [^Thread t (keys (Thread/getAllStackTraces))]
          (str (str/replace (.getName t) #"\d+" "N") " daemon " (.isDaemon t) " prio " (.getPriority t)
               " group " (some-> (.getThreadGroup t) .getName)))))

(defn- globals []
  (value "G loaded-libs" (vec (remove #{'img.state-dump} @@#'clojure.core/*loaded-libs*)))
  (let [h @#'clojure.core/global-hierarchy]
    (doseq [rel [:parents :ancestors :descendants], [k v] (rel h)]
      (value (str "G hierarchy " (name rel) " " (full k)) v)))
  (when-let [reg (some-> (find-ns 'clojure.spec.alpha) (ns-resolve 'registry))]
    (let [form @(ns-resolve (find-ns 'clojure.spec.alpha) 'form)]
      (doseq [[k f] (sort (for [[k s] (@reg)] [(full k) (full (try (form s) (catch Throwable t s)))]))]
        (line (str "G spec " k) f))))
  (value "G data-readers" *data-readers*)
  (value "G data-readers-root" (.getRawRoot #'*data-readers*))
  (value "G default-data-reader-fn" (.getRawRoot #'*default-data-reader-fn*))
  (doseq [[k v] (System/getProperties)]
    (line (str "P " k) (norm (str v))))
  (doseq [[i ^java.security.Provider p] (map-indexed vector (java.security.Security/getProviders))]
    (line (str "G provider " i) (str (.getName p) " " (.getVersionStr p) " " (cname (class p)) " services " (count (.getServices p)))))
  (doseq [[t n] (frequencies (threads))] (line (str "T " t) (str n)))
  (attach-agent!)
  (let [hooks (static-field "java.lang.ApplicationShutdownHooks" "hooks")]
    (value "G shutdown-hooks"
           (if (instance? java.util.Map hooks)
             (sort (for [^Thread t (keys hooks)]
                     (str (norm (.getName (class t))) " " (str/replace (.getName t) #"\d+" "N") " "
                          (norm (str (some-> (try (let [f (.getDeclaredField Thread "holder")] (.setAccessible f true)
                                                    (let [h (.get f t) g (.getDeclaredField (class h) "task")] (.setAccessible g true) (.get g h)))
                                                  (catch Throwable _ nil))
                                             class .getName))))))
             hooks)))
  (value "G uncaught-handler" (Thread/getDefaultUncaughtExceptionHandler))
  (value "G locale" (str (java.util.Locale/getDefault)))
  (value "G timezone" (.getID (java.util.TimeZone/getDefault)))
  (value "G charset" (str (java.nio.charset.Charset/defaultCharset)))
  (value "G ssl-context" (try (cname (class (javax.net.ssl.SSLContext/getDefault))) (catch Throwable t (str t))))
  (value "G hostname-verifier" (cname (class (javax.net.ssl.HttpsURLConnection/getDefaultHostnameVerifier))))
  (value "G socket-factory" (cname (class (javax.net.ssl.HttpsURLConnection/getDefaultSSLSocketFactory))))
  (value "G cookie-handler" (some-> (java.net.CookieHandler/getDefault) class cname))
  (value "G proxy-selector" (some-> (java.net.ProxySelector/getDefault) class cname))
  (value "G response-cache" (some-> (java.net.ResponseCache/getDefault) class cname))
  (value "G url-factory" (static-field "java.net.URL" "factory"))
  (value "G jdbc-drivers" (vec (for [d (enumeration-seq (java.sql.DriverManager/getDrivers))] (cname (class d)))))
  (let [lm (java.util.logging.LogManager/getLogManager)]
    (doseq [^String n (enumeration-seq (.getLoggerNames lm))
            :let [l (.getLogger lm n)] :when l]
      (line (str "L jul " n) (str (.getLevel l) " " (pr-str (map #(str (cname (class %)) " " (.getLevel ^java.util.logging.Handler %)) (.getHandlers l)))
                                  " parent " (.getUseParentHandlers l)))))
  (try (let [f (clojure.lang.RT/classForName "org.slf4j.LoggerFactory")
             factory (clojure.lang.Reflector/invokeStaticMethod ^Class f "getILoggerFactory" (object-array 0))]
         (line "L slf4j-factory" (cname (class factory)))
         (when (= "ch.qos.logback.classic.LoggerContext" (.getName (class factory)))
           (doseq [l (clojure.lang.Reflector/invokeInstanceMethod factory "getLoggerList" (object-array 0))]
             (let [call (fn [m] (clojure.lang.Reflector/invokeInstanceMethod l m (object-array 0)))]
               (line (str "L logback " (call "getName"))
                     (str (call "getLevel") " " (call "isAdditive") " "
                          (pr-str (map #(str (cname (class %))) (iterator-seq (call "iteratorForAppenders"))))))))))
       (catch Throwable t (line "L slf4j" (str (class t))))))

(defn- dump-namespaces []
  (let [self (the-ns 'img.state-dump)
        roots (java.util.IdentityHashMap.)]
    (doseq [n (sort-by (comp str ns-name) (remove #{self} (all-ns)))]
      (let [nn (str (ns-name n))]
        (value (str "N " nn " meta") (meta n))
        (value (str "N " nn " aliases") (into (sorted-map) (for [[a t] (ns-aliases n)] [a (ns-name t)])))
        (doseq [[s o] (sort-by (comp str key) (ns-map n))]
          (cond
            ;; proxy interns a var at macroexpansion time: absent after any AOT compilation, stock included
            (str/includes? (str s) ".proxy$") nil
            (class? o) (let [k (str "I " nn " " s)]
                         (line k (cname o))
                         (when (generated-type? o) (value (str "C " (.getName ^Class o)) (symbol (class-shape o)))))
            (and (var? o) (= n (.ns ^clojure.lang.Var o)) (= s (.sym ^clojure.lang.Var o)))
            (let [k (str "V " nn "/" (norm (str s))) ^clojure.lang.Var v o]
              (describe-var k v)
              ;; two vars that hold one object
              (let [r (when (.hasRoot v) (.getRawRoot v))]
                (when (and r (not (or (keyword? r) (string? r) (number? r) (boolean? r) (symbol? r)
                                      (and (instance? clojure.lang.IPersistentCollection r) (empty? r)))))
                  (if-let [first-k (.get roots r)]
                    (line (str k " same-object-as") first-k)
                    (.put roots r k)))))
            :else (value (str "R " nn " " (norm (str s))) o)))))))

(defn dump [^String file]
  (let [wf (System/getProperty "img.dump.full")]
    (with-open [w (java.io.PrintWriter. file "UTF-8")
                fw (java.io.PrintWriter. (str file ".full") "UTF-8")]
      (binding [*w* w *full* fw
                *wanted* (if wf (set (str/split-lines (slurp wf))) #{})
                *print-length* nil *print-level* nil *print-meta* false *print-namespace-maps* false]
        ;; threads, hooks, properties first: the walk itself must not show up in them
        (globals)
        (dump-namespaces)))
    :done))

(when-let [f (System/getProperty "img.dump")] (dump f))
