#!/bin/bash
# Something a macro looked for and did not find at build time appears afterwards: a namespace in a new jar, a class in a
# new jar, a namespace in a new project file. Image start against source load. Exit status 0 if all agree.
T=$(cd "$(dirname "$0")" && pwd); H=${H:-$(dirname "$T")}; W=${W:-${TMPDIR:-/tmp}/img-optional}

rm -rf "$W"; mkdir -p "$W"; . "$T/tiny.sh"
J=${JAVA_HOME:+$JAVA_HOME/bin/}
"$H/build.sh" "$CLJ_JARS" "$W/_tool" > /dev/null 2>&1 || { echo "tool build failed"; exit 1; }
prep() { mkdir -p "$W/$1/out"; cp "$W/_tool/img.jar" "$W/$1/out/"; }
file _lib lib/optional.clj <<'X'
(ns lib.optional)
(defmacro has-ns [] (try (require 'opt.lib) true (catch Throwable _ false)))
(defmacro has-class [] (try (Class/forName "optpkg.Thing") true (catch Throwable _ false)))
X
file _opt opt/lib.clj <<'X'
(ns opt.lib)
X
mkdir -p "$W/_cls/optpkg" "$W/_clsbin"; printf 'package optpkg; public class Thing {}\n' > "$W/_cls/optpkg/Thing.java"
"${J}javac" -d "$W/_clsbin" "$W/_cls/optpkg/Thing.java"
"${J}jar" --create --file "$W/lib.jar" -C "$W/_lib" .
"${J}jar" --create --file "$W/opt.jar" -C "$W/_opt" .
"${J}jar" --create --file "$W/cls.jar" -C "$W/_clsbin" .
project() {   # name macro
  prep $1
  file $1 src/user.clj <<X
(ns user (:require a))
X
  file $1 src/a.clj <<X
(ns a (:require [lib.optional :as o]))
(def found (o/$2))
X
}
LIBS="$W/lib.jar"
project jar_ns has-ns;       ADDED="$W/opt.jar" tiny_case jar_ns "(prn a/found)"
project jar_class has-class; ADDED="$W/cls.jar" tiny_case jar_class "(prn a/found)"
project project_ns has-ns
file project_ns v2/opt/lib.clj <<'X'
(ns opt.lib)
X
ADDED= tiny_case project_ns "(prn a/found)"
exit $TFAIL
