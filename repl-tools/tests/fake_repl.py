"""Stand-in for an nREPL: listens on a loopback port in its own session.

usage: fake_repl.py listen PORTFILE [selfclient] | client PORT

selfclient: also connect to itself from a child in the same process group, as
the terminal client of `lein repl` does.
"""
import os
import socket
import subprocess
import sys
import time

if sys.argv[1] == "listen":
    try:
        os.setsid()
    except OSError:
        pass
    server = socket.socket()
    server.bind(("127.0.0.1", 0))
    server.listen(64)
    with open(sys.argv[2] + ".tmp", "w") as handle:
        handle.write(str(server.getsockname()[1]))
    os.replace(sys.argv[2] + ".tmp", sys.argv[2])
    if sys.argv[3:] == ["selfclient"]:
        subprocess.Popen([sys.executable, __file__, "client", str(server.getsockname()[1])],
                         stdout=subprocess.DEVNULL)
    held = []
    server.settimeout(180)
    deadline = time.time() + 180
    while time.time() < deadline:
        held.append(server.accept()[0])
else:
    client = socket.create_connection(("127.0.0.1", int(sys.argv[2])), 5)
    print("connected", flush=True)
    time.sleep(180)
