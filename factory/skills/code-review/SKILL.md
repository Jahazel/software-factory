---
name: code-review
description: Review a factory change against its issue and applicable repository standards, using two bounded independent reviewers.
---

# Factory code review

Use the originating issue and its parent as the spec; the worker's issue file holds
both. Use the supplied fixed point, or `git merge-base HEAD origin/main`. The
supervisor confirms it resolves and that the committed diff is nonempty. Keep the
small, low-risk review exemption in the router.

## Scope and prompts

The supervisor writes both reviewer prompts. Each holds the diff command and commit
list from the review base, the issue file, and the scope rules: the change must meet
the issue; defects it introduces count; pre-existing defects, unrelated cleanup,
optional improvements, and style stay out and go under Open items. The Standards
reviewer checks documented standards in changed code where a violation affects this
issue. The Spec reviewer checks missing requirements, incorrect behavior, and scope
creep. Do not write prompt files.

After a merge of main, name the files that conflicted with `--conflicted FILE...`.
The supervisor adds a merge section that names the merge commit and those files, and
reviews the whole branch from `git merge-base HEAD origin/main`. It refuses a merge
that is not committed yet. Pass only other facts the supervisor cannot know, such as
a pattern you picked, in one Markdown file given with `--context`.

## Run the round

Run both axes through the supervisor, in the foreground:

```bash
python3 "$FACTORY_REVIEW_RUNNER" initial
```

The review base defaults to `git merge-base HEAD origin/main`. Use `--base REF` to
review from another fixed point. The issue file defaults to `issue.md` beside
`$FACTORY_REVIEW_DIR`; `--issue FILE` overrides it. The supervisor refuses a base
that does not resolve, an empty diff, or a missing file before it starts the round,
so a refusal uses no round.

The command starts fresh Claude Opus 5.5 processes at high effort. Both axes share
one round timer. It warns at five minutes and stops both process groups at ten
minutes. It retains prompts, JSON reports (including usage), errors, and elapsed
time under `$FACTORY_REVIEW_DIR`. When it exits, it prints the Standards report,
the Spec report, a one-line summary, and a JSON status line. Read them there; do not
parse the JSON.

A nonzero exit means incomplete review. Follow the worker's draft PR path. Preserve
available findings. Incomplete review is never a pass and has no automatic retry.
A zero exit means the reports completed; it does not mean their findings passed.

A resolve worker runs `resolve --conflicted FILE...` instead of `initial`. Its
reviewers report only defects that the merge resolution brings in. A `fix` round
may follow it. When a resolve round is incomplete, the resolve worker blocks instead of
opening a draft PR, as its prompt says.

## Findings and two fix rounds

Present Standards and Spec separately. Fix only defects introduced by the change
or missing issue requirements. A serious finding breaks behavior, loses data,
affects security/privacy/money/authentication, or misses a spec requirement.
Keep unrelated discoveries in Open items without fixing them.

When a serious finding needs fixes, make and verify them, commit, then run:

```bash
python3 "$FACTORY_REVIEW_RUNNER" fix
```

A fix round reviews the diff since the commit the previous round reviewed, and its
prompts carry the previous round's reports. To review the whole branch again, such
as after a merge, pass `--base "$(git merge-base HEAD origin/main)"`.

Run at most two fix rounds. When the second fix round still reports serious
findings, run no fourth round. Follow the worker's draft PR path: list the remaining
findings and evidence, and name every commit no completed round reviewed. A fix
made after the last round counts as unreviewed; list it with its finding. Keep cheap local non-serious
fixes only when verification proves them. These factory bounds replace the
router's unlimited fix-round rule.
