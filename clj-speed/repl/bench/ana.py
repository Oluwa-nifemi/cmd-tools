
import re,collections,sys,glob
for f in sorted(glob.glob('/tmp/st[0-9].txt')):
    th=collections.Counter(); main=[]
    for l in open(f,errors='replace'):
        s,n=l.rsplit(' ',1); n=int(n); fr=s.split(';'); th[re.sub(r'\d+|#\S*','N',fr[0])[:40]]+=n
        if any('img/Boot.main' in x or 'img.Boot.main' in x for x in fr[:12]): main.append((fr,n))
    tot=sum(n for _,n in main); print('\n##',f,'threads',th.most_common(9),'main',tot)
    leaf=collections.Counter(); incl=collections.Counter(); unit=collections.Counter()
    for fr,n in main:
        leaf[fr[-1]]+=n
        for x in set(fr): incl[x]+=n
        u=[x for x in fr if '__init' in x]
        if u: unit[re.sub(r'__init.*','',u[-1])]+=n
    print('LEAF',[(a[:70],round(100*b/tot,1)) for a,b in leaf.most_common(45)])
    if f.endswith('st1.txt'):
        print('INCL',[(a[:80],round(100*b/tot,1)) for a,b in incl.most_common(170) if '__init' not in a])
        print('UNIT SELF',[(a,round(100*b/tot,1)) for a,b in unit.most_common(40)])
        app=sum(b for a,b in unit.items() if a.startswith('acme')); print('app',100*app/tot,'libs',100*(sum(unit.values())-app)/tot,'other',100*(tot-sum(unit.values()))/tot)
