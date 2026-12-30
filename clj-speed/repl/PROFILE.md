# Where the remaining time goes

try-install-5, exact image start of the generated project (1000 app and 959 library namespaces, 830 classpath entries). Linux x86_64, 4 cores, Temurin 27.0.1.1, medians of 3 runs, made
with `bench/profile.py` at commit 41da7f0. Without a profiler the start took 4.31 s to the first nREPL answer in the
same session (median of 5, 4.30 to 4.60). Profiling and the log of every load unit cost time themselves, so read the shares.

| Phase | ms |
|---|---|
| JVM start until main | 26 |
| Clojure runtime; the check for changed files runs beside it | 386 |
| user.clj and everything it requires | 3213 |
| lein's init form: nREPL server and incomplete.core | 754 |
| GC pauses, inside the above | 0 |
| Total | 4319 |

Of the classes, 68378 come from the JDK's AOT cache and 1790 are loaded otherwise. By HotSpot's counters (1 run) loading takes 0.30 s, linking and verifying
0.26 s, class initialisers 0.92 s. The main thread is the limit: files have to run in the order in which they are required.

| Main thread, share of CPU samples | % | Can it go? |
|---|---|---|
| JVM: loading and linking classes | 24.9 | in part, with fewer classes |
| Making vars, metadata and constants | 24.3 | in part; what is not used at the start is already left for later |
| Code that is compiled or evaluated while files load | 20.7 | in part: libraries that compile at load time do so again, because their results are not known to be safe to keep |
| incomplete.core lists all classes of the classpath when it loads | 16.0 | lein's init form loads it; needs a change there or in the library |
| refer | 2.8 | |
| Protocols and multimethods | 2.2 | |
| clj-reload scans all project files when it loads | 1.8 | |
| gen-class, proxy, reflection | 1.8 | |
| Other top-level code | 1.6 | |
| Regular expressions, spec, schema, malli, cider-nrepl's warm-up | 1.8 | |

By namespace: the 1000 application namespaces together take 11 %, incomplete/core 16 %, instaparse/abnf 4 to 5 %, oauth/signature 4 to 5 %; about 27 % cannot be assigned to
a namespace. Taking out the largest single item would not bring the start under 2 s here.

On the user's Mac an exact start of this version takes 2.9 to 3.0 s. It was not profiled there.
