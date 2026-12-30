/**
 *   Copyright (c) Rich Hickey. All rights reserved.
 *   The use and distribution terms for this software are covered by the
 *   Eclipse Public License 1.0 (http://opensource.org/licenses/eclipse-1.0.php)
 *   which can be found in the file epl-v10.html at the root of this distribution.
 *   By using this software in any fashion, you are agreeing to be bound by
 * 	 the terms of this license.
 *   You must not remove this notice, or any other, from this software.
 **/

/* rich Aug 21, 2007 */

package clojure.lang;

import java.lang.ref.Reference;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.net.URLClassLoader;
import java.net.URL;
import java.lang.ref.ReferenceQueue;
import java.lang.ref.SoftReference;

public class DynamicClassLoader extends URLClassLoader{
HashMap<Integer, Object[]> constantVals = new HashMap<Integer, Object[]>();
static ConcurrentHashMap<String, Reference<Class>>classCache =
        new ConcurrentHashMap<String, Reference<Class> >();

static final URL[] EMPTY_URLS = new URL[]{};

static final ReferenceQueue rq = new ReferenceQueue();

public DynamicClassLoader(){
    //pseudo test in lieu of hasContextClassLoader()
	super(EMPTY_URLS,(Thread.currentThread().getContextClassLoader() == null ||
                Thread.currentThread().getContextClassLoader() == ClassLoader.getSystemClassLoader())?
                Compiler.class.getClassLoader():Thread.currentThread().getContextClassLoader());
}

public DynamicClassLoader(ClassLoader parent){
	// (.getClassLoader of a class of the image)
	super(EMPTY_URLS, img.Img.visible(parent));
}

public Class defineClass(String name, byte[] bytes, Object srcForm){
	java.util.Set<String> keep = img.Img.keep;
	if(keep != null && keep.contains(name))
		// an edited file whose type definitions are unchanged: its compiled dependents link to the class in the image
		try { return Class.forName(name, false, img.Img.deltaLoader != null ? img.Img.deltaLoader : img.Img.appLoader); } catch(ClassNotFoundException e) { }
	img.Img.defined(name);
	Util.clearCache(rq, classCache);
	if(!resolvedLinkedTypes)
		// not for a class that may itself be one of these names: a loader cannot define what it has looked up elsewhere
		if(name.startsWith("clojure.lang"))
			resolvedLinkedTypes = true;
		else
			resolveLinkedTypes();
	Class c = defineClass(name, bytes, 0, bytes.length);
    classCache.put(name, new SoftReference(c,rq));
    return c;
}

// The types that nearly every generated class names in a field or method signature. A class of a new loader that links to
// clojure.lang or java.lang members makes the JVM check that both loaders mean the same class by each such name. As long as
// this loader has not looked a name up itself, the JVM records a loader constraint, in a per-name list of all such loaders
// that it searches linearly: quadratic in the number of loaders, one per evaluated top-level form. Looking the names up
// first gives the same classes and leaves nothing to record.
static final String[] LINKED_TYPES = {"java.lang.Object", "java.lang.String", "java.lang.Class", "java.lang.ClassLoader",
	"java.util.Iterator", "java.util.Collection", "java.util.Set", "clojure.lang.Var", "clojure.lang.Keyword",
	"clojure.lang.ISeq", "clojure.lang.IPersistentMap", "clojure.lang.IPersistentCollection",
	"clojure.lang.IPersistentVector", "clojure.lang.IMapEntry"};
private volatile boolean resolvedLinkedTypes;

private void resolveLinkedTypes(){
	for(String n : LINKED_TYPES)
		try { Class.forName(n, false, this); } catch(ClassNotFoundException e) { }
	resolvedLinkedTypes = true;
}

static Class<?> findInMemoryClass(String name) {
    Reference<Class> cr = classCache.get(name);
	if(cr != null)
		{
		Class c = cr.get();
        if(c != null)
            return c;
		else
	        classCache.remove(name, cr);
		}
	return null;
}

protected Class<?>findClass(String name) throws ClassNotFoundException {
	Class c = findInMemoryClass(name);
	if (c != null)
		return c;
	else
		return super.findClass(name);
}

protected synchronized Class<?> loadClass(String name, boolean resolve) throws ClassNotFoundException {
	Class c = findLoadedClass(name);
	if (c == null) {
		c = findInMemoryClass(name);
		if (c == null)
			c = super.loadClass(name, false);
    }
	if (resolve)
		resolveClass(c);
	return c;
}

public void registerConstants(int id, Object[] val){
	constantVals.put(id, val);
}

public Object[] getConstants(int id){
	return constantVals.get(id);
}

public void addURL(URL url){
	super.addURL(url);
}

}
