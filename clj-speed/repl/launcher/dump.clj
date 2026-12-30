(let [rt (java.lang.management.ManagementFactory/getRuntimeMXBean)
      norm (fn [s] (clojure.string/replace (str s) #"form-init[0-9-]+\.clj" "form-initN.clj"))]
  (doseq [l (concat
             (for [e (clojure.string/split (System/getProperty "java.class.path") #":")] (str "cp " e))
             (for [a (.getInputArguments rt)] (str "jvmarg " a))
             (for [[k v] (sort (into {} (System/getProperties))) :when (not= k "java.class.path")] (str "prop " k "=" (pr-str v)))
             (for [[k v] (sort (into {} (System/getenv)))] (str "env " k "=" (pr-str v)))
             (for [n (sort (loaded-libs))] (str "lib " n))
             [(str "cmd " (norm (System/getProperty "sun.java.command")))
              (str "ns " *ns*)
              (str "vars " (pr-str [*warn-on-reflection* *print-length* *unchecked-math* *assert* *print-meta* *print-dup* *math-context* *print-level*]))
              (str "cwd " (.getCanonicalPath (java.io.File. ".")))
              (str "portfile " (.exists (java.io.File. ".nrepl-port")))
              (str "from-init " (some-> (resolve 'app.core/from-init) deref))
              (str "java " (app.core/hi))
              (str "exe " (.orElse (.command (.info (java.lang.ProcessHandle/current))) "?"))
              (str "stdin-available " (.available System/in))])]
    (println l)))
