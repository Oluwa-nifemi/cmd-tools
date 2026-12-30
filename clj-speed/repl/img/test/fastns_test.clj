;; FastNs/refer and FastNs/require against clojure.core/refer and require: same mappings and aliases, same order of
;; warnings, same exceptions.   java -cp out/img.jar:clojure.jar:spec.jar:specs.jar clojure.main test/fastns_test.clj
(import 'clojure.lang.FastNs)

(create-ns 'fx.lib)
(binding [*ns* (the-ns 'fx.lib)]
  (clojure.core/refer 'clojure.core)
  (eval '(do (def a 1) (def b 2) (def ^:private hidden 3) (def map 4) (def c 5))))

(defn run
  "what f does in a fresh namespace"
  [pre f]
  (let [n (gensym "fx.into")
        err (java.io.StringWriter.)
        ns* (create-ns n)
        res (binding [*ns* ns* *err* err]
              (pre)
              (try (f) :ok (catch Throwable t [(class t) (.replace (str (ex-message t)) (str n) "INTO")])))
        out {:res res
             :err (.replace (str err) (str n) "INTO")
             :map (into {} (for [[s v] (ns-map ns*)] [s (.replace (str v) (str n) "INTO")]))
             :aliases (into {} (for [[a t] (ns-aliases ns*)] [a (ns-name t)]))}]
    (remove-ns n)
    out))

(def failures (atom 0))
(defn check [label pre stock fast]
  (let [a (run pre stock) b (run pre fast)]
    (when (not= a b)
      (swap! failures inc)
      (println "DIFFERS" label)
      (doseq [k [:res :err :aliases]] (when (not= (k a) (k b)) (println " " k (k a) "/" (k b))))
      (when (not= (:map a) (:map b))
        (println "  map" (take 10 (remove (set (:map b)) (:map a))) "/" (take 10 (remove (set (:map a)) (:map b))))))))

(def nothing (fn []))
(def taken (fn [] (eval '(do (def join 1) (def a 2))) (.refer *ns* 'b #'clojure.core/str)))

(defn refers [pre & args]
  (check (cons 'refer args) pre
         #(apply clojure.core/refer args)
         #(FastNs/refer @#'clojure.core/refer (object-array args))))

(doseq [pre [nothing taken #(clojure.core/refer 'clojure.core)]]
  (refers pre 'clojure.core)
  (refers pre 'clojure.core :exclude '[map filter Object nope])
  (refers pre 'clojure.core :exclude nil)
  (refers pre 'clojure.core :only '[map filter])
  (refers pre 'clojure.core :rename '{map core-map})
  (refers pre 'fx.lib)
  (refers pre 'fx.lib :exclude '[a])
  (refers pre 'fx.lib :only '[a b])
  (refers pre 'fx.lib :only [])
  (refers pre 'fx.lib :refer :all)
  (refers pre 'fx.lib :refer '[a c] :rename '{a z})
  (refers pre 'fx.lib :rename '{a b})
  (refers pre 'fx.lib :only '[a nope b])
  (refers pre 'fx.lib :only '[a hidden])
  (refers pre 'fx.lib :only #{'a})
  (refers pre 'fx.lib :rename '{a x/y})
  (refers pre 'fx.lib :only)
  (refers pre 'fx.nope)
  (refers pre 'clojure.string))

;; the shared result of (refer 'clojure.core) notices changes of clojure.core
(refers nothing 'clojure.core)
(intern 'clojure.core 'fx-added 1)
(refers nothing 'clojure.core)
(alter-meta! #'clojure.core/fx-added assoc :private true)
(refers nothing 'clojure.core)
(alter-meta! #'clojure.core/fx-added dissoc :private)
(refers nothing 'clojure.core)
(ns-unmap 'clojure.core 'fx-added)
(refers nothing 'clojure.core)

(require 'clojure.string 'clojure.set)
(defn requires [pre & args]
  (check (cons 'require args) pre
         #(apply clojure.core/require args)
         #(FastNs/require @#'clojure.core/require (object-array args))))

(doseq [pre [nothing taken #(clojure.core/alias 's 'clojure.set)]]
  (requires pre 'clojure.string)
  (requires pre '[clojure.string :as s])
  (requires pre '[clojure.string :as s :refer [join split]])
  (requires pre '[clojure.string :refer :all])
  (requires pre '[clojure.string :refer [join nope]])
  (requires pre '[clojure.string :as s :refer [nope]])
  (requires pre '[clojure.set :as cs] '[clojure.string :as s])
  (requires pre '[clojure.set :as cs] '[fx.not-there :as s])
  (requires pre '[clojure.set :as cs] "bad")
  (requires pre '(clojure [set :as cs] string))
  (requires pre '[clojure.string :as s] :verbose)
  (requires pre '[clojure.string :verbose true])
  (requires pre '[clojure.string :as x/y])
  (requires pre '[clojure.string :as])
  (requires pre '[fx.lib :refer [a]])
  (requires pre))

;; a redefined var is called
(let [seen (atom [])]
  (with-redefs [clojure.core/refer (fn [& args] (swap! seen conj args))]
    (FastNs/refer @#'clojure.core/refer (object-array ['clojure.string])))
  (when (not= @seen [['clojure.string]]) (swap! failures inc) (println "DIFFERS redefined refer" @seen)))

(println "failures:" @failures)
(System/exit (if (zero? @failures) 0 1))
