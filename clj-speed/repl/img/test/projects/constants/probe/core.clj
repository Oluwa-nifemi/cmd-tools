;; Forms whose meaning depends on how constants, metadata, identity, order and class names are made. (run) prints one line per
;; observation; stock Clojure from source is the reference. Nothing printed may depend on addresses or generated numbers.
(ns probe.core
  (:require [clojure.string :as str])
  (:import (clojure.lang Reflector)))

(defn line [& xs] (println (str/join " " (map pr-str xs))))
(defn gennum [s] (str/replace (str s) #"(__|\$fn__|reify__|eval)\d+" "$1N"))
(defmacro p [& forms] `(do ~@(for [f forms] `(line (quote ~f) (try ~f (catch Throwable t# [:threw (class t#) (ex-message t#)]))))))

(defrecord R [a b])
(deftype T [x])
(defprotocol P (pm [_]))
(def ^:const K "konst")
(def ^:const KV [1 "two" :three])

;; ---- identity of strings and names inside constants
(defn s1 [] "abc")
(defn s2 [] ["abc" 'abc 'ns.q/abc :ns.q/abc {"abc" 'abc} #{"abc"} '("abc" abc) [["abc" ['abc]]]])
(defn identity-probes []
  (let [[s y q k m st l n] (s2)]
    (p (identical? (s1) "abc")
       (identical? s (s1))
       (identical? (name y) "abc")
       (identical? (name q) "abc")
       (identical? (namespace q) "ns.q")
       (identical? (name k) "abc")
       (identical? (namespace k) "ns.q")
       (identical? (key (first m)) "abc")
       (identical? (name (val (first m))) "abc")
       (identical? (first st) "abc")
       (identical? (first l) "abc")
       (identical? (name (second l)) "abc")
       (identical? (ffirst n) "abc")
       (identical? (name (first (second (first n)))) "abc")
       (identical? K "konst")
       (identical? (second KV) "two")
       (identical? (s2) (s2))
       (identical? y y)
       (identical? 'abc 'abc)
       (= (hash y) (hash (symbol "abc"))))))

;; ---- numbers, chars, regex, tagged literals
(defn nums [] [1 127 128 -0.0 0.0 1.5 1.50M 1M 100N 2/4 ##Inf ##-Inf \a \u0000 \uffff Long/MIN_VALUE (float 1.5) 1e400M])
(defn rx [] #"a+b")
(defn tagged [] [#inst "2020-01-01T00:00:00.123-00:00" #uuid "00000000-0000-0000-0000-000000000001"])
(defn number-probes []
  (p (nums)
     (map class (nums))
     (map hash (nums))
     (= (nth (nums) 3) 0.0)
     (Double/doubleToRawLongBits (nth (nums) 3))
     (.scale ^BigDecimal (nth (nums) 6))
     (identical? (nth (nums) 1) (nth (nums) 1))
     (identical? (nth (nums) 2) (nth (nums) 2))
     (identical? (nth (nums) 5) (nth (nums) 5))
     (contains? #{##NaN} ##NaN)
     (identical? (rx) (rx))
     (str (rx))
     (tagged)
     (map class (tagged))
     (identical? (first (tagged)) (first (tagged)))))

;; ---- types and order of collection constants
(defn colls [] {:vec [1 2 3] :list '(1 2 3) :empty-list '() :empty-vec [] :empty-map {} :empty-set #{}
                :small {:z 1 :a 2 :m 3} :big {:k01 1 :k02 2 :k03 3 :k04 4 :k05 5 :k06 6 :k07 7 :k08 8 :k09 9 :k10 10}
                :set #{:z :a :m "s" 'y 1 2.0 \c} :strmap {"b" 1 "a" 2 "c" 3 "d" 4 "e" 5 "f" 6 "g" 7 "h" 8 "i" 9}
                :symset #{'a 'b 'c 'd 'e 'f 'g 'h 'i 'j} :nested {[1 2] #{{:a '(b)}}}})
(defn computed [] (let [x 1] {(str "b") x :a (inc x) 'c [x] :d x :e x :f x :g x :h x :i x}))
(defn computed-small [] (let [x 1] {:b x :a (inc x) :c [x]}))
(defn order-probes []
  (doseq [[k v] (sort-by key (colls))]
    (line k (class v) (pr-str v) (hash v)))
  (p (computed) (class (computed)) (computed-small) (class (computed-small))
     (identical? (:vec (colls)) (:vec (colls)))
     (identical? (:big (colls)) (:big (colls)))
     (class (quote (a . b)))
     (class (first (quote ((a b)))))))

;; ---- metadata on constants
(defn metas [] [(meta ^:a [1]) (meta ^{:k "v" :n 'sym} {}) (meta ^:s #{1}) (meta (quote (a b))) (meta (quote ^:q sym))
                (meta (first (quote [(c d)]))) (meta [1]) (meta (quote [^String x])) (meta ^{:line 7} [2])
                (meta (first (quote [^{:tag long} y]))) (meta (second (quote (f (g h))))) (meta (with-meta [] {:w 1}))])
(defn ^String hinted [^long x ^"[B" y] (str x))
(defn ^{:doc "d" :custom [1 "abc" 'sym]} documented ([a] a) ([a & more] more))
(def ^{:m (str "comp" "uted")} dm 1)
(defn meta-probes []
  (doseq [m (metas)] (line :meta (some-> m (->> (into (sorted-map))))))
  (doseq [v [#'hinted #'documented #'dm #'K #'KV #'s1 #'->R #'map->R #'pm #'P]]
    (let [m (dissoc (meta v) :ns :protocol)]
      (line v (map (fn [[k x]] [k (if (or (class? x) (fn? x)) (str (class x)) (pr-str x)
                                      )]) (sort-by (comp str key) m))
            (map meta (:arglists m)) (map #(map meta %) (:arglists m)))))
  (p (identical? (name (first (:custom (meta #'documented)))) "abc")))

;; ---- records, types, classes and their names
(defn mk [] [(R. 1 2) #probe.core.R{:a "abc" :b #{1}} (T. 1)])
(defn anon [] (reify P (pm [_] :r)))
(defn closures [] [(fn []) (fn named []) (fn named [])])
(defn class-probes []
  (let [[r lit t] (mk)]
    (p r lit (class r) (class lit) (class t) (= (class r) (class lit)) (instance? R lit) (identical? (:a lit) "abc") (hash r)
       (gennum (.getName (class (anon))))
       (= (class (anon)) (class (anon)))
       (map #(gennum (.getName (class %))) (closures))
       (count (distinct (map class (closures))))
       (= (class (first (closures))) (class (first (closures))))
       (gennum (.getName (class s1)))
       (.getName (class (fn ? [])))
       (pm (anon))
       (satisfies? P (anon))
       (sort (map #(.getSimpleName ^Class %) (supers R))))))

;; ---- case, loops, big constants, errors
(defn cs [x] (case x "abc" 1 abc 2 :abc 3 ns.q/abc 4 [1 2] 5 {:a 1} 6 \a 7 7 8 100000 9 (p q) 10 #{1} 11 :none))
(def huge (vec (range 3000)))
(defn hugef [] ["s000" "s001" "s002" "s003" "s004" "s005" "s006" "s007" "s008" "s009" {:a {:b {:c {:d {:e [1 2 3]}}}}}])
(defn thrower [] (throw (ex-info "boom" {:a "abc"})))
(defn frame [t] (let [^StackTraceElement e (first (filter #(str/starts-with? (.getClassName ^StackTraceElement %) "probe.core$thrower") (.getStackTrace ^Throwable t)))]
                  [(.getFileName e) (.getLineNumber e)]))
(defn misc-probes []
  (p (map cs ["abc" (str "ab" "c") 'abc :abc 'ns.q/abc [1 2] {:a 1} \a 7 100000 'p 'q #{1} 'zz])
     (reduce + huge)
     (hugef)
     (frame (try (thrower) (catch Exception e e)))
     (identical? (:a (ex-data (try (thrower) (catch Exception e e)))) "abc")
     (letfn [(a [n] (if (zero? n) "abc" (b (dec n)))) (b [n] (a n))] (identical? (a 5) "abc"))
     (binding [*unchecked-math* true] (str *unchecked-math*))))

;; ---- the same from two threads, after the start: fns that are built late
(defn late1 [] ["late" 'late {:late "late"}])
(defn late2 [] (let [[s y m] (late1)] [(identical? s "late") (identical? (name y) "late") (identical? (:late m) s)]))

(defn run []
  (identity-probes) (number-probes) (order-probes) (meta-probes) (class-probes) (misc-probes)
  (let [fs (doall (repeatedly 8 #(future (late2))))] (p (distinct (map deref fs)))))

;; ---- values made while the unit loads (not inside fns)
(def top-s "abc")
(def top-v ["abc" 'abc :k {"abc" 1}])
(def top-meta (meta (quote (a b))))
(defn top-probes []
  (p (identical? top-s "abc") (identical? (first top-v) "abc") (identical? (name (second top-v)) "abc")
     (identical? (first top-v) top-s) top-meta (meta #'top-v)))
