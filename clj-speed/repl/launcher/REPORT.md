# w1-launch

Works; combine it. Plan format, hooks, checks, fallbacks, differences, holes: README.md.

## Measured (small fixture, /workspace/bench/small, 2 cores, -Xmx3g added to my copy sp/; script measure.sh, log measure.log)
bench.py -n 3, start to (+ 1 2):
- lein repl :headless: 29.20 s median (32.13, 27.17, 29.20)
- leinlaunch repl :headless (hit): 19.79 s (19.79, 19.74, 21.01)
- one miss: 30.92 s
Process start to exec of java on a hit (LEINLAUNCH_EXEC=/bin/true, 830 entries, 1659 stamps, 10 runs): 7.5 ms median, 14.0 max.
Here: lein version 0.86 s, lein classpath 5.50 s.
Not run on the 1000-namespace project (bench/big).

## Tests
sh test.sh (no lock): 46 ok, FAIL=0 (t.log): miss on each input change, fallback cases, second worktree, concurrent cold/warm launches, truncated/tampered plan, replaced SNAPSHOT jar, git commit, hooks.
Not tested: /etc/leiningen, trusted-plugin success path, :java-agents.
