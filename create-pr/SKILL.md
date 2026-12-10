---
name: create-pr
description: Open a GitHub pull request with a focused, why-first description written in first-person singular (I, not we). Use when the user asks to create/open/raise a PR (draft or ready), to write or rewrite a PR description or body, or to push a branch and open a PR.
---

# Create PR

Open a PR whose description explains why the change exists and what was built, in plain language. Write for a colleague skimming their review queue who wants to know the situation, the approach, and what the pieces are, without reading the diff first.

## Modes

- **Review (default):** `$create-pr` prepares the proposed title and full description, shows them in chat, and waits for explicit approval before committing, pushing, or creating the PR. For a stack, show every proposed title, base, and description together. Apply requested edits and show the revised text before publishing.
- **Go:** `$create-pr --go` runs the same preparation and checks, then creates the PR without showing the proposed description or waiting for description approval. Required checks, permissions, and unresolved blockers still apply.

These modes also apply when updating an existing PR description. Review mode previews the full replacement and waits for approval before updating GitHub. Go mode applies it directly. A request to write a description alone never authorizes commits, pushes, or PR creation.

## Non-negotiable rules

1. **Why, then what you built.** Start with the situation or problem. Complete the problem-to-solution story before any sections: what fails today, why it matters, and how the PR addresses it. Then name the pieces at a useful level of abstraction. Do not narrate the diff line by line, but do tell the reader what's actually in the PR. A description that only explains motivation without saying what was built is as bad as one that only lists files.
2. **No slop.** No AI vocabulary (crucial, leverage, enhance, foster, utilize, facilitate, streamline, comprehensive, robust). No puffery, no sycophancy, no filler phrases ("in order to", "it is important to note"). No em dashes. Use periods or commas only. No synonym cycling. Prefer plain words. Say "use" not "utilize", "help" not "facilitate", "many" not "numerous".
3. **No verification section.** Never add "Verification", "Testing", "Checks", or any passing-tests/lint/CI report. CI reports itself.
4. **No out-of-scope section unless asked.** Omit "Out of scope", "Deferred", "Future work", "Follow-ups" unless the user explicitly asks, or scope was a genuinely contested decision a reviewer must know about.
5. **Write like a person talking to a colleague.** Short, ordinary sentences. Use first-person singular: "I", "me", and "my", not "we", "us", or "our". Use the names the team says out loud. No literary constructions, no words picked to sound impressive. If you wouldn't say it at someone's desk, rewrite it.

Also: no generated-by footers, no `Co-Authored-By` trailers, no emoji labels, and no self-praise.

## Structure

A good PR description starts with the situation and approach. Explain what exists today, why that is a problem, and how the PR addresses it. This opening should stand on its own. Do not state the problem, add a label, and then restart with "This PR fixes that case."

Follow the opening with concrete bullets when they help a reviewer understand what was built. Do not add a heading or label just to introduce the bullets. Each bullet is one short line that names a piece at the level a teammate would say out loud. Say what it is, not how it works. Leave out function names, header names, status codes, state transitions, and config values unless the reviewer must act on them. Keep each bullet focused on one useful idea. Use prose when the change is one cohesive thing that does not need a list.

Include tradeoffs, surprising decisions, and dependencies when the reviewer needs them to understand or act on the change. A harmless behavior change that the diff already shows does not count. If nothing like that applies, stop after the two parts above.

Do not mention that a PR is stacked on another PR. GitHub already shows the base branch.

Size the description to the ideas a reviewer needs, not the file count. Keep small changes brief. Include enough context to review larger changes without forcing a fixed sentence or bullet count.

Add sections only when the PR contains distinct concerns that are easier to review separately. Use short bold labels, not Markdown headings. Do not add generic labels such as **What changed**. Separate main behavior, shared infrastructure, and local tooling only when the split improves the description. It is fine to fold them together.

After drafting, reread the full description as one story. Check that the opening flows into the details and related points stay together. Remove every label that does not separate genuinely different concerns. Prefer no sections when unsure.

## Calibration examples

### Example 1: feature PR (prose + bullets)

This is what a PR description should look like when there are several distinct pieces worth naming:

> Workers need a real harness that can continue Pi sessions and expose each turn through the shared agent contract. I added the following things
>
> - The config for the Pi harness with all the general config stuff and the run logic
> - A model map from the litellm tags to the pi config for accurate cost and token window data
> - A generic interface for tools and a pattern for adding new tools. I added transformers to convert the generic tools to whatever format current and future harnesses need
> - Tests for the harness lifecycle and tool action mapping

Note: it says why (workers need a real harness), then lists what was built at a useful level ("a model map from our litellm tags to the pi config" rather than "added models.ts"). Each bullet tells you what the piece does, not just that it exists.

### Example 2: infrastructure PR (context + bullets)

> The control plane and worker need a real transport for AgentRequest and AgentEvent, not just the in-memory one used for tests. I set up a NATS event stream implementing the existing EventStream interface
>
> - Publish and watch functions for both requests and events over the full session lifecycle. Each session subject gets .request and .event suffixes with their own durable consumers so the two directions don't get mixed
> - The watch function returns an async iterator that validates incoming messages against the shared Zod schemas before yielding them. A message that fails validation is never acked so it stays available for redelivery
> - Consumer names are hashed from the subject so they're valid NATS names and stable across restarts
> - close() handles the race where a watcher is still setting up when shutdown starts

### Example 3: small extraction

> In HTTP the guard runs at the FastAPI middleware layer against the full history
>
> For durable exec the worker picks up the job off of the queue then fetches the full replay log. That then has to run through this token guard as well to stay within the model's token limit
>
> Instead of duplicating the logic across http and durable exec I moved it into a shared helper then used across both middlewares.

## Anti-patterns

Rewrite anything that reads like these:

- "Rather than X, this moves Y into Z, so the two cannot drift." Too inverted and abstract. Say "Instead of duplicating it, I moved it into a shared helper."
- "This pulls X out into Y, and wires Z to consume it." Still narrating the diff in friendlier words. Say what you did in one clause: "I moved it into a shared helper."
- "The subtlety worth reviewing is..." / "The load-bearing detail is..." Just state the thing.
- "effectively unbounded", "by construction", "genuinely", "materially", "notably". Pick the ordinary word.
- A closing paragraph that restates the opening one in different words. Say it once.
- A problem statement followed by a section label and another sentence that restarts the solution. Complete the problem-to-solution story before any sections.
- A heading or bold label that only introduces the PR's single bullet list. Remove it and let the opening flow directly into the bullets.
- Generic labels such as **What changed**. They add visual noise without helping the reviewer navigate.
- Defending a rejected alternative at length. The reviewer needs the decision, not the debate.
- Any sentence you would not say out loud to a colleague at their desk.
- Pure motivation with no concrete detail. "We needed better X so this improves X" tells the reviewer nothing about what they're about to look at.
- Bullets that explain how a piece works: headers, status codes, endpoints, state transitions, config values. Say what the piece is and let the diff show how.
- A separate paragraph for each side effect or config change. Most of them belong in the diff, not the description.
- Pure mechanics with no context. A bullet list of file names or function names without saying why any of it exists.

## Language checklist

Before finalizing, scan for and fix:

- AI vocabulary: additionally, crucial, delve, enhance, foster, garner, landscape (abstract), leverage, pivotal, robust, showcase, streamline, tapestry, testament, underscore, utilize, comprehensive, facilitate, numerous. Replace with plain words.
- Fancy ways to say "is": "serves as", "stands as", "boasts", "features". Just say "is" or "has".
- Filler phrases: "in order to" becomes "to". "Due to the fact that" becomes "because". "It is important to note that" gets deleted.
- Em dashes. Replace with periods or commas. No parenthetical asides as a substitute.
- Passive voice where the actor matters. "queries are validated" becomes "the compiler validates queries".
- Adverbs propping up weak verbs. "significantly improves" becomes the actual improvement, or cut the adverb.
- Promotional adjectives: groundbreaking, stunning, elegant, clean, robust, comprehensive. Cut them.
- "Not just X, but Y." State the point directly.

## Workflow

1. **Confirm authorization.** Never commit, push, or open a PR without an explicit request. "Create a PR" authorizes the whole chain; "write a PR description" does not authorize pushing.
2. **Read the actual change:** `git diff <base>...HEAD`, `git log <base>..HEAD --oneline`, `git status --short`. Never write a description from memory of the conversation.
3. **Find the why.** Check the linked ticket, commit messages, or ask. If the reason cannot be recovered, ask the user rather than inventing motivation or padding with what-narration.
4. **Verify the base and remote branch.** Confirm the base (usually `main`) and that the branch's upstream is not the base itself. Do not push yet.
5. **Select the change deliberately.** Identify only files belonging to this change. Leave unrelated dirty files and user-added debug logging alone; mention them instead of reverting. In review mode, do not commit before description approval.
6. **Write the body to a temp file** — `mktemp -t pr-body` or `/tmp/pr-body-<branch>.md` — then pass `--body-file`. Use `/tmp` rather than the repo's `local/`. Create the file with `apply_patch` or a quoted heredoc (`<<'EOF'`). Never build it with `printf` or `echo` from a quoted string, because the shell runs backticks as commands and leaves `\n` as literal text.
7. **Reread the body as rendered prose.** Confirm that it tells one connected story and that any bold sections separate distinct concerns. Remove generic or unnecessary labels before publishing. Remove repetition, but retain details the reviewer needs to understand the change or make a decision.
8. **Apply the mode gate.** In review mode, show the proposed title, base, draft/ready state, and full description, then stop and wait for explicit approval. For a stack, preview all PRs together. Feedback alone is not publication approval. In go mode (`--go`), skip this preview and approval step, not the checks.
9. **Publish after approval or in go mode.** Stage and commit only the selected change if needed and authorized. Push explicitly: `git push -u origin HEAD:<branch>`. Create with `gh pr create --draft --base <base> --title "<TICKET-123> <summary>" --body-file <path>`. Use `gh`, never a web/MCP route. Default to `--draft` unless the user says ready. For an existing description, use `gh pr edit <n> --body-file <path>` without unrelated commits or pushes. In sandboxed environments request escalation up front.
10. **Verify and report:** `gh pr view <n> --json number,isDraft,state,baseRefName,url,body`. Report the URL and draft state. Read the returned `body` and check it matches the file you wrote: no literal `\n`, no missing text where inline code should be, and bullets on separate lines. If it is wrong, fix the file and run `gh pr edit <n> --body-file <path>`.

## After creating

Offer, without doing it unprompted: linking the PR on the ticket, moving ticket status, or requesting reviewers.
