(ns kondo-inc.main
  "Answers from a snapshot when nothing changed, otherwise asks the engine;
  whenever in doubt, runs stock clj-kondo."
  (:gen-class)
  (:require [aaaa-this-has-to-be-first.because-patches]
            [babashka.fs :as fs]
            [clj-kondo.impl.core :as core-impl]
            [clj-kondo.impl.version :as version]
            [clj-kondo.main :as stock]
            [clojure.java.io :as io]
            [clojure.string :as str]
            [kondo-inc.args :as args]
            [kondo-inc.codec :as codec]
            [kondo-inc.engine :as engine]
            [kondo-inc.files :as files :refer [unsure]]
            [kondo-inc.fingerprint :as fingerprint]
            [kondo-inc.store :as store])
  (:import [java.io BufferedWriter File OutputStreamWriter StringWriter Writer]
           [java.nio ByteBuffer]
           [java.nio.file Files]
           [java.nio.file.attribute FileAttribute]
           [java.security MessageDigest]))

(set! *warn-on-reflection* true)

(defn- state-hash
  "Names the set of files and their contents; order is checked separately."
  [files]
  (let [md (MessageDigest/getInstance "SHA-256")
        buf (ByteBuffer/allocate 20)]
    (doseq [{:keys [^String path h1 h2 root]} (sort-by :path files)]
      (.update md (.getBytes path "UTF-8"))
      (.clear buf)
      (.putLong buf (long h1))
      (.putLong buf (long h2))
      (.putInt buf (int root))
      (.update md (byte 0))
      (.update md (.array buf)))
    (str/join (map #(format "%02x" (bit-and (long %) 255)) (take 16 (.digest md))))))

(defn- orders-hold?
  "Are the files that were analysed together still listed in the same order?"
  [orders files]
  (let [paths (mapv :path files)]
    (every? (fn [group]
              (= group (filterv (set group) paths)))
            orders)))

(defn- apply-inline!
  "The changes a stock run would have made to the config dir."
  [^File cfg-dir {:keys [inline-write inline-delete]}]
  (when cfg-dir
    (doseq [[rel ^String content] inline-write
            :let [f (io/file cfg-dir rel)]]
      (when-not (and (.isFile f) (= content (slurp f)))
        (io/make-parents f)
        (spit f content)))
    (doseq [rel inline-delete
            :let [f (io/file cfg-dir rel)]
            :when (.exists f)]
      (fs/delete-tree (.getParentFile f)))))

(defn- print-result!
  "As clj-kondo.core/print! does for text output. Returns the exit code."
  [{:keys [lines summary?]} {:keys [report-level fail-level]} start]
  (let [report? (set (drop-while #(not= (keyword report-level) %) [:info :warning :error]))
        counts (frequencies (map second lines))
        errors (get counts :error 0)
        warnings (get counts :warning 0)
        w (BufferedWriter. (OutputStreamWriter. System/out "UTF-8") 65536)]
    (doseq [[_ level ^String text] lines
            :when (report? level)]
      (.write w text)
      (.write w "\n"))
    (when summary?
      (.write w (str "linting took " (- (System/currentTimeMillis) (long start)) "ms, "
                     "errors: " errors
                     (when (report? :warning) (str ", warnings: " warnings))
                     "\n")))
    (.flush w)
    (cond (pos? errors) 3
          (and (= "warning" fail-level) (pos? warnings)) 2
          :else 0)))

(defn- check-config
  "Gives up on configs whose effects are not reproduced. Other :output settings
  only shape or filter the text, which clj-kondo's own code does for us."
  [config]
  (let [output (:output config)]
    (cond
      (not= :text (or (:format output) :text)) (unsure "output format other than text")
      (or (:analysis config) (:analysis output)) (unsure "analysis output"))))

(defn- lookup
  "The stored result for this state, or nil."
  [^File snap files]
  (when-let [h (store/open-snap snap)]
    (try
      (let [out (codec/decode (store/section h "out"))]
        (when (orders-hold? (:orders out) files)
          out))
      (catch Exception _
        (.delete snap)
        nil))))

(defn- analyse
  "Runs the engine and returns its result and what hooks printed meanwhile, which
  must not reach stdout if we end up running stock."
  [request dir]
  (let [attempt (fn []
                  (let [captured (StringWriter.)]
                    (binding [*out* captured]
                      [(engine/run! (assoc request :bases (delay (store/candidates dir))))
                       captured])))]
    (try (attempt)
         (catch clojure.lang.ExceptionInfo e
           ;; a damaged base has been deleted by now
           (if (:kondo-inc/corrupt (ex-data e))
             (attempt)
             (throw e))))))

(defn- run-incremental
  "Prints the findings and returns the exit code."
  [{:keys [lint config config-dir parallel repro] :as opts}]
  (let [start (System/currentTimeMillis)
        ^File cfg-dir (if config-dir
                        (io/file config-dir)
                        (core-impl/config-dir (io/file (System/getProperty "user.dir"))))
        resolver #(delay (core-impl/resolve-config cfg-dir (if (sequential? config) config [config])
                                                   repro false))
        resolved (resolver)
        {:keys [fp exclude canonical?]} (fingerprint/compute opts cfg-dir resolved)
        files (files/collect lint exclude cfg-dir canonical?)
        root (store/root)
        dir (io/file root (str "v" store/version) fp)
        state (state-hash files)
        snap (io/file dir (str state ".snap"))]
    (if-let [out (lookup snap files)]
      (do (apply-inline! cfg-dir out)
          (let [code (print-result! out opts start)]
            (store/touch! snap)
            code))
      (let [cfg @resolved
            _ (check-config cfg)
            [result captured] (analyse {:config (dissoc cfg :classpath)
                                        :classpath (:classpath cfg)
                                        :cfg-dir cfg-dir
                                        :files files
                                        :parallel parallel}
                                       dir)
            ;; the analyser printed a dot per file, stock then ends the line
            _ (when (:progress (:output cfg))
                (binding [*out* *err*] (println)))
            ;; replaying that for files we skip is not possible
            _ (when-not (str/blank? (str captured))
                (unsure "hook code prints to stdout"))
            out (-> (select-keys result [:lines :orders :inline-write :inline-delete])
                    (assoc :summary? (boolean (:summary (:output cfg)))))
            ;; a config edited while we ran must not be filed under the old one
            unchanged? (= fp (:fp (fingerprint/compute opts cfg-dir (resolver))))
            _ (apply-inline! cfg-dir out)
            code (print-result! out opts start)]
        (try
          (when (and unchanged?
                     (store/write! dir state (into [["out" (codec/encode out)]] (force (:sections result)))))
            (store/evict! root (store/max-bytes) snap))
          (catch Throwable e
            ;; the answer is out already: losing the snapshot must not change it
            (binding [*out* *err*]
              (println (str "kondo-inc: cannot write cache: " (.getMessage e))))))
        code))))

(defn- note [reason]
  (binding [*out* *err*]
    (println (str "kondo-inc: " (str/replace (str reason) #"[\r\n]+" " ")
                  ", running stock clj-kondo"))))

(defn- run-stock-uncached
  "Stock with an empty cache of its own, so that no old cache can show through.
  Without a config dir stock uses no cache, and fails when it is given one."
  [argv {:keys [config-dir]}]
  (if-not (or config-dir (core-impl/config-dir (io/file (System/getProperty "user.dir"))))
    (apply stock/main argv)
    (let [tmp (.toFile (Files/createTempDirectory "kondo-inc" (make-array FileAttribute 0)))]
      (try
        (apply stock/main (concat argv ["--cache-dir" (str tmp)]))
        (catch Throwable e
          (binding [*out* *err*]
            (println "Unexpected error. Please report an issue."))
          (.printStackTrace e)
          124)
        (finally
          (doseq [^File f (reverse (file-seq tmp))]
            (.delete f)))))))

(defn run
  "Exit code for a command line that kondo-inc handles itself."
  [argv {:keys [opts]}]
  (try
    (run-incremental opts)
    (catch Throwable e
      (note (or (:kondo-inc/unsure (ex-data e))
                (str "unexpected error (" (.getName (class e)) ": " (.getMessage e) ")")))
      (run-stock-uncached argv opts))))

(defn -main [& argv]
  (let [{:keys [mode reason] :as parsed} (try (args/parse argv)
                                              (catch Throwable _ {:mode :stock}))]
    (case mode
      :version (do (println (str "kondo-inc v" fingerprint/tool-version))
                   (println (str "clj-kondo v" (str/trim version/version))))
      :stock (apply stock/-main argv)
      :fallback (do (note reason)
                    (apply stock/-main argv))
      :run (let [code (run argv parsed)]
             (flush)
             (System/exit code)))
    (flush)
    (System/exit 0)))
