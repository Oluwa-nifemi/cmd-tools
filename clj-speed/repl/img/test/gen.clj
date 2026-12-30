;; gen.clj DIR SEED STEP: writes the random project of SEED after STEP random edits (step 0 = initial) into DIR/src
(def args *command-line-args*)
(def dir (nth args 0))
(def seed (Long/parseLong (nth args 1)))
(def step (Long/parseLong (nth args 2)))
(require '[clojure.java.io :as io] '[clojure.string :as str])

(defn rnd [^java.util.Random r n] (.nextInt r (int n)))
(defn chance [r p] (< (rnd r 100) p))

(defn new-ns [r i alive]
  {:id i :name (str "n" i)
   :deps (vec (filter (fn [_] (chance r 40)) alive))
   :v {:const (rnd r 1000) :fn (rnd r 1000) :helper (rnd r 1000) :macro (rnd r 1000) :inline (rnd r 1000) :proto (rnd r 1000) :part (rnd r 1000)}
   :fields 1 :part? (chance r 30) :dir "src"})

(defn initial [r]
  (reduce (fn [m i] (assoc m i (new-ns r i (keys m)))) (sorted-map) (range (+ 4 (rnd r 4)))))

(defn edit [r m]
  (let [ids (vec (keys m)) i (nth ids (rnd r (count ids))) k (rnd r 14)]
    (case (int k)
      (0 1 2 3 4 5 6) (assoc-in m [i :v ([:const :fn :helper :macro :inline :proto :part] k)] (+ 1000 (rnd r 100000)))
      7 (update-in m [i :fields] inc)
      8 (update-in m [i :part?] not)
      9 (if (< (count ids) 3) m
          ;; delete, and remove the references
          (into (sorted-map) (for [[j n] (dissoc m i)] [j (update n :deps (fn [d] (vec (remove #{i} d))))])))
      10 (assoc-in m [i :name] (str "r" i "x" (rnd r 1000)))                              ; rename, references follow
      11 (let [j (inc (apply max ids)) n (new-ns r j (filter #(< % i) ids))]                ; new namespace that i depends on
           (-> m (assoc j (assoc n :deps (vec (filter #(< % i) (:deps n))))) (update-in [i :deps] conj j)))
      12 (assoc-in m [i :dir] (if (= "src" (:dir (m i))) "dev" "src"))                    ; move to another source directory
      13 (update-in m [i :deps] (fn [d] (if (seq d) (vec (rest d)) d))))))

(def r (java.util.Random. seed))
(def model (nth (iterate (partial edit r) (initial r)) step))

;; records of different namespaces share a simple name, so refer to them by full name
(defn ns-text [{:keys [name deps v fields part?]}]
  (let [ds (map (fn [j] [(str "d" j) (:name (model j)) (:fields (model j))]) deps)
        each (fn [f] (str/join " " (map (fn [[a n c]] (f a n c)) ds)))
        fs (fn [n] (str/join " " (map #(str "f" %) (range n))))]
    (str "(ns r." name (when (seq ds) (str "\n  (:require " (each (fn [a n _] (str "[r." n " :as " a "]"))) ")")) ")\n"
         "(def ^:const K (hash [" (:const v) " " (each (fn [a _ _] (str a "/K"))) "]))\n"
         "(defn h [] (hash [" (:helper v) " " (each (fn [a _ _] (str "(" a "/h)"))) "]))\n"
         "(defmacro m [] (hash [" (:macro v) " (h) " (each (fn [a _ _] (str "(" a "/h)"))) "]))\n"
         "(definline inl [x] `(hash [~x " (:inline v) "]))\n"
         "(defprotocol P (pm [x]))\n"
         "(defrecord Rec [" (fs fields) "] P (pm [_] [" (:proto v) " f0]))\n"
         "(defn mk [] (->Rec " (str/join " " (range fields)) "))\n"
         (when part? (str "(load \"" name "_part\")\n"))
         "(defn f [x] (hash [" (:fn v) " x " (each (fn [a _ _] (str "(" a "/f x)"))) "]))\n"
         "(extend-protocol P Long (pm [x] [:long " (:proto v) " x]))\n"
         "(defn g [] [K (m) (inl 1) " (if part? "(part-m)" ":nopart") " "
         (each (fn [a n c] (str "[" a "/K (" a "/m) (" a "/inl 2) (" a "/f 3) (" a "/pm (" a "/mk)) (" a "/pm 4) (pr-str (" a "/mk)) "
                                "(instance? r." n ".Rec (" a "/mk)) (pr-str (r." n ".Rec. " (str/join " " (range c)) "))]")))
         "])\n")))

(defn delete [^java.io.File f] (doseq [^java.io.File x (reverse (file-seq f))] (.delete x)))
(doseq [d ["src" "dev"]] (delete (io/file dir d "r")))
(doseq [[_ {:keys [name part? v] d :dir :as n}] model]
  (io/make-parents (io/file dir d "r" "x"))
  (spit (io/file dir d "r" (str name ".clj")) (ns-text n))
  (when part?
    (spit (io/file dir d "r" (str name "_part.clj")) (str "(in-ns 'r." name ")\n(defmacro part-m [] " (:part v) ")\n"))))
(io/make-parents (io/file dir "src" "r" "x"))
(spit (io/file dir "src" "r" "top.clj")
      (str "(ns r.top (:require " (str/join " " (for [[i n] model] (str "[r." (:name n) " :as d" i "]"))) "))\n"
           "(defn report [] [" (str/join " " (for [[i n] model] (str "[(d" i "/g) (d" i "/f 1) (d" i "/m) d" i "/K (d" i "/pm (d" i "/mk))]"))) "])\n"))
