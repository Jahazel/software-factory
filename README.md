# software-factory
Reusable GitHub Actions software factory: label-triggered agent workers

| Path | What it is |
|---|---|
| `.github/workflows/worker.yml` | The reusable worker. Its `work` job runs the project's `.factory/setup.sh`, `.factory/smoke.sh`, and `.factory/worker-rules.md` unless the caller names other paths, and runs the agent with read-only GitHub access. Its `publish` job, on another computer, is the only one that holds `FACTORY_GITHUB_TOKEN`. |
| `.github/workflows/orchestrator.yml` | The reusable orchestrator. A project calls it when the owner adds its `trigger-label` (`agent:implement` while the owner starts each run, `ready-for-agent` once triage alone starts runs). It merges main into the open factory PRs, claims issues, runs one worker each, and always releases the claims. |
| `scripts/orchestrate.sh` | The orchestrator's fixed steps: the PR refresh, the facts for the skip rules, the start order (other issues before gardening issues, each oldest first), the planner and the cap, one decision per PR or labeled issue, and the claim. |
| `scripts/settle.sh` | Checks each resolve job's PR, releases each claim after the workers end, then starts the orchestrator again. |
| `scripts/lib.sh` | Rules the orchestrator, settle, publish, and the worker job share: skip rules, the closed-PR stop, issue briefs, factory branches and PRs, open PR check, conflict classes, planner answer checks and plan decisions, the PR heading rule, repeated migration numbers, the main PRs that changed each conflicted file, paths the factory never pushes, issue and PR blocks, resolve checks, claim release, the note on why an agent stopped, and the personal-token check, which runs before setup and again before the agent starts. |
| `prompts/worker.md` | The worker prompt. The project adds its own rules file. |
| `prompts/start-new.md`, `prompts/start-continue.md` | The worker prompt's line on where its branch came from: new work from main, or an earlier run's pushed work to finish. |
| `prompts/resolve.md` | The resolve worker prompt: merge main into an open factory PR, and fix a conflict or repeated migration number the project rules allow. It has the worker read the list of main PRs per conflicted file before it chooses a side for any hunk. |
| `scripts/pack-outbox.sh` | Runs in the work job after the agent. Adds the branch's new commits to the agent's outbox as a git bundle. |
| `scripts/publish.sh` | Runs in the publish job. Checks the outbox as untrusted data, then pushes the branch, opens the PR (as a draft when the outbox asks) with the outbox's `evidence/` images attached, files the serious follow-ups issue, adds the other follow-ups as one comment on the pinned `Follow-up backlog` issue (it opens that issue when none is open), and posts comments and blocks. For the gardener it files the issues: a retro issue gets `ready-for-human`; with a `start-label`, the cleanup issue waits for the report issue and then starts, and a refactor idea rated Strong or Worth exploring starts at once; the backlog summary goes on the open `Follow-up backlog` issue. It writes `#<n> ` before each filed or reused issue's title in the report, then makes the report the body of the report issue. It refuses changes under `.github/`, symbolic links, submodules, a PR that closes another issue, a PR body whose `##` headings break the `pr` skill's order, and a push that is not this run's branch or, on a retry, does not build on the earlier run's pushed head. It also refuses an `evidence/` folder that breaks the evidence check below. |
| `scripts/check-pr.sh` | The agent runs it on its outbox before it stops. It runs publish's PR heading and evidence checks and prints the reason publish would refuse, or that `pr.md` is missing. The evidence check allows at most 20 plain files. Each is a `.png`, `.jpg`, `.webp`, or `.webm` under 10 MB whose first bytes match its name, and whose name starts with a letter or digit and uses only letters, digits, `.`, `_`, and `-`. Each file needs one `![alt](./name)` image in `pr.md`, and each such image needs a file. The worker job passes its path as `FACTORY_PR_CHECK`. The rule reads `##` headings only: a heading written as underlined text or as HTML is not checked. |
| `prompts/planner.md`, `prompts/planner.schema.json` | The planner prompt and its answer shape: which candidate issues to hold because they would change the same files as work in flight. |
| `prompts/merge-main.md` | The "Merge the newest main" steps that both prompts include. |
| `scripts/prepare-issue.sh` | Writes the issue file and prepares the task's branch and linked worktree before project setup. For a resolve worker (`MODE=resolve`), it adds to the issue file each file that conflicts when main merges into the PR's branch, with the main PRs that changed it since the merge base: number, title, and the PR body's `Problem` and `Summary`. |
| `.github/workflows/gardener.yml` | The reusable weekly gardener. A project calls it on a schedule. It opens a `Gardening report <date>` issue, then runs one worker with `prompts/gardener.md` on that issue. Its `start-label` input (default `ready-for-agent`) is the label publish adds to the gardener issues that start without the owner. |
| `scripts/gardener.sh` | The gardener's fixed steps: run only on the cron that matches the local hour, find the window, and open the report issue. |
| `prompts/gardener.md` | The gardener prompt: read the merged PRs and their `Review findings`, block the worst repeated pattern in at most one PR and fix the docs that teach it, file up to three refactor ideas, each with a `Done when` list of the callers to change, send subagents through the worker transcripts (kept 14 days) to file up to three retro findings, sort the week's new backlog comments into fix soon, maybe, and drop, and write the report. |
| `.github/workflows/factory-orchestrator.yml`, `.github/workflows/factory-worker.yml`, `.factory/` | This repo as a factory project. The callers start a worker on this repo's own issues when the owner adds `ready-for-agent`, one at a time. `.factory/` holds the setup check, the proof (every test in `tests/`), and the project rules. A worker always runs under the factory on `main`, never under its own change. |
| `tests/` | Plain bash tests for the pure rules. Run `for t in tests/*.sh; do bash "$t"; done`. |
| `claude/` | A copy of pstack, the router hook, the model rules, and the owner's skills, including shared `worktree` setup, laid out like `~/.claude`. `skills.lock` lists third-party skills at fixed commits; `install-skills.sh` installs them. |
| `scripts/sync-claude.sh` | Run on the owner's Mac to refresh `claude/`: skills and `skills.lock` from the Workspace home repo (the owner's local repo, `$WORKSPACE`, default `~/Workspace`), and agents, pstack, and model rules from `~/.claude`. |
| `scripts/install-claude.sh` | Runs on the job computer. Installs `claude/` into `~/.claude`, adds the third-party skills in `skills.lock`, and turns pstack on. |

## Factory PRs and stops

A factory PR is an open PR on a `factory/issue-<n>-<slug>-<run>` branch. Only the publish job pushes
`factory/` branches, so the owner's own `issue-<n>-*` branches are never refreshed or resolved. An
owner branch with an open PR still makes the orchestrator skip its issue.

When the owner closes a factory PR without merging it, the next run adds `agent:blocked` with the
comment `Factory stopped: PR #<p> was closed without merge.` and starts no worker. To retry any
blocked issue, the owner removes `agent:blocked`.

A worker that blocks still pushes its commits, so a blocked issue can have a pushed factory branch and
no PR. On a retry, the orchestrator takes the issue's newest factory branch, the one with the highest
run number. If no PR ever used that branch, the worker continues it: it starts from those commits,
merges the newest main, runs the checks and code review again, and opens the PR from that branch.
Publish pushes only a head that builds on the pushed one. If the newest branch had a PR that merged
or that the owner closed, or the issue has no factory branch, the worker starts new work from main.
So after a closed PR, the retry never reuses that work or an older branch. If GitHub cannot list the
branches, the orchestrator starts nothing for the issue, and the next run tries again.

## Owner comments and project rules

The owner can change the project rules for one issue with a comment on it, for example: "Add
`src/db/schema.ts` to the merge conflict deny list." The worker and resolve prompts use this order: an
owner comment wins over the project rules for that issue only, and the project rules win over the
prompt. Only the owner's comments count; the factory drops other comments before the agent runs.
A comment cannot lift the publish job's refusals: changes under `.github/`, symbolic links,
submodules, and a PR that closes another issue stay refused.

## Merge conflicts

The owner chose this policy on #34. A worker that merges the newest main may resolve a conflict in
any file, except a path on the deny list. The deny list is in the project rules, for example
`migrations/`. A conflict on the deny list follows the project's own rule for that path, such as
renumbering a migration. With no such rule, the worker blocks. An owner comment can add to the
deny list or give a rule for one issue.

After a resolved conflict, the worker runs every project check again and one full code review
round before it opens the PR. When the review has no round left, the worker opens a draft PR and
names the merge commit as unreviewed. When the checks fail and the fix is not clear, the worker
undoes the merge and blocks. The blocked note names each conflicting file and the PR on main that
changed it. The gardener follows the same steps, but it blocks instead of opening a draft PR.

When main moves, the orchestrator merges it into each open factory PR. Every conflict gets a
resolve worker. Before it starts, the factory lists each conflicted file with the PRs merged into
main since the branch's merge base that changed it, and each PR's `Problem` and `Summary`, so the
worker reads what main meant before it chooses a side. It follows the same steps, reviews only what
the resolution changed, and blocks the PR when it cannot finish. So a conflict on the deny list with
no rule costs one resolve worker run before the PR blocks. `AGENT_CONFLICTS` names the migration folders: the orchestrator checks them
for repeated migration numbers, and the planner ignores overlaps there. The publish job's refusals
stay as they are.

## Moving a caller to this version

The caller workflows call this repo `@main`, and `trigger-label` has no default. A caller that does
not pass it fails from the moment this version merges. Do these steps in order:

1. Wait until the project has no open PR on an `issue-<n>-` factory branch and no issue with
   `agent:in-progress`. Factory PRs from older versions use that branch name, and this version no
   longer refreshes or resolves them.
2. Merge this version, then at once merge the caller change: `trigger-label: agent:implement`, the
   `unlabeled` event for `agent:blocked`, read-only permissions for the worker and gardener jobs,
   and `workflow_dispatch` inputs for `dry-run` and `trigger-label`.
3. Start the caller's orchestrator by hand with `dry-run: true` and `trigger-label: ready-for-agent`.
   Read the summary: it lists what stage 2 would start.
4. Make a new `FACTORY_GITHUB_TOKEN`, because older agent jobs could read the old one. Keep its
   Workflows permission: a refresh pushes main's workflow changes into factory branches.
5. To start stage 2, change the caller's `trigger-label` to `ready-for-agent`.

## Factory reviews

The installer overlays `factory/skills/code-review` after the personal skills.
Refreshing `claude/` does not change the factory policy. Reviews focus on the issue
and defects introduced by its change. Unrelated discoveries stay in Open items, and the worker sorts each one. A serious item
touches security, privacy, money, or sign-in, or it breaks a feature or loses saved data
in normal use. The publish job files the serious items as one `Follow-ups from PR #<n>`
issue with `ready-for-human`. It adds the rest as one comment on the repo's pinned
`Follow-up backlog` issue (labels `follow-up-backlog` and `ready-for-human`). The weekly
gardener sorts the new backlog comments into fix soon, maybe, and drop. It puts the result
in its report and posts it as a comment on the backlog issue.

`scripts/review.py` runs the two review axes together. It writes both reviewer prompts
itself: the diff command and commit list from the review base, the worker's `issue.md`,
and the scope rules. An initial round reviews from `git merge-base HEAD origin/main`; a
fix round reviews from the commit the last round reviewed and carries that round's
reports. After a merge of main, the worker names the conflicted files with
`--conflicted FILE...`: the round then reviews the whole branch from the new merge-base,
names the merge commit and those files, and refuses a merge that is not committed yet.
A resolve worker runs a `resolve` round instead of `initial`, whose reviewers report only
defects the resolution brings in. The worker passes only other notes with `--context FILE`,
and another base with `--base REF`. When the round ends, the runner prints both reports as
text and a one-line summary, so no worker parses the JSON. Each
round warns at five minutes and stops at ten minutes. A worker gets an initial or resolve round and two fix rounds.
Timeouts, failed reviewers, and serious findings left after the last round open the
PR as a draft, with a `Review not finished` section; they do not block the worker.
Like pstack's unattended runs, a worker never waits on a product question: it makes its
best guess, lists it under `Decisions to confirm`, and opens a draft PR. It blocks only
at a real dead end, such as a bug it cannot reproduce.
The small, low-risk review exemption remains. These are provisional limits based
on five measured rounds of 46–85 seconds, excluding fixing and verification.

The worker artifact retains `reviews/round-*/` with prompts, report JSON (including
reviewer token usage), errors, and elapsed time. Implementation and verification
remain in the worker transcript; the review timer does not limit those stages.
