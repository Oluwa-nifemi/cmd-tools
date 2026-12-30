/**
 *   Copyright (c) Rich Hickey. All rights reserved.
 *   The use and distribution terms for this software are covered by the
 *   Eclipse Public License 1.0 (http://opensource.org/licenses/eclipse-1.0.php)
 *   which can be found in the file epl-v10.html at the root of this distribution.
 *   By using this software in any fashion, you are agreeing to be bound by
 * 	 the terms of this license.
 *   You must not remove this notice, or any other, from this software.
 **/

package clojure.lang;

final public class Volatile implements IDeref {
{ if(img.Trace.BUILD) img.Trace.made(this); }

volatile Object val;

public Volatile(Object val){
  this.val = val;
}

public Object deref() {
  return val;
}

public Object reset(Object newval) {
	if(img.Trace.BUILD) img.Trace.changed(this);
  return this.val = newval;
}

}
