#!/bin/bash
# Compiles this tool: build.sh CLOJURE_JAR_CLASSPATH OUT_DIR   -> OUT_DIR/img.jar      (bash 3.2, needs javac + jar of the target JDK)
set -e
unset CDPATH            # with it, cd can go elsewhere and prints the folder
H=$(cd "$(dirname "$0")" && pwd); CLJ=$1; mkdir -p "$2"; O=$(cd "$2" && pwd)
T=$O/classes; rm -rf "$T"; mkdir -p "$T/img"
J=${JAVA_HOME:+$JAVA_HOME/bin/}
"${J}javac" -nowarn -Xlint:none -g -d "$T" -cp "$CLJ" "$H"/patched/clojure/lang/*.java "$H"/java/clojure/lang/*.java "$H"/java/img/*.java 2>"$O/javac.log" || { cat "$O/javac.log" >&2; exit 1; }
[ -f "$T/img/Boot.class" ]
cat "$H"/patched/clojure/lang/*.java "$H"/java/clojure/lang/*.java "$H"/java/img/*.java "$H"/java/probe/img/probe/*.java "$H"/clj/img/*.clj | cksum | cut -d' ' -f1 > "$T/img/version"
cp -R "$H/clj/img/." "$T/img/"
# the agent of the build JVM (see Reads); separate, because it is on the boot class path
P=$O/probe; rm -rf "$P"; mkdir -p "$P"
"${J}javac" -nowarn -d "$P" "$H"/java/probe/img/probe/*.java
printf 'Premain-Class: img.probe.Agent\nBoot-Class-Path: probe.jar\nCan-Retransform-Classes: true\n' > "$O/probe.mf"
"${J}jar" --create --file "$O/probe.jar" --manifest "$O/probe.mf" -C "$P" .
rm -rf "$P" "$O/probe.mf"
(cd "$T" && "${J}jar" --create --file "$O/img.jar.tmp" --date=2020-01-01T00:00:00Z . && mv "$O/img.jar.tmp" "$O/img.jar")
