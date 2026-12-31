(ns kondo-inc.codec
  "Tagged binary form of plain Clojure data, and a process-independent 64-bit hash.
  Both are written by hand: the native binary has no eval or reflection, and
  rebuilt maps must iterate exactly as the originals did."
  (:import [clojure.lang BigInt IPersistentMap IPersistentSet IPersistentVector IRecord ISeq
            Keyword PersistentArrayMap PersistentHashMap PersistentHashSet PersistentList
            Ratio Symbol]
           [java.nio.charset StandardCharsets]
           [java.util ArrayList Arrays HashMap]))

(set! *warn-on-reflection* true)

(definterface IOut
  (u8 [^long b] "one byte")
  (varint [^long n] "unsigned LEB128")
  (raw [^bytes b] "bytes as they are")
  (result [] "what was written"))

(deftype Out [^:unsynchronized-mutable ^bytes buf ^:unsynchronized-mutable ^long pos]
  IOut
  (u8 [_ b]
    (when (== pos (alength buf))
      (set! buf (Arrays/copyOf buf (* 2 (alength buf)))))
    (aset buf pos (unchecked-byte b))
    (set! pos (inc pos)))
  (varint [this n]
    (loop [n n]
      (if (zero? (bit-and n -128))
        (.u8 this n)
        (do (.u8 this (bit-or (bit-and n 127) 128))
            (recur (unsigned-bit-shift-right n 7))))))
  (raw [_ b]
    (let [end (+ pos (alength b))]
      (when (> end (alength buf))
        (set! buf (Arrays/copyOf buf (int (max end (* 2 (alength buf)))))))
      (System/arraycopy b 0 buf pos (alength b))
      (set! pos end)))
  (result [_] (Arrays/copyOf buf pos)))

;; tags
(def ^:const NIL 0)
(def ^:const TRUE 1)
(def ^:const FALSE 2)
(def ^:const LONG 3)
(def ^:const INT 4)
(def ^:const DOUBLE 5)
(def ^:const CHAR 6)
(def ^:const BIGINT 7)
(def ^:const RATIO 8)
(def ^:const STR 9)
(def ^:const UTF16 10)
(def ^:const SYM 11)
(def ^:const KW 12)
(def ^:const REF 13)
(def ^:const VEC 14)
(def ^:const LIST 15)
(def ^:const SET 16)
(def ^:const AMAP 17)
(def ^:const HMAP 18)
(def ^:const BIGINTEGER 19)

(defn- unsupported [x]
  (let [c (.getName (class x))]
    (throw (ex-info (str "cannot encode " c) {:class c}))))

(defn- zigzag ^long [^long n] (bit-xor (bit-shift-left n 1) (bit-shift-right n 63)))
(defn- unzigzag ^long [^long n] (bit-xor (unsigned-bit-shift-right n 1) (- (bit-and n 1))))

(defn- lone-surrogate? [^String s]
  (let [n (.length s)]
    (loop [i 0]
      (cond (>= i n) false
            (not (Character/isSurrogate (.charAt s i))) (recur (inc i))
            (and (Character/isHighSurrogate (.charAt s i))
                 (< (inc i) n)
                 (Character/isLowSurrogate (.charAt s (inc i)))) (recur (+ i 2))
            :else true))))

(defn- ref!
  "Writes a back reference if x was written before."
  [^Out o ^HashMap seen x]
  (when-let [i (.get seen x)]
    (.u8 o REF)
    (.varint o (long i))
    true))

(defn- intern! [^HashMap seen x]
  (.put seen x (.size seen)))

(defn- enc-str [^Out o ^HashMap seen ^String s]
  (when-not (ref! o seen s)
    ;; UTF-8 cannot carry a lone surrogate, so such strings go as chars
    (if (lone-surrogate? s)
      (do (.u8 o UTF16)
          (.varint o (.length s))
          (dotimes [i (.length s)] (.varint o (int (.charAt s i)))))
      (let [b (.getBytes s StandardCharsets/UTF_8)]
        (.u8 o STR)
        (.varint o (alength b))
        (.raw o b)))
    (intern! seen s)))

(declare enc)

(defn- enc-named [^Out o ^HashMap seen x tag ns nm]
  (when-not (ref! o seen x)
    (.u8 o tag)
    (if ns (enc-str o seen ns) (.u8 o NIL))
    (enc-str o seen nm)
    (intern! seen x)))

(defn- enc-all [^Out o ^HashMap seen tag n coll]
  (.u8 o tag)
  (.varint o (long n))
  (reduce (fn [_ x] (enc o seen x) nil) nil coll))

(defn- enc [^Out o ^HashMap seen x]
  (cond
    (nil? x) (.u8 o NIL)
    (instance? Keyword x) (enc-named o seen x KW (namespace x) (name x))
    (instance? String x) (enc-str o seen x)
    (instance? Symbol x) (enc-named o seen x SYM (namespace x) (name x))
    (instance? Long x) (do (.u8 o LONG) (.varint o (zigzag (long x))))
    (instance? Integer x) (do (.u8 o INT) (.varint o (zigzag (long x))))
    (instance? Boolean x) (.u8 o (if x TRUE FALSE))
    (instance? IPersistentMap x)
    (let [tag (cond (instance? PersistentArrayMap x) AMAP
                    (instance? PersistentHashMap x) HMAP
                    :else (unsupported x))]
      (.u8 o tag)
      (.varint o (count x))
      (reduce-kv (fn [_ k v] (enc o seen k) (enc o seen v) nil) nil x))
    (instance? IPersistentVector x) (enc-all o seen VEC (count x) x)
    (instance? IPersistentSet x)
    (if (instance? PersistentHashSet x)
      (enc-all o seen SET (count x) x)
      (unsupported x))
    (or (instance? ISeq x) (instance? PersistentList x)) (enc-all o seen LIST (count x) x)
    (instance? Double x) (let [bits (Double/doubleToRawLongBits x)]
                           (.u8 o DOUBLE)
                           (.varint o bits))
    (instance? Character x) (do (.u8 o CHAR) (.varint o (int (.charValue ^Character x))))
    (instance? BigInt x) (do (.u8 o BIGINT) (enc-str o seen (str x)))
    (instance? java.math.BigInteger x) (do (.u8 o BIGINTEGER) (enc-str o seen (str x)))
    (instance? Ratio x) (do (.u8 o RATIO)
                            (enc-str o seen (str (.numerator ^Ratio x)))
                            (enc-str o seen (str (.denominator ^Ratio x))))
    :else (unsupported x)))

(defn encode
  "x as bytes. Metadata is dropped."
  ^bytes [x]
  (let [o (Out. (byte-array 256) 0)]
    (enc o (HashMap.) x)
    (.result o)))

(definterface IIn
  (u8 [] "next byte")
  (varint [] "unsigned LEB128")
  (utf8 [^long n] "next n bytes as a string"))

(deftype In [^bytes buf ^:unsynchronized-mutable ^long pos]
  IIn
  (u8 [_]
    (let [b (aget buf pos)]
      (set! pos (inc pos))
      (bit-and (long b) 255)))
  (varint [this]
    (loop [n 0 shift 0]
      (let [b (long (.u8 this))]
        (if (< b 128)
          (bit-or n (bit-shift-left b shift))
          (recur (bit-or n (bit-shift-left (bit-and b 127) shift)) (+ shift 7))))))
  (utf8 [_ n]
    (let [s (String. buf (int pos) (int n) StandardCharsets/UTF_8)]
      (set! pos (+ pos n))
      s)))

(defn- remember [^ArrayList seen x]
  (.add seen x)
  x)

(defn- dec1 [^In in ^ArrayList seen]
  (let [tag (long (.u8 in))]
    (case tag
      0 nil
      1 true
      2 false
      3 (Long/valueOf (unzigzag (.varint in)))
      4 (Integer/valueOf (int (unzigzag (.varint in))))
      5 (Double/valueOf (Double/longBitsToDouble (.varint in)))
      6 (Character/valueOf (char (.varint in)))
      7 (bigint (java.math.BigInteger. ^String (dec1 in seen)))
      19 (java.math.BigInteger. ^String (dec1 in seen))
      8 (let [n (java.math.BigInteger. ^String (dec1 in seen))
              d (java.math.BigInteger. ^String (dec1 in seen))]
          (Ratio. n d))
      9 (remember seen (.utf8 in (.varint in)))
      10 (let [n (.varint in)
               cs (char-array n)]
           (dotimes [i n] (aset cs i (char (.varint in))))
           (remember seen (String. cs)))
      11 (let [ns (dec1 in seen)
               nm (dec1 in seen)]
           (remember seen (Symbol/intern ns nm)))
      12 (let [^String ns (dec1 in seen)
               ^String nm (dec1 in seen)]
           (remember seen (Keyword/intern ns nm)))
      13 (.get seen (int (.varint in)))
      14 (let [n (.varint in)]
           (loop [i 0 v (transient [])]
             (if (< i n)
               (recur (inc i) (conj! v (dec1 in seen)))
               (persistent! v))))
      15 (let [n (.varint in)
               l (ArrayList. (int n))]
           (dotimes [_ n] (.add l (dec1 in seen)))
           (if (zero? n) () (PersistentList/create l)))
      16 (let [n (.varint in)]
           (loop [i 0 s (transient #{})]
             (if (< i n)
               (recur (inc i) (conj! s (dec1 in seen)))
               (persistent! s))))
      17 (let [n (* 2 (.varint in))
               a (object-array n)]
           (dotimes [i n] (aset a i (dec1 in seen)))
           (PersistentArrayMap. a))
      18 (let [n (.varint in)]
           (loop [i 0 m (transient PersistentHashMap/EMPTY)]
             (if (< i n)
               (let [k (dec1 in seen)
                     v (dec1 in seen)]
                 (recur (inc i) (assoc! m k v)))
               (persistent! m))))
      (throw (ex-info "bad tag" {:kondo-inc/corrupt true :tag tag})))))

(defn decode
  "The value encoded at b, or in the len bytes of b from off."
  ([^bytes b] (dec1 (In. b 0) (ArrayList.)))
  ([^bytes b off len]
   (dec1 (In. (Arrays/copyOfRange b (int off) (int (+ (long off) (long len)))) 0) (ArrayList.))))

;;;; hashing

(set! *unchecked-math* true)

(defn- mix
  "splitmix64 finaliser."
  ^long [^long z]
  (let [z (* (bit-xor z (unsigned-bit-shift-right z 30)) -4658895280553007687)
        z (* (bit-xor z (unsigned-bit-shift-right z 27)) -7723592293110705685)]
    (bit-xor z (unsigned-bit-shift-right z 31))))

(defn- chars-hash ^long [^String s]
  (let [n (.length s)]
    (loop [i 0 h -3750763034362895579]
      (if (< i n)
        (recur (inc i) (* (bit-xor h (long (int (.charAt s i)))) 1099511628211))
        (mix (+ h n))))))

(defn- tagged ^long [^long tag ^long h]
  (mix (+ h (* tag -7046029254386353131))))

(declare hash*)

(defn- ordered ^long [^long tag coll]
  (tagged tag (long (reduce (fn [^long h x] (mix (+ (* h 6364136223846793005) (hash* x))))
                            (count coll)
                            coll))))

(defn- hash* ^long [x]
  (cond
    (nil? x) (tagged NIL 0)
    (instance? Keyword x) (tagged KW (+ (* 31 (if-let [n (namespace x)] (chars-hash n) 0))
                                        (chars-hash (name x))))
    (instance? String x) (tagged STR (chars-hash x))
    (instance? Symbol x) (tagged SYM (+ (* 31 (if-let [n (namespace x)] (chars-hash n) 0))
                                        (chars-hash (name x))))
    (or (instance? Long x) (instance? Integer x)) (tagged LONG (long x))
    (instance? Boolean x) (tagged (if x TRUE FALSE) 0)
    (and (instance? IPersistentMap x) (not (instance? IRecord x)))
    (tagged HMAP (long (reduce-kv (fn [^long h k v]
                                    (+ h (mix (+ (* (hash* k) -4265267296055464877) (hash* v)))))
                                  (count x)
                                  x)))
    (instance? IPersistentVector x) (ordered VEC x)
    (instance? IPersistentSet x)
    (tagged SET (long (reduce (fn [^long h e] (+ h (mix (hash* e)))) (count x) x)))
    (or (instance? ISeq x) (instance? PersistentList x)) (ordered VEC x)
    (instance? Double x) (tagged DOUBLE (Double/doubleToLongBits x))
    (instance? Character x) (tagged CHAR (int (.charValue ^Character x)))
    (or (instance? BigInt x) (instance? java.math.BigInteger x))
    (if (< (.bitLength (biginteger x)) 64)
      (tagged LONG (long x))
      (tagged BIGINT (chars-hash (str x))))
    (instance? Ratio x) (tagged RATIO (chars-hash (str x)))
    :else (unsupported x)))

(defn h64
  "Structural hash of x, the same in every process and for every map or set
  iteration order; vectors and seqs with equal elements hash alike. Never 0."
  ^long [x]
  (let [h (hash* x)]
    (if (zero? h) 1 h)))
