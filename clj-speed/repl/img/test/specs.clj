;; img/test/specs.clj: whatever img.Specs accepts, clojure.core.specs.alpha accepts. Random shapes, many of them invalid.
(require '[clojure.spec.alpha :as s])
(def check (do (macroexpand '(let [] 1)) @#'s/macroexpand-check))
(def ^java.util.Random r (java.util.Random. (Long/parseLong (or (System/getProperty "seed") "1"))))
(defn pick [& xs] (nth xs (.nextInt r (count xs))))
(defn many [f n] (vec (repeatedly (.nextInt r (inc n)) f)))
(def atoms '[a b c _ & :as x/y :k :a/k "s" 1 nil a.b])
(defn atom* [] (nth atoms (.nextInt r (count atoms))))
(defn sym [] (if (< (.nextInt r 10) 7) (pick 'a 'b 'c 'd) (atom*)))
(declare binding* form)
(defn map* [d]
  (into {} (many (fn [] (case (.nextInt r 8)
                          0 [(pick :keys :syms :strs) (if (zero? (.nextInt r 8)) (atom*) (many #(pick (sym) (sym) :q :n/q 'n/s 1) 3))]
                          1 [:as (sym)]
                          2 [:or (if (zero? (.nextInt r 8)) (atom*) (into {} (many (fn [] [(sym) 1]) 2)))]
                          3 [(pick :n/keys :n/syms :foo :clojure.core.specs.alpha/as) (many sym 2)]
                          [(binding* (dec d)) (pick :k 1 'x)]))
                 3)))
(defn binding* [d]
  (if (or (neg? d) (< (.nextInt r 10) 6))
    (sym)
    (case (.nextInt r 5)
      (0 1) (let [v (many #(binding* (dec d)) 3)]
              (cond-> v (zero? (.nextInt r 3)) (conj '& (binding* (dec d))) (zero? (.nextInt r 3)) (conj :as (sym))
                      (zero? (.nextInt r 12)) (conj (atom*))))
      (2 3) (map* d)
      (atom*))))
(defn params [] (if (zero? (.nextInt r 15)) (pick (atom*) '(a) {}) 
                  (cond-> (many #(binding* 2) 3) (zero? (.nextInt r 3)) (conj '& (binding* 2)) (zero? (.nextInt r 12)) (conj (atom*)))))
(defn body [] (many #(pick 1 'a {:pre []} "d" [1]) 2))
(defn arity [] (case (.nextInt r 12) 0 (atom*) 1 (apply vector (params) (body)) 2 () (apply list (params) (body))))
(defn bvec [] (if (zero? (.nextInt r 15)) (pick (atom*) '(a 1) {})
                (cond-> (vec (mapcat (fn [b] [b 1]) (many #(binding* 3) 2))) (zero? (.nextInt r 8)) (conj (atom*)))))
(defn fn-tail [] (if (< (.nextInt r 10) 5) (cons (params) (body)) (many arity 3)))
(defn args [op]
  (case op
    let (cons (bvec) (body))
    (if-let when-let) (cons (bvec) (body))
    fn (concat (when (zero? (.nextInt r 2)) [(sym)]) (fn-tail))
    (defn defn-) (concat (when (< (.nextInt r 20) 19) [(sym)]) (when (zero? (.nextInt r 4)) ["doc"])
                         (when (zero? (.nextInt r 4)) [{:m 1}]) (fn-tail) (when (zero? (.nextInt r 6)) [{:a 1}]))))
(def n (Long/parseLong (or (System/getProperty "n") "200000")))
(def counts (atom {}))
(dotimes [_ n]
  (let [op (pick 'let 'if-let 'when-let 'fn 'defn 'defn-)
        f (apply list (symbol "clojure.core" (name op)) (args op))
        v (ns-resolve 'clojure.core op)
        fast (img.Specs/valid v (seq f))
        real (try (check v (next f)) true (catch clojure.lang.ExceptionInfo _ false))]
    (swap! counts update [op fast real] (fnil inc 0))
    (when (and fast (not real)) (println "WRONG: accepted but invalid:" (pr-str f)) (System/exit 1))))
(assert (every? #(pos? (get @counts [% true true] 0)) '[let if-let when-let fn defn defn-]) "the shortcut is off")
(doseq [op '[let if-let when-let fn defn defn-]]
  (println op "valid" (+ (@counts [op true true] 0) (@counts [op false true] 0)) "of them recognised" (@counts [op true true] 0)
           "invalid" (@counts [op false false] 0)))
(s/def :clojure.core.specs.alpha/local-name keyword?)
(assert (not (img.Specs/valid #'let '(clojure.core/let [a 1] a))) "a redefined spec must disable the shortcut")
(println "ok")
