package clojure.lang;

/** Root value of a var whose fn has not been instantiated yet. Never leaves Var. */
final class LazyRoot {
  final LzUnit unit; final int i;
  LazyRoot(LzUnit unit, int i) { this.unit = unit; this.i = i; }
}
