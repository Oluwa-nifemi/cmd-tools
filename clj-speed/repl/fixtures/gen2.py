
import random,os,shutil,sys
R=random.Random(42); N=int(os.environ.get('GN','1000')); root=os.environ.get('GROOT','/workspace/proj'); LS=N//10
doms='billing orders users catalog shipping payments reports auth search inventory pricing notify ledger audit geo media tax support crm jobs'.split()
kinds='core db api handlers schema events rules model service util'.split()
names=[]
for i in range(N): names.append(f'acme.{doms[i%20]}.{kinds[(i//20)%10]}{i//200}-{i:04d}' )
layer=lambda i:i//LS
info=[]
def fpath(ns): return root+'/src/'+ns.replace('.','/').replace('-','_')+'.clj'
shutil.rmtree(root+'/src',ignore_errors=True)
for i,ns in enumerate(names):
    r=R; L=layer(i); lower=range(0,L*LS)
    deps=sorted(set((r.choice(range(max(0,(L-2)*LS),L*LS)) if r.random()<.7 else r.choice(lower)) for _ in range(r.randint(2,7)))) if L else []
    macro=i%10==3; proto=i%7==2; multi=i%11==4; spec=i%5==1; malli=i%10==6; schema=i%16==7; goer=i%20==9; jdbc=i%9==5
    al=[(d,f'd{k}') for k,d in enumerate(deps)]
    s=f'(ns {ns}\n  "Namespace {i} of the {ns.split(".")[1]} domain."\n  (:require [clojure.string :as str]\n            [clojure.set :as set]\n            [taoensso.timbre :as log]'
    for d,a in al: s+=f'\n            [{names[d]} :as {a}]'
    if spec: s+='\n            [clojure.spec.alpha :as s]'
    if malli: s+='\n            [malli.core :as m]'
    if schema: s+='\n            [schema.core :as sc]'
    if goer: s+='\n            [clojure.core.async :as a :refer [go go-loop <! >! chan]]'
    if jdbc: s+='\n            [next.jdbc :as jdbc]\n            [honey.sql :as sql]'
    s+=')\n  (:import (java.util UUID Date) (java.time Instant Duration)))\n\n(set! *warn-on-reflection* false)\n\n'
    s+=f'(def ^:private defaults\n  {{:limit {r.randint(10,99)} :offset 0 :retries {r.randint(1,9)} :region "eu-{i%9}" :flags #{{:a :b :f{i}}}\n   :nested {{:timeout-ms {r.randint(100,9999)} :tags ["x" "y" "t{i}"] :kind ::default}}}})\n\n(defonce state (atom {{:id {i} :seen 0}}))\n\n'
    if macro: s+=f'(defmacro with-ctx{i}\n  "Evaluates body with timing context."\n  [[sym opts] & body]\n  \u0060(let [~sym (merge {{:ns {i} :at (System/nanoTime)}} ~opts)\n         r# (do ~@body)]\n     (swap! state update :seen inc)\n     r#))\n\n(defmacro defop{i} [nm args & body]\n  \u0060(defn ~nm ~(str "Operation " nm) ~args\n     (let [t# (System/nanoTime)] (try ~@body (finally (swap! state assoc :last (- (System/nanoTime) t#)))))))\n\n'
    if proto: s+=f'(defprotocol Store{i}\n  "Storage abstraction."\n  (fetch-one [this id] "Fetch by id")\n  (save-one! [this m] "Save")\n  (close-it [this]))\n\n(defrecord MemStore{i} [data opts]\n  Store{i}\n  (fetch-one [_ id] (get @data id))\n  (save-one! [_ m] (swap! data assoc (:id m) m) m)\n  (close-it [_] (reset! data {{}})))\n\n(extend-protocol Store{i}\n  clojure.lang.IPersistentMap\n  (fetch-one [m id] (get m id))\n  (save-one! [m x] (assoc m (:id x) x))\n  (close-it [m] m)\n  nil\n  (fetch-one [_ _] nil)\n  (save-one! [_ x] x)\n  (close-it [_] nil))\n\n(defn mem-store [opts] (->MemStore{i} (atom {{}}) opts))\n\n'
    if multi: s+=f'(defmulti handle "Dispatch on event type" (fn [ev & _] (:type ev)))\n(defmethod handle :created [ev & _] (assoc ev :ok true))\n(defmethod handle :deleted [ev & more] (assoc ev :ok false :more (count more)))\n(defmethod handle :default [ev & _] ev)\n(derive ::special ::general)\n\n'
    if spec: s+=f'(s/def ::id pos-int?)\n(s/def ::name (s/and string? #(< (count %) {r.randint(20,90)})))\n(s/def ::status #{{:new :open :done}})\n(s/def ::amount (s/double-in :min 0 :max 1e6))\n(s/def ::entity (s/keys :req-un [::id ::name] :opt-un [::status ::amount]))\n(s/fdef valid-entity :args (s/cat :e map?) :ret boolean?)\n(defn valid-entity [e] (s/valid? ::entity e))\n\n'
    if malli: s+=f'(def Entity\n  [:map [:id :int] [:name [:string {{:min 1 :max {r.randint(20,90)}}}]]\n   [:status [:enum :new :open :done]] [:lines [:vector [:map [:sku :string] [:qty pos-int?]]]]])\n(def entity-validator (m/validator Entity))\n\n'
    if schema: s+='(sc/defschema Thing {:id sc/Int :name sc/Str (sc/optional-key :tags) [sc/Keyword]})\n(sc/defn describe-thing :- sc/Str [t :- Thing] (str (:id t) ":" (:name t)))\n\n'
    for d,a in al:
        t=info[d]
        if t['multi']: s+=f'(defmethod {a}/handle ::ev{i} [ev & _] (assoc ev :by {i}))\n\n'
        if t['macro']: s+=f'({a}/defop{d} op-{a} [x y]\n  ({a}/with-ctx{d} [c {{:x x}}] (assoc c :y y :n (count (str x)))))\n\n'
        if t['proto'] and not proto and r.random()<.5: s+=f'(defrecord Cached{i}{a} [inner cache]\n  {a}/Store{d}\n  (fetch-one [_ id] (or (get @cache id) ({a}/fetch-one inner id)))\n  (save-one! [_ m] (swap! cache assoc (:id m) m) ({a}/save-one! inner m))\n  (close-it [_] ({a}/close-it inner)))\n\n'
    if goer: s+='(defn pump! [in f]\n  (let [out (chan 8)]\n    (go-loop [n 0]\n      (when-let [v (<! in)]\n        (>! out (f v)) (recur (inc n))))\n    out))\n\n'
    if jdbc: s+=f'(defn find-rows [ds {{:keys [limit status since]}}]\n  (jdbc/execute! ds (sql/format {{:select [:id :name :total] :from [:t{i}]\n                                 :where [:and [:= :status status] [:> :created since]]\n                                 :order-by [[:created :desc]] :limit (or limit 10)}})))\n\n'
    nf=r.randint(9,22); fns=[]
    for k in range(nf):
        f=f'{r.choice("load build check merge calc emit parse index group update".split())}-{r.choice("item total batch line index entry report quote".split())}-{k}'
        prev=r.choice(fns) if fns else None
        ext=[(a,info[d]['fns']) for d,a in al]; e=r.choice(ext) if ext else None
        call=f'({e[0]}/{r.choice(e[1])} x opts)' if e else '(assoc opts :x x)'
        pc=f'({prev} x opts)' if prev else '(merge defaults opts)'
        v=r.randint(0,6)
        b=[f'''  (let [{{:keys [limit retries] :or {{limit {k} retries 3}} :as o}} (merge defaults opts)
        y (if (map? x) (:id x) x)]
    (cond
      (nil? y) o
      (and (number? y) (> y limit)) {call}
      (string? y) (assoc o :s (str/upper-case y) :r retries)
      :else {pc}))''',
f'''  (->> (range (get opts :n {k+3}))
       (map (fn [i] {{:i i :sq (* i i) :k (keyword (str "k" i))}}))
       (filter (fn [m] (even? (:sq m))))
       (reduce (fn [acc {{:keys [i sq k]}}] (update acc k (fnil + 0) (+ i sq))) {{:src ::{f}}})
       (merge (when (:deep opts) {call})))''',
f'''  (try
    (let [r (when (:deep opts) {call})]
      (log/debug "{f} done" {{:x x :r r}})
      (or r {{:status :ok :v x}}))
    (catch IllegalArgumentException e
      (log/error e "bad argument" x) {{:status :error :msg (.getMessage e)}})
    (catch Exception e {{:status :fail :cls (str (class e))}}))''',
f'''  (loop [i 0 acc []]
    (if (< i {r.randint(3,30)})
      (recur (inc i) (if (odd? i) (conj acc [i (str x "-" i)]) acc))
      (-> opts (assoc :items acc) (update :count (fnil inc 0)) (dissoc :tmp))))''',
f'''  (doseq [w (:watchers opts)] (w x))
  (for [a (take 3 (:as opts)) b (:bs opts) :when (not= a b) :let [c [a b]]]
    {{:pair c :id (str (UUID/randomUUID)) :at (Instant/now) :joined (str/join "," c)}})''',
f'''  (case (:mode opts)
    :fast {{:cost {k} :x x}}
    :slow (-> {pc} (assoc :slow? true) (set/rename-keys {{:a :b}}))
    (:none nil) nil
    (throw (ex-info "Unknown mode" {{:mode (:mode opts) :fn '{f} :x x}})))''',
f'''  (let [[a b & more] (if (sequential? x) x [x])
        grouped (group-by (juxt :kind :status) more)
        total (reduce + 0 (keep :amount more))]
    (when-not (:quiet opts) (swap! state update :seen inc))
    {{:a a :b b :total total :groups (into (sorted-map) (map (fn [[k v]] [(str k) (count v)])) grouped)}})'''][v]
        doc=f'\n  "Handles {f.replace("-"," ")} for {ns}.\n\n  Takes x and an options map; returns a map."' if r.random()<.6 else ''
        s+=f'(defn {f}{doc}\n  ([x] ({f} x nil))\n  ([x opts]\n'+b+'))\n\n'; fns.append(f)
    s+=f'(comment\n  ({fns[0]} 1 {{}})\n  @state)\n'
    info.append(dict(macro=macro,multi=multi,proto=proto,fns=fns))
    p=fpath(ns); os.makedirs(os.path.dirname(p),exist_ok=True); open(p,'w').write(s)
libs=open(os.environ.get('GLIBS','/workspace/tools/libs-sel.txt')).read().split()
u='(ns user\n  "Development namespace: loads the whole system."\n  (:require\n   [clojure.repl :refer [doc source]]\n'
u+=''.join(f'   [{l}]\n' for l in libs)+''.join(f'   [{n}]\n' for n in names)
u+='   [clj-reload.core :as reload]))\n\n(defn reset [] (reload/reload))\n\n(def system (atom nil))\n'
os.makedirs(root+'/dev',exist_ok=True); open(root+'/dev/user.clj','w').write(u)
open(root+'/resources/logback.xml','w').write('<configuration><appender name="S" class="ch.qos.logback.core.ConsoleAppender"><encoder><pattern>%msg%n</pattern></encoder></appender><root level="WARN"><appender-ref ref="S"/></root></configuration>\n')
