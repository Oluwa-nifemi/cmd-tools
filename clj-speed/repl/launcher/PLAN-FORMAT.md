# Plan file, format 1

The file that leinlaunch hands to an image tool ("--plan PLANFILE"). **The format is 1 and stays 1.** try-first-start-1 wrote 2 in the
header by mistake: the number was raised to retire old plans, and the records did not change. That counter is now part of the key only.
Plans that say 2 are never read again by the launcher from try-first-start-2 on, so a reader need not accept them. (Accepting both 1 and 2 is safe.)

Lines are `KIND<TAB>FIELD<TAB>FIELD...`, one record each. In a field, backslash, TAB, newline and CR are written \\ \t \n \r.
Separate the first two words of the header with a TAB as well. **Skip records whose kind you do not know, and extra fields at the end.**
A record may be added under format 1; the number changes only if a reader that skips the unknown would start something wrong.

## What a reader must use
| record | do |
|---|---|
| leinlaunch-plan 1 | first line; refuse another number |
| cwd DIR | working directory of the JVM |
| arg A | argv in order, argv[0] = java command (looked up on PATH unless it has a slash). @CP@ = class path, @INIT@ = init file |
| cp E | one class path entry each, in order; relative ones are relative to cwd |
| init PATH TEXT | write TEXT to a fresh private file with PATH replaced by that file's name; use it for @INIT@ |
| setenv K V, unsetenv K | change the CURRENT environment; already applied when the launcher started you |
| end H | last line; without it the file is incomplete |

## What a reader must ignore (the launcher's own; all of them have been in plans since milestone 02)
| record | meaning | why the reader does nothing |
|---|---|---|
| key H | hash of all inputs, includes the project's path | checked by the launcher before it calls you |
| root DIR | the project directory (cwd may be below it) | used to move a plan to another worktree. It is this worktree's own root, already moved. May be read for display |
| relkey H | the same hash without the project's path; equal in sibling worktrees with equal inputs | finds a sibling's plan. Not an image key: it also changes with inputs that do not matter to an image |
| jdk H | identity of the JDK that lein would use (java binary, release file) | already checked. An image must still key on its own look at the JDK |
| pom PATH TEXT | pom.properties as lein wrote it (TEXT has been there since milestone 02) | the launcher writes the file itself, with the current git revision, before it calls you |
| stamp KIND PATH VALUE | must still match: file = size:mtime:ctime:inode, or dir, or missing; tree = hash of those below a directory | all were just checked. Do not compare or parse VALUE; it may change its form |
| day N | valid on UTC day N only (SNAPSHOT dependencies) | already checked |

Ask `leinlaunch plan repl :headless` for the path before you read a plan by hand: that call does the checks. When the launcher calls you, it has.

## How the launcher calls an image tool
`TOOL check PLAN IMAGEDIR` (exit 0: a usable image exists; else one line on stderr says why), `TOOL start PLAN IMAGEDIR` (exec, never returns),
`TOOL build PLAN IMAGEDIR` (in the background, low priority, one at a time per IMAGEDIR). cwd and environment are the plan's in all three.
On a managed Mac each launch of a newly built native program can wait for seconds, so a tool should be a script that runs only system programs and java.
