(ns kondo-inc.files
  "The source files stock would lint, in the order it would take them, with
  their contents. Follows clj-kondo.impl.core/process-file and sources-from-dir."
  (:require [aaaa-this-has-to-be-first.because-patches]
            [babashka.fs :as fs]
            [clj-kondo.impl.core :as core-impl]
            [clojure.java.io :as io])
  (:import [java.io File]
           [java.nio ByteBuffer]
           [java.nio.file Files]
           [java.security MessageDigest]
           [java.util HashSet]
           [java.util.concurrent.atomic AtomicInteger]))

(set! *warn-on-reflection* true)

(defn unsure
  "Gives up on the incremental run; main then runs stock."
  [reason]
  (throw (ex-info reason {:kondo-inc/unsure reason})))

(defn read-bytes
  ^bytes [^File f]
  (try (Files/readAllBytes (.toPath f))
       (catch java.io.IOException _ (unsure (str "cannot read " f)))))

(defn- list-paths
  "Entries [path lang root dir? file] in stock's order, not yet read."
  [lint exclude cfg-dir]
  (let [seen (HashSet.)
        out (java.util.ArrayList.)
        pat (when exclude (re-pattern exclude))
        excluded? (fn [^File f] (and pat (re-find pat (fs/unixify (str f)))))]
    (doseq [[i ^String path] (map-indexed vector lint)]
      (let [file (io/file path)]
        (cond
          (not (.exists file))
          (unsure (cond (= "-" path) "linting stdin"
                        (core-impl/classpath? path) "linting a classpath"
                        :else (str "missing lint path " path)))

          (.isFile file)
          (let [canonical (.getCanonicalPath file)]
            (when (and (.add seen canonical) (not (excluded? file)))
              (when (or (.endsWith canonical ".jar")
                        (.endsWith canonical ".java")
                        (.endsWith canonical ".class"))
                (unsure (str "cannot lint " path " incrementally")))
              (.add out [path (core-impl/lang-from-file path :clj) i false file])))

          :else
          (doseq [^File f (file-seq file)]
            (when (and (.add seen (.getCanonicalPath f)) (not (excluded? f)))
              (let [nm (.getPath f)]
                (when (and (.isFile f)
                           (core-impl/source-file? nm)
                           ;; exported hook code is never linted
                           (not (and cfg-dir (.contains nm "clj-kondo.exports"))))
                  (when-not (.canRead f)
                    (unsure (str "cannot read " nm)))
                  (.add out [nm (core-impl/lang-from-file nm :clj) i true f]))))))))
    (vec out)))

(defn- pmapv
  "mapv on all cores, for a vector. Rethrows the first failure."
  [f v]
  (let [n (count v)
        results (object-array n)
        next-i (AtomicInteger.)
        failure (atom nil)
        work (fn []
               (try
                 (loop []
                   (let [i (.getAndIncrement next-i)]
                     (when (< i n)
                       (aset results i (f (nth v i)))
                       (recur))))
                 (catch Throwable e
                   (compare-and-set! failure nil e))))
        threads (mapv (fn [_] (doto (Thread. ^Runnable work) (.start)))
                      (range (dec (min (.availableProcessors (Runtime/getRuntime))
                                       (quot (+ n 31) 32)))))]
    (work)
    (run! (fn [^Thread t] (.join t)) threads)
    (when-let [e @failure] (throw e))
    (vec results)))

(defn collect
  "Vector of {:path :lang :root :dir? :bytes :h1 :h2} for the lint paths.
  Contents are always read: mtimes cannot be trusted."
  [lint exclude cfg-dir canonical?]
  (pmapv (fn [[path lang root dir? ^File file]]
           (let [b (read-bytes file)
                 d (ByteBuffer/wrap (.digest (MessageDigest/getInstance "SHA-256") b))]
             {:path (if canonical? (.getCanonicalPath file) path) :lang lang :root root :dir? dir? :bytes b
              :h1 (.getLong d) :h2 (.getLong d)}))
         (list-paths lint exclude cfg-dir)))
