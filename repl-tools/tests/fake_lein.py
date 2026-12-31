"""Stand-in for `lein`. The project's fake-mode file picks the behaviour:

fail     die as Leiningen does when the project JVM cannot load
baddep   fail to resolve dependencies and hang, as Leiningen 2.13 does
nocider  die only when cider-nrepl is on the command line
slow     listen at once, answer evaluations only after 14 seconds
"""
import os
import socket
import sys
import threading
import time

sys.dont_write_bytecode = True
from clj_nrepl_eval import decode, encode

try:
    with open("fake-mode") as handle:
        mode = handle.read().strip()
except OSError:
    mode = ""

if mode == "fail" or (mode == "nocider" and any("cider-nrepl" in a for a in sys.argv)):
    print('Exception in thread "main" Syntax error compiling at (user.clj:2:1).')
    for _ in range(40):
        print("\tat clojure.lang.Compiler.analyze(Compiler.java:6832)")
    print("Caused by: java.lang.RuntimeException: Unable to resolve symbol: undefined-thing")
    for _ in range(40):
        print("\tat clojure.lang.Util.runtimeException(Util.java:221)")
    print("Subprocess failed (exit code: 1)")
    sys.exit(1)

if mode == "baddep":
    print("Could not find artifact nope:nope:jar:9.9 in clojars (https://repo.clojars.org/)")
    print("Could not resolve dependencies", flush=True)
    time.sleep(120)
    sys.exit(1)

ready_at = time.time() + (14 if mode == "slow" else 0)
server = socket.socket()
server.bind(("127.0.0.1", 0))
server.listen(64)
print(f"nREPL server started on port {server.getsockname()[1]} on host 127.0.0.1", flush=True)


def serve(connection):
    try:
        decode(connection.makefile("rb"))
        time.sleep(max(0, ready_at - time.time()))
        connection.sendall(encode({"status": ["done"]}))
    except (EOFError, OSError):
        pass
    connection.close()


server.settimeout(120)
while True:
    threading.Thread(target=serve, args=(server.accept()[0],), daemon=True).start()
