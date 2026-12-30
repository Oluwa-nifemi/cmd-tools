# Measuring

- `full.sh WORKDIR [RUNS]`: builds this checkout, generates the project (1000 application namespaces, 959 of libraries, 830 class path entries, a dev/user.clj that
  requires them all) and times plain lein and every kind of start, RUNS (3) times each. About 50 minutes, 8 GB of disk.
- `memory.py WORKDIR [RUNS]`, afterwards: memory of the REPL, of the keeper process behind it and of a build; CPU time of an idle keeper.
- `profile.py WORKDIR ASPROF_DIR [RUNS]`, afterwards: where the time of an image start goes. ASPROF_DIR is an unpacked async-profiler 4.x.
- `bench.py -n N -d PROJECT -- COMMAND ...`: any command that starts an nREPL and writes PROJECT/.nrepl-port. The time runs from the start of the process to
  the answer to (+ 1 2). It then checks how many namespaces are loaded.

Nothing else may run meanwhile. The raw logs of the newest version are in ../logs.
