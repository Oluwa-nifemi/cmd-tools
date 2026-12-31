(ns kondo-inc.args
  "What to do with a command line. Parsing is stock's own, so the two cannot
  disagree; anything not known to be reproducible goes to stock."
  (:require [aaaa-this-has-to-be-first.because-patches]
            [clj-kondo.main :as stock]
            [clojure.string :as str]))

(set! *warn-on-reflection* true)

(def supported
  #{"--lint" "--config" "--config-dir" "--parallel" "--fail-level" "--report-level"
    "--repro" "--cache"})

(defn parse
  "{:mode :version | :stock | :fallback | :run}, with :reason for :fallback and
  stock's parsed :opts."
  [argv]
  (let [{:keys [help lint version pod cache fail-level report-level] :as opts}
        (#'stock/parse-opts argv)
        unknown (first (for [^String a argv
                             :when (str/starts-with? a "--")
                             :let [o (first (str/split a #"=" 2))]
                             :when (not (supported o))]
                         o))
        fallback (fn [reason] {:mode :fallback :reason reason :opts opts})]
    (cond
      version {:mode :version}
      ;; stock prints its help (or runs the pod) and lints nothing
      (or help pod (empty? lint)) {:mode :stock}
      unknown (fallback (str "unsupported option " unknown))
      (not (stock/fail-level? fail-level)) (fallback "invalid --fail-level")
      (not (stock/report-level? report-level)) (fallback "invalid --report-level")
      (and (some #(re-matches #"--cache(=.*)?" %) argv) (not (false? cache)))
      (fallback "only --cache false is supported")
      :else {:mode :run :opts opts})))
