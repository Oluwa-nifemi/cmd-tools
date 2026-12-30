#!/usr/bin/env python3
"""Compares every var of every namespace after an image start and after a source start.
usage: vars.py LEINLAUNCH CLJ-IMAGE PROJECT    (LEIN_HOME, LEINLAUNCH_CACHE, CLJ_IMAGE_CACHE as for the build of the image)"""
import sys,os,re,collections
H=os.path.dirname(os.path.abspath(__file__)); args=sys.argv[1:4]; sys.argv=[H+'/../fullstart/test.py']+args
g={'__file__':sys.argv[0],'__name__':'x'}; exec(compile(open(sys.argv[0]).read().rsplit('\ntry: main()',1)[0],'test.py','exec'),g)
D='''(do (with-open [w (clojure.java.io/writer "%s")] (binding [*out* w *print-length* nil] (doseq [n (sort-by ns-name (all-ns)) [s v] (sort-by key (ns-interns n)) :let [m (meta v)]] (prn (str v) (:line m) (:column m) (:file m) (str (:arglists m)) (hash (:doc m)) (boolean (:macro m)) (boolean (:private m)) (bound? v) (sort (map str (keys m))))))) :ok)'''
L=[]
for i in (True,False):
    s=g['Repl'](i); f='/tmp/vars-%s'%('image' if i else 'source'); r=s.ev(D%f); u=g['units'](s); s.close(); assert r==':ok',r; print(f,u); L.append({x.split('" ',1)[0][1:]:x for x in open(f)})
a,b=L; proxy=[k for k in set(a)^set(b) if '.proxy$' in k]; other=[k for k in set(a)^set(b) if '.proxy$' not in k]; # generated numbers differ in every run: x__123__auto__ and the pathcache vars of specter
norm=lambda x:re.sub(r'(?<=__)\d+(?=__auto)|(?<=G__)\d+|(?<=p\d__)\d+|(?<=[a-z])\d{4,}(?=[\] ])','',x); numbered=[k for k in other if 'pathcache' in k]; other=[k for k in other if 'pathcache' not in k]
diff=[k for k in a if k in b and norm(a[k])!=norm(b[k])]
print('%d vars from source; missing or extra: %d proxy class vars, %d generated pathcache vars, %d others; different: %d'%(len(b),len(proxy),len(numbered),len(other),len(diff)))
print('by namespace:',collections.Counter(k.split('/')[0] for k in diff).most_common(20))
for k in (other+diff)[:12]: print('  image ',a.get(k,'-').strip()[:300],'\n  source',b.get(k,'-').strip()[:300])
sys.exit(bool(other or diff))
