(ns kondo-inc.fingerprint
  "A hash of everything besides the linted files that can change the result.
  Paths of the config dir and its like never enter it, so worktrees share."
  (:require [aaaa-this-has-to-be-first.because-patches]
            [clj-kondo.impl.version :as version]
            [clojure.edn :as edn]
            [clojure.java.io :as io]
            [clojure.string :as str]
            [kondo-inc.codec :as codec]
            [kondo-inc.files :refer [read-bytes unsure]]
            [kondo-inc.store :as store])
  (:import [java.io File]
           [java.security MessageDigest]))

(set! *warn-on-reflection* true)

(def tool-version "0.1.0")
(def format-version 1)

(defn- sha
  ^MessageDigest []
  (MessageDigest/getInstance "SHA-256"))

(defn- add!
  "Feeds length-prefixed strings or byte arrays into md."
  [^MessageDigest md & xs]
  (doseq [x xs]
    (let [^bytes b (if (bytes? x) x (.getBytes (str x) "UTF-8"))]
      (.update md (.getBytes (str (alength b) ":") "UTF-8"))
      (.update md b))))

(defn- hex [^MessageDigest md]
  (str/join (map #(format "%02x" (bit-and (long %) 255)) (take 16 (.digest md)))))

(defmacro ^:private build-id
  "Hash of our code and the patched parts of clj-kondo, taken when compiling, so
  that another build never trusts these snapshots."
  []
  (let [md (java.security.MessageDigest/getInstance "SHA-256")]
    (doseq [r ["kondo_inc/engine" "kondo_inc/codec" "kondo_inc/files" "kondo_inc/fingerprint"
               "kondo_inc/main" "kondo_inc/store" "clj_kondo/core" "clj_kondo/impl/core"
               "clj_kondo/impl/analyzer" "clj_kondo/impl/linters" "clj_kondo/impl/cache" "clj_kondo/impl/hooks"]]
      (when-let [url (clojure.java.io/resource (str r ".clj"))]
        (.update md (.getBytes (str r (slurp url)) "UTF-8"))))
    (str/join (map #(format "%02x" (bit-and (long %) 255)) (.digest md)))))

(def build (build-id))

(defn- tree!
  "Feeds the file or directory f under the name rel. Follows symlinks."
  [md ^File f rel seen top?]
  (cond
    (.isDirectory f)
    (let [c (.getCanonicalPath f)]
      (if (seen c)
        (add! md rel "cycle")
        (do (add! md rel "dir")
            (doseq [n (sort (or (.list f) (unsure (str "cannot list " f))))
                    ;; clj-kondo's own cache and lock files
                    :when (not (and top? (= n ".cache")))]
              (tree! md (File. f ^String n) (str rel "/" n) (conj seen c) false)))))
    (.isFile f) (add! md rel "file" (read-bytes f))
    :else (add! md rel "absent")))

(defn- home-dir
  "As clj-kondo.impl.core/home-config finds it."
  ^File []
  (if-let [x (System/getenv "XDG_CONFIG_HOME")]
    (io/file x "clj-kondo")
    (io/file (System/getProperty "user.home") ".config" "clj-kondo")))

(defn- inline-config? [^String s]
  (or (str/starts-with? s "{") (str/starts-with? s "^")))

;; A location is [base rel]: rel is a path below the directory that bases maps
;; base to, so that what one worktree records holds in another. :abs has none.

(defn- locate
  ^File [bases [base ^String rel]]
  (cond (= :abs base) (File. rel)
        (= "" rel) (get bases base)
        :else (File. ^File (get bases base) rel)))

(defn- join [rel ^String path]
  (if (str/blank? rel) path (str rel "/" path)))

(defn- covered?
  "Is the location inside a tree that the base hash already holds?"
  [[base rel]]
  (and (#{:cfg :home :extra} base)
       (let [parts (str/split rel #"[/\\]")]
         (not (or (some #{".."} parts) (= ".cache" (first parts)))))))

(defn- externals
  "Walks the configs as resolving them would and returns, as [base rel kind],
  what they refer to outside the base trees, whether or not it exists."
  [bases config-args]
  (let [found (atom (sorted-set))
        values (atom {})
        dirs (atom #{})]
    (letfn [(visit-file [[base rel :as loc]]
              (if (contains? @values loc)
                (get @values loc)
                (let [f (locate bases loc)
                      include (fn [s]
                                ;; stock cannot include an absolute path
                                (when (and (string? s) (not (.isAbsolute (File. ^String s))))
                                  (let [to [base (join (or (.getParent (File. ^String rel)) "") s)]]
                                    (when-not (covered? to)
                                      (swap! found conj (conj to :file)))
                                    (visit-file to))))]
                  (swap! values assoc loc nil)
                  (let [v (when (.isFile f)
                            (try (edn/read-string {:readers {'include include}
                                                   :default (fn [_ v] v)}
                                                  (slurp f))
                                 (catch Exception _ nil)))]
                    (swap! values assoc loc v)
                    v))))
            (visit-dir [[base rel :as loc]]
              (when-not (@dirs loc)
                (swap! dirs conj loc)
                (when-not (covered? loc)
                  (swap! found conj (conj loc :dir)))
                (let [v (visit-file [base (join rel "config.edn")])]
                  (doseq [p (when (map? v) (seq (:config-paths v)))]
                    (let [p (str p)]
                      (visit-dir (if (.isAbsolute (File. p)) [:abs p] [base (join rel p)])))))))
            (scan [base ^File f rel seen]
              ;; every config.edn below a config dir may be auto-loaded
              (let [c (.getCanonicalPath f)]
                (when-not (seen c)
                  (doseq [^String n (.list f)
                          :let [child (File. f n)]]
                    (cond (.isDirectory child)
                          (when-not (and (= "" rel) (= n ".cache"))
                            (scan base child (join rel n) (conj seen c)))
                          (= "config.edn" n) (visit-dir [base rel]))))))]
      (when-let [^File cfg (:cfg bases)]
        (when (.isDirectory cfg)
          (scan :cfg cfg "" #{})))
      (doseq [base [:home :extra]
              :when (get bases base)]
        (visit-dir [base ""]))
      (doseq [^String a config-args
              :when (not (inline-config? a))]
        (visit-file (if (.isAbsolute (File. a)) [:abs a] [:cwd a]))))
    (vec @found)))

(defn- externals-hash [bases ext]
  (let [md (sha)]
    (doseq [[base rel kind :as e] ext]
      (add! md (pr-str e))
      (if (or (= :abs base) (get bases base))
        (tree! md (locate bases [base rel]) "" #{} (= :dir kind))
        (add! md "no base")))
    (hex md)))

(defn- base-hash [{:keys [lint config parallel cache repro report-level]} bases cfg-dir?]
  (let [md (sha)]
    (add! md format-version tool-version build (str/trim version/version)
          (pr-str [(vec lint) (vec config) (boolean parallel) cache repro report-level
                   cfg-dir? (System/getenv "CLJ_KONDO_DEV")]))
    (doseq [base [:cfg :home :extra]]
      (add! md (name base))
      (when-let [f (get bases base)]
        (tree! md f "" #{} true)))
    (doseq [^String a config
            :when (not (inline-config? a))]
      (tree! md (io/file a) "" #{} false))
    (hex md)))

(defn- read-meta [^File f]
  (try (some-> (store/open-snap f) (store/section "meta") codec/decode)
       (catch Exception _ nil)))

(defn compute
  "{:fp hex :exclude pattern :canonical? bool} for the run. resolved is a delay of stock's
  resolved config, forced only when what the config refers to is not yet known
  or has changed."
  [{:keys [config repro] :as opts} ^File cfg-dir resolved]
  (let [extra (System/getenv "CLJ_KONDO_EXTRA_CONFIG_DIR")
        bases (cond-> {:cwd (io/file (System/getProperty "user.dir"))}
                cfg-dir (assoc :cfg cfg-dir)
                (not repro) (assoc :home (home-dir))
                extra (assoc :extra (io/file extra)))
        fp0 (base-hash opts bases (some? cfg-dir))
        dir (io/file (store/root) (str "v" store/version))
        meta-name (str "meta-" fp0)
        m (read-meta (io/file dir (str meta-name ".snap")))
        current (when m (externals-hash bases (:ext m)))
        [m current]
        (if (and m (= current (:ext-hash m)))
          (do (store/touch! (io/file dir (str meta-name ".snap")))
              [m current])
          (let [ext (externals bases config)
                h (externals-hash bases ext)
                m {:ext ext :ext-hash h :exclude (:exclude-files @resolved)
                   :canonical? (boolean (:canonical-paths (:output @resolved)))}]
            (store/write! dir meta-name [["meta" (codec/encode m)]])
            [m h]))]
    {:fp (hex (doto (sha) (add! fp0 current)))
     :exclude (:exclude m)
     :canonical? (:canonical? m)}))
