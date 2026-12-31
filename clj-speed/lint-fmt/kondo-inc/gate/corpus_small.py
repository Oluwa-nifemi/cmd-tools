"""Corpus 2: a small synthetic project exercising cross-file behaviour of clj-kondo."""
import os

# The ";;GATE-" marker lines are where edit steps insert configuration.
CI_CONFIG = """{:linters {:deprecated-var {:level :warning}
           :private-call {:level :error}
           :invalid-arity {:level :warning}
           :unresolved-var {:level :warning}
           :refer-all {:level :warning}
           :unused-namespace {:level :warning}
           :redefined-var {:level :warning}
           :deprecated-namespace {:level :warning}
           :type-mismatch {:level :warning}
           :unused-referred-var {:level :warning}
           :unresolved-namespace {:level :warning}
           :unused-binding {:level :warning}
           :unused-private-var {:level :warning}
           :unused-import {:level :warning}
           :missing-protocol-method {:level :warning}
           :unresolved-protocol-method {:level :warning}
           :namespace-name-mismatch {:level :warning}
           :redundant-ignore {:level :warning}
           :redundant-fn-wrapper {:level :warning}
           :gate/hook {:level :warning}
           :gate/probe {:level :warning}
           ;;GATE-LINTERS
           }
 :output {:progress true}
 ;;GATE-TOP
 }
"""


def ci_config(linters="", top=""):
    return CI_CONFIG.replace(";;GATE-LINTERS", linters + "\n           ;;GATE-LINTERS").replace(
        ";;GATE-TOP", top + "\n ;;GATE-TOP")


FILES = {
    "deps.edn": '{:paths ["src" "resources"]}\n',
    ".clj-kondo/config.edn": """{:config-paths ["extra"]
 :hooks {:analyze-call {app.macros/defroute hooks.route/defroute
                        app.macros/with-thing hooks.route/with-thing}
         :macroexpand {app.macros/unless2 hooks.macro/unless2}}
 :lint-as {app.macros/defthing clojure.core/def}
 :ns-groups [{:pattern "app\\\\..*-test" :name app-tests}]
 :config-in-ns {app.legacy {:linters {:unused-binding {:level :off}}}
                app-tests {:linters {:unused-private-var {:level :off}}}}}
""",
    ".clj-kondo/extra/config.edn": "{:linters {:unused-value {:level :warning}}}\n",
    ".clj-kondo/hooks/util.clj": """(ns hooks.util
  (:require [clj-kondo.hooks-api :as api]))

(defn warn! [node msg]
  (api/reg-finding! (assoc (meta node) :message msg :type :gate/hook)))
""",
    ".clj-kondo/hooks/route.clj": """(ns hooks.route
  (:require [clj-kondo.hooks-api :as api]
            [hooks.util :as u]))

(defn defroute [{:keys [node]}]
  (let [[_ nm path argv & body] (:children node)]
    (when-not (api/string-node? path)
      (u/warn! path "route path should be a string"))
    {:node (api/list-node (list* (api/token-node 'defn) nm argv body))}))

(defn with-thing [{:keys [node]}]
  (let [[_ bindings & body] (:children node)
        [sym value] (:children bindings)]
    (u/warn! node "with-thing is discouraged")
    {:node (api/list-node (list* (api/token-node 'let) (api/vector-node [sym value]) body))}))
""",
    ".clj-kondo/hooks/macro.clj": """(ns hooks.macro)

(defmacro unless2 [test then else]
  (list 'if test else then))
""",
    "src/app/core.clj": """(ns app.core
  (:require [app.util :as u]
            [app.types-c :as tc]
            [app.old :as old]
            [app.missing-lib :as ml])
  (:import [java.io File Writer]
           [java.util Date]))

(defn start [x]
  (u/twice x))

(defn bad-type []
  (inc (tc/label 1)))

(defn uses-old []
  (old/legacy-thing 1))

(defn uses-deprecated []
  (u/old-helper 2))

(defn uses-private []
  (u/secret 3))

(defn uses-missing []
  (ml/whatever 1 2 3))

(defn uses-file [] (File. "x"))
""",
    "src/app/util.clj": """(ns app.util)

(defn twice
  "Doubles x."
  [x]
  (* 2 x))

(defn thrice [x] (* 3 x))

(defn ^:deprecated old-helper [x] x)

(defn- secret [x] x)

(declare later)

(defn use-later [] (later 1 2))

(defn later [a] a)

(def dup-var 1)
(def dup-var 2)
""",
    "src/app/types_a.clj": """(ns app.types-a)

(defn raw [n]
  (str "item-" n))
""",
    "src/app/types_b.clj": """(ns app.types-b
  (:require [app.types-a :as a]))

(defn wrapped [n]
  (a/raw n))
""",
    "src/app/types_c.clj": """(ns app.types-c
  (:require [app.types-b :as b]))

(defn label [n]
  (b/wrapped n))
""",
    "src/app/types_user.clj": """(ns app.types-user
  (:require [app.types-c :refer [label]]
            [app.util :refer [twice thrice]]))

(defn total [] (+ 1 (label 2)))

(defn doubled [] (map twice [1 2 3]))
""",
    "src/app/macros.clj": """(ns app.macros)

(defmacro defroute [nm path argv & body]
  `(defn ~nm ~argv ~@body))

(defmacro with-thing [bindings & body]
  `(let ~bindings ~@body))

(defmacro unless2 [test then else]
  `(if ~test ~else ~then))

(defmacro defthing [nm value]
  `(def ~nm ~value))
""",
    "src/app/macros.cljs": """(ns app.macros
  (:require-macros [app.macros]))
""",
    "src/app/routes.clj": """(ns app.routes
  (:require [app.macros :refer [defroute with-thing unless2 defthing]]))

(defroute home "/" [req]
  req)

(defroute broken-route :nope [req]
  1)

(defthing the-thing 42)

(defn use-thing []
  (with-thing [y the-thing]
    (unless2 y (home 1 2) (broken-route))))
""",
    "src/app/shared.cljc": """(ns app.shared
  (:require #?(:clj [clojure.java.io :as io]
               :cljs [goog.string :as gstr])))

(defn platform []
  #?(:clj (str (io/file "x"))
     :cljs (gstr/trim " x ")))

(defn only-both [a b] [a b])

#?(:clj (defn clj-only [x] x)
   :cljs (defn cljs-only [x y] [x y]))
""",
    "src/app/front.cljs": """(ns app.front
  (:require [app.shared :as s]
            [app.pair :as pair]
            [app.macros :refer-macros [unless2]]))

(defn render []
  [(s/platform)
   (s/only-both 1)
   (s/clj-only 1)
   (s/cljs-only 1 2)
   (pair/js-side 1)
   (pair/jvm-side)
   (unless2 true 1 2)])
""",
    "src/app/pair.clj": """(ns app.pair)

(defn jvm-side [] 1)

(defn both [x] x)
""",
    "src/app/pair.cljs": """(ns app.pair)

(defn js-side [x] x)

(defn both [x y] [x y])
""",
    "src/app/pair_user.cljc": """(ns app.pair-user
  (:require [app.pair :as p]))

(defn f [] (p/both 1))
""",
    "src/app/r1.clj": """(ns app.r1)

(defn alpha [] 1)
(defn beta [x] x)
""",
    "src/app/r2.clj": """(ns app.r2
  (:require [app.r1 :refer :all]))

(defn gamma [] (+ (alpha) (beta 1)))
""",
    "src/app/r3.clj": """(ns app.r3
  (:require [app.r2 :refer :all]))

(defn delta [] (gamma))

(defn epsilon [] (alpha))
""",
    "src/potemkin.clj": """(ns potemkin)

(defmacro import-vars [& specs]
  specs)
""",
    "src/app/api.clj": """(ns app.api
  (:require [potemkin :refer [import-vars]]))

(import-vars [app.util twice thrice old-helper]
             [app.r1 alpha])
""",
    "src/app/api_user.clj": """(ns app.api-user
  (:require [app.api :as api]))

(defn f [] [(api/twice 1 2) (api/old-helper 1) (api/alpha) (api/nothing)])
""",
    "src/app/old.clj": """(ns app.old
  {:deprecated "1.0"})

(defn legacy-thing [x] x)
""",
    "src/app/legacy.clj": """(ns app.legacy)

(defn f [unused-arg] 1)
""",
    "src/app/proto.clj": """(ns app.proto)

(defprotocol Shape
  (area [this])
  (perimeter [this])
  (scale [this factor]))
""",
    "src/app/impl.clj": """(ns app.impl
  (:require [app.proto :as p]))

(defrecord Square [side]
  p/Shape
  (area [_] (* side side))
  (volume [_] 0))

(defn f [s] [(p/area s) (p/scale s) (p/perimeter s 1)])
""",
    "src/app/dup_one.clj": """(ns app.dup)

(defn from-one [] 1)
""",
    "src/app/dup_two.clj": """(ns app.dup)

(defn from-two [a] a)
""",
    "src/app/dup_user.clj": """(ns app.dup-user
  (:require [app.dup :as d]))

(defn f [] [(d/from-one) (d/from-two) (d/from-three)])
""",
    "src/app/inns.clj": """(ns app.inns)

(defn main-part [x] x)
""",
    "src/app/inns_part.clj": """(in-ns 'app.inns)

(defn other-part [] (main-part 1 2))
""",
    "src/app/noform.clj": """(require '[app.util :as u])

(defn helper [] (u/twice 1 2))

(helper)
""",
    "src/app/noform_two.clj": """(helper 1)

(defn other [] (undefined-thing))
""",
    "src/app/broken.clj": """(ns app.broken)

(defn oops [x]
  (inc x)
""",
    "src/app/ignores.clj": """(ns app.ignores
  (:require [app.util :as u]))

(defn f []
  #_:clj-kondo/ignore
  (u/twice 1 2 3))

(defn g []
  #_:clj-kondo/ignore
  (u/twice 1))

(defn h []
  #_{:clj-kondo/ignore [:invalid-arity]}
  (u/thrice))
""",
    "src/app/inline.clj": """(ns app.inline)

(defmacro ^{:clj-kondo/lint-as 'clojure.core/def} defitem [nm & more]
  `(def ~nm ~@more))

(defmacro
  ^{:clj-kondo/config '{:linters {:unresolved-symbol {:level :off}}}}
  anything [& body]
  nil)
""",
    "src/app/inline_user.clj": """(ns app.inline-user
  (:require [app.inline :refer [defitem anything]]))

(defitem item 1)

(defn f []
  (anything foo bar)
  item)
""",
    "src/app/declared.clj": """(ns app.declared)

(declare never-defined defined-later)

(defn f [] (never-defined))

(def defined-later 1)
(def defined-later 2)
""",
    "src/app/imports.clj": """(ns app.imports
  (:import (java.util UUID Random)
           (java.io File))
  (:require [app.util :as u]
            [app.util :as u2]
            [clojure.string :refer [join split]]
            [clojure.set]))

(defn f [] [(UUID/randomUUID) (join [1])])
""",
    "test/app/core_test.clj": """(ns app.core-test
  (:require [clojure.test :refer :all]
            [app.core :refer :all]
            [app.util :as u]))

(defn- unused-here [] 1)

(deftest start-test
  (is (= 2 (start 1)))
  (is (= 2 (start 1 2)))
  (is (= 1 (u/secret 1))))
""",
    "test/app/types_test.clj": """(ns app.types-test
  (:require [clojure.test :refer [deftest is]]
            [app.types-c :as c]))

(deftest label-test
  (is (pos? (c/label 1))))
""",
    "test/app/routes_test.clj": """(ns app.routes-test
  (:require [clojure.test :refer [deftest is]]
            [app.routes :as r]))

(deftest home-test
  (is (r/home {}))
  (is (r/the-thing))
  (is (r/missing-route {})))
""",
    "test/app/shared_test.cljc": """(ns app.shared-test
  (:require [clojure.test #?(:clj :refer :cljs :refer-macros) [deftest is]]
            [app.shared :as s]))

(deftest platform-test
  (is (s/platform 1))
  (is (s/only-both 1 2)))
""",
    "test/app/r_test.clj": """(ns app.r-test
  (:require [app.r3 :refer :all]
            [app.r2 :as r2]))

(defn f [] [(delta) (epsilon 1) (r2/gamma 1)])
""",
    "test/app/front_test.cljs": """(ns app.front-test
  (:require [app.front :as front]))

(defn f [] (front/render 1))
""",
    "resources/migrations/001_init.edn": """{:id 1
 :up ["create table t"]
 :up ["dup key"]}
""",
    "resources/migrations/002_data.clj": """(ns migrations.data
  (:require [app.util :as u]))

(defn migrate [] (u/thrice 1 2))
""",
}


def write(root):
    for path, text in FILES.items():
        p = os.path.join(root, path)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w", encoding="utf-8", newline="") as f:
            f.write(text)
    with open(os.path.join(root, ".clj-kondo", "ci-config.edn"), "w") as f:
        f.write(ci_config())
