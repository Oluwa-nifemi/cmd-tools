---
name: cw
description: Watch a GitHub Actions run by repo + workflow name. Resolves the latest run of a named workflow on the current (or given) branch and detaches by default to tail it via `gh run watch` (pass `--fg` to stay attached, e.g. in T3 background terminals).
user-invocable: false
---

# cw (CI watch)

A standalone bash script that wraps `gh run watch` with workflow-name resolution. Given a repo alias (or an inferred repo) and a workflow-name substring, it finds the latest run on the target branch and tails it, then sends a macOS notification on completion.

## How it works

1. Resolves the repo: from a `CW_REPO_ALIASES` entry, an explicit `owner/repo`, or the `origin` remote of the current git directory (`git remote get-url`, no network). Only when there is no `origin` does it fall back to `gh repo view`.
2. Resolves the workflow: case-insensitive substring match against `gh workflow list`. If multiple match, prints them and exits non-zero.
3. Resolves the branch: `-b <branch>` flag, or current git branch.
4. Fetches the latest run for that workflow + branch via `gh run list`.
5. Detaches into the background by default (logging to `${CW_STATE_DIR:-/tmp/cw-state}/cw-*.log`, printing the PID and run URL, and exiting `0`), then tails the run via `gh run watch --exit-status` and notifies via `terminal-notifier`. Pass `--fg` to stay attached in the foreground and exit with the run's status.

It also accepts a full GitHub Actions run URL or a bare numeric run ID for backward compatibility (both also detach by default unless `--fg` is passed).

## Foreground mode (`--fg`) — required in T3 background terminals

`cw` detaches by default after resolving the run, so the launcher process exits `0` immediately. When running `cw` inside `t3_terminal_start` (or any wrapper waiting for process exit and completion notices), **always pass `--fg`** so the terminal stays alive until CI finishes and exits with the run's exit code.

Without `--fg`, check detached watchers with `cw --status` (and clear them with `cw --clear-status`).

## Setup

```bash
# Add to PATH
export PATH="$HOME/Documents/work/cmd-tools/ciwatch:$PATH"

# Configure repo aliases (space-separated alias:owner/repo pairs)
export CW_REPO_ALIASES="api:myorg/api front:myorg/web py:myorg/monorepo"
```

## Usage

```bash
cw py ai_agents              # latest run of workflow matching "ai_agents" in py alias on current branch
cw api deploy -b main        # latest "deploy" workflow run on main
cw front ci                  # latest CI Checks run on current branch in front alias
cw                           # (inside a git repo) requires action arg, infers repo
cw https://github.com/.../runs/123        # watch by URL (detaches by default)
cw 12345                                  # watch by run id (repo inferred from cwd; detaches by default)
cw --fg py ai_agents                      # stay attached in foreground (required in T3 background terminals)
cw --fg https://github.com/.../runs/123   # watch by URL in foreground
cw --status                               # list background and recent runs
cw --clear-status                         # clear tracked run state
```

## Requirements

- `gh` (authenticated)
- `jq`
- `terminal-notifier` (macOS)

`gh` authenticates with its own `gh auth login` credential by default. Set
`CI_WATCH_GH_TOKEN` only when you want a narrower CI-scoped token in place of it;
if GitHub rejects that token, cw warns and falls back to the `gh auth login`
credential rather than failing. Repo inference never needs the token: it reads the
`origin` remote locally, so a stale token can't masquerade as a cwd problem.
