#!/bin/bash
# macro_vars.sh CACHE: position metadata of vars that library macros make (java-time, carmine, potemkin): image = source
. /workspace/tools/env.sh
T=$(cd "$(dirname "$0")" && pwd); C=$1; P=$T/projects-src/macro-vars; I=$T/../bin/clj-image; mkdir -p "$C"
CP=$P:$(tr ':' '\n' < /workspace/bench/cp.txt | grep 'jar$' | tr '\n' ':' | sed 's/:$//')
E='(let [ls (for [n (sort-by ns-name (all-ns)) [s v] (sort-by key (ns-interns n)) :when (not (.startsWith (name s) "clojure.")) :when (not (.contains (name s) "proxy$")) :let [m (meta v)]] (pr-str n s (:file m) (:line m) (:column m) (:arglists m) (:macro m) (:private m)))] (spit (System/getProperty "o") (apply str (map #(str (clojure.string/replace % #"0x[0-9a-f]+|(?<=[a-z][12]?)[0-9]{4,}|__[0-9]+" "") "\n") ls))) (println (count ls) "vars," (count (filter #(re-find #"NO_SOURCE" %) ls)) "without a place"))'
java -Do="$C/source.txt" -cp "$CP" clojure.main -e "$E" 2>/dev/null | tail -1
"$I" build --project "$P" --cache "$C/cache" --preload '' --cp "$CP" > "$C/build.log" 2>&1 || { grep -v Picked "$C/build.log" | tail -5; exit 1; }
"$I" start --project "$P" --cache "$C/cache" --preload '' --cp "$CP" -- -e "(System/setProperty \"o\" \"$C/image.txt\") $E" 2>/dev/null | tail -1
diff "$C/source.txt" "$C/image.txt" > "$C/diff.txt" && echo "macro-vars: equal" || { echo "macro-vars: $(grep -c '^<' "$C/diff.txt") vars differ"; head -20 "$C/diff.txt" | cut -c1-200; exit 1; }
