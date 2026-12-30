import subprocess,json,sys,time,os
jar,proj,xdg,xmx=sys.argv[1:5]
env=dict(os.environ,XDG_CACHE_HOME=xdg,JAVA_TOOL_OPTIONS=xmx+" "+os.environ.get("JAVA_TOOL_OPTIONS",""))
p=subprocess.Popen(["java","-jar",jar] if jar.endswith(".jar") else [jar],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,env=env)
t=time.time()
b=json.dumps({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"rootUri":"file://"+os.path.abspath(proj),"capabilities":{}}}).encode()
p.stdin.write(b"Content-Length: %d\r\n\r\n"%len(b)+b);p.stdin.flush()
while True:
    h=p.stdout.readline()
    if not h: break
    if h.lower().startswith(b"content-length"):
        n=int(h.split(b":")[1]); 
        while p.stdout.readline().strip(): pass
        m=json.loads(p.stdout.read(n))
        if m.get("id")==1 or "howMessage" in m.get("method",""): print("%.1f s"%(time.time()-t),json.dumps(m)[:400])
print("exit code",p.wait(),"%.1f s"%(time.time()-t))
