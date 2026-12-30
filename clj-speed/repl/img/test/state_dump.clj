;; Writes a canonical description of every loaded namespace to the file named by -Dimg.dump.
;; The same script runs in a JVM that loaded from source and in one that loaded the image; see state_check.sh.
(ns img.state-dump
  (:require [clojure.string :as str]))

(doseq [n (str/split (System/getProperty "img.dump-require" "nrepl.server,cider.nrepl") #",") :when (seq n)]
  (require (symbol n)))

(defn- norm
  "class names without generated numbers"
  [^String s]
  (-> s
      ;; a top-level form is inside an eval class when loaded from source, inside a fn class in AOT code
      (str/replace #"\$eval\d+" "")
      (str/replace #"__\d+(__auto__)?" "__N")
      (str/replace #"(\$fn__N)+(?=\$)" "")
      (str/replace #"--\d+" "--N")
      (str/replace #"(reify__N)(\$reify__N)*" "reify__N")
      (str/replace #"(Lambda)[./][^ ]*" "Lambda")))

(defn- canon
  "a printable form that does not depend on identity or on iteration order"
  [x depth]
  (cond
    (> depth 6) "..."
    (or (nil? x) (string? x) (number? x) (keyword? x) (char? x) (boolean? x)) (pr-str x)
    (symbol? x) (str (when-let [m (meta x)] (str "^" (canon m (inc depth)) " ")) (norm (str x)))
    (var? x) (str "#'" (norm (subs (str x) 2)))
    (class? x) (str "class " (norm (.getName ^Class x)))
    (instance? clojure.lang.Namespace x) (str "ns " (ns-name x))
    (map? x) (str (when (record? x) (norm (.getName (class x)))) "{"
                  (str/join ", " (sort (for [[k v] x] (str (canon k (inc depth)) " " (canon v (inc depth)))))) "}")
    (set? x) (str "#{" (str/join " " (sort (map #(canon % (inc depth)) x))) "}")
    (vector? x) (str "[" (str/join " " (map #(canon % (inc depth)) x)) "]")
    (seq? x) (str "(" (str/join " " (map #(canon % (inc depth)) (take 200 x))) ")")
    :else (str "<" (norm (.getName (class x))) ">")))

(defn- describe-var [out ^clojure.lang.Var v]
  (let [root (when (.hasRoot v) (.getRawRoot v))]
    (out "   meta" (canon (meta v) 0))
    (out "   flags dynamic" (.isDynamic v) "macro" (.isMacro v) "public" (.isPublic v) "bound" (.hasRoot v)
         "tag" (canon (.getTag v) 0) "watches" (count (.getWatches v)))
    (out "   root" (if (.hasRoot v) (if (nil? root) "nil" (norm (.getName (class root)))) "unbound"))
    (cond
      (instance? clojure.lang.MultiFn root)
      (do (out "   methods" (str/join " " (sort (map #(canon % 0) (keys (methods root))))))
          (out "   prefers" (canon (prefers root) 0)))
      ;; a protocol
      (and (map? root) (:on-interface root))
      (do (out "   impls" (str/join " " (sort (map #(canon % 0) (keys (:impls root))))))
          (out "   sigs" (canon (:sigs root) 0)))
      (or (keyword? root) (string? root) (number? root) (symbol? root) (boolean? root) (coll? root))
      (out "   value" (let [s (try (canon root 0) (catch Throwable t (str "unprintable " (class t))))]
                        (str/replace (subs s 0 (min 300 (count s))) #"(\b[a-z])\d{2,}\b" (fn [[_ c]] (str c "-gensym"))))))))

;; -Dimg.calls=true: also call every public fn and multimethod of the application namespaces, and ask every record the
;; instance? and satisfies? questions, so that compiled callers and reloaded files have to work together
(defn- shown [x]
  (-> (try (canon x 0) (catch Throwable t (str "unprintable " (.getName (class t)))))
      (str/replace #"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}" "UUID")
      (str/replace #"\d{4}-\d\d-\d\dT[\d:.]+Z" "INSTANT")
      (str/replace #"@[0-9a-f]+" "@H")
      (str/replace #"/(eval\d+|fn--\d+)(?=/)" "")    ; demunged class names in messages
      (str/replace #"--\d+" "--N")
      (str/replace #"__\d+" "__N")
      (str/replace #"\b\d{12,}\b" "TIME")))

(defn- attempt [f]
  (shown (try (let [r (f)] (if (seq? r) (doall (take 50 r)) r))
              (catch Throwable t (str "threw " (.getName (class t)) " " (ex-message t))))))

(defn- probe [^java.io.PrintWriter out]
  (let [nses (sort-by (comp str ns-name) (filter #(str/starts-with? (str (ns-name %)) (System/getProperty "img.dump-prefix" "acme.")) (all-ns)))
        vars (for [n nses, [_ v] (sort-by key (ns-interns n))] v)
        protocols (filter #(let [r (and (.hasRoot ^clojure.lang.Var %) @%)] (and (map? r) (:on-interface r))) vars)
        args [[1] [{:id 1 :kind :a :amount 2 :x 3}] [[{:kind :a} {:kind :b :amount 1} {:kind :a :amount 4}]] [:a] [{:mode :slow} {:x 1}]]]
    (doseq [^clojure.lang.Var v vars
            :let [f (and (.hasRoot v) @v)]
            :when (and (or (fn? f) (instance? clojure.lang.MultiFn f)) (not (:macro (meta v))))]
      (let [r (binding [*out* (java.io.StringWriter.)] (str/join " | " (for [a args] (attempt #(apply f a)))))]
        (.println out (str "call " (norm (subs (str v) 2)) " " r))))
    (doseq [^clojure.lang.Var v vars
            :when (and (str/starts-with? (name (.sym v)) "map->") (.hasRoot v))]
      (let [x (try (@v {:id 1}) (catch Throwable t nil))]
        (.println out (str "record " (norm (subs (str v) 2)) " " (shown x)
                           " satisfies " (str/join " " (for [p protocols :when (satisfies? @p x)] (subs (str p) 2)))
                           " classes " (str/join " " (sort (for [n nses, [_ c] (ns-imports n)
                                                                  :when (and (str/starts-with? (.getName ^Class c) "acme.") (instance? c x))]
                                                              (str (ns-name n) ":" (.getName ^Class c)))))))
        (binding [*out* (java.io.StringWriter.)]
          (doseq [p protocols :when (satisfies? @p x), [_ {m :name a :arglists}] (sort-by key (:sigs @p))]
            (let [mv (ns-resolve (.ns ^clojure.lang.Var p) m)]
              (.println out (str " method " (subs (str mv) 2) " " (attempt #(apply @mv x (repeat (dec (count (first a))) 1))))))))))))

(with-open [w (java.io.PrintWriter. (java.io.FileWriter. (System/getProperty "img.dump")))]
  (let [out (fn [& xs] (.println w (str/join " " xs)))
        self (the-ns 'img.state-dump)]
    (out "loaded-libs" (str/join " " (remove #{'img.state-dump} @@#'clojure.core/*loaded-libs*)))
    (doseq [n (sort-by (comp str ns-name) (remove #{self} (all-ns)))]
      (out "ns" (ns-name n) "meta" (canon (meta n) 0))
      (doseq [[a t] (sort-by (comp str key) (ns-aliases n))]
        (out " alias" a (ns-name t)))
      (doseq [[s o] (sort-by (comp str key) (ns-map n))]
        (cond
          ;; proxy interns a var at macroexpansion time: absent after any AOT compilation, stock included
          (str/starts-with? (str s) (str (namespace-munge n) ".proxy$")) nil
          (class? o) (out " import" s (norm (.getName ^Class o)))
          (and (var? o) (= n (.ns ^clojure.lang.Var o)) (= s (.sym ^clojure.lang.Var o)))
          (do (out " intern" (norm (str s))) (describe-var out o))
          :else (out " refer" s (canon o 0))))))
    (when (= "true" (System/getProperty "img.calls")) (probe w)))
(shutdown-agents)
(System/exit 0)
