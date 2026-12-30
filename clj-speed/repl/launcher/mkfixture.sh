set -e
W=${W:-$(cd "$(dirname "$0")" && pwd)}; export W; cd "$W"; rustc --edition 2021 -O -o leinlaunch leinlaunch.rs
rm -rf t; mkdir -p t/leinhome t/app/src/app t/app/dev t/app/java/j
cat > t/app/project.clj <<'EOF'
;; fixture ~ comment tilde is fine
(defproject demo/app "0.1.0-SNAPSHOT"
  :dependencies [[org.clojure/clojure "1.12.7"] [nrepl "1.8.0"]]
  :source-paths ["src" "dev"]
  :java-source-paths ["java"]
  :jvm-opts ["-Xmx512m" "-Dfoo.bar=~x y"]
  :global-vars {*warn-on-reflection* true *print-length* 77}
  :injections [(require 'app.inj)]
  :repl-options {:init-ns app.core :init (def from-init 41) :nrepl-middleware [app.mw/wrap] :timeout 120000})
EOF
echo '(ns app.core) (defn hi [] (j.Hello/hi))' > t/app/src/app/core.clj
echo '(ns app.inj) (def x 1)' > t/app/src/app/inj.clj
echo "(ns app.mw (:require [nrepl.middleware :refer [set-descriptor!]])) (defn wrap [h] (fn [m] (h m))) (set-descriptor! #'wrap {})" > t/app/src/app/mw.clj
echo 'package j; public class Hello { public static String hi() { return "v1"; } }' > t/app/java/j/Hello.java
